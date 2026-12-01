import Foundation
import UIKit

@MainActor
final class ArchiveViewModel: ObservableObject {
    @Published var tasks: [ArchiveTask]
    @Published var sourceLocations: [SourceLocation]
    @Published var duplicateCandidates: [DuplicateCandidate]
    @Published var lastVerification: BatchVerification?
    @Published var settings: SMBSettings
    @Published var password: String
    @Published var webDAVPassword: String

    @Published var isRunning = false
    @Published var isRecheckingArchives = false
    @Published var isScanningLocation = false
    @Published var isShowingFilePicker = false
    @Published var isShowingFolderPicker = false
    @Published var isShowingSettings = false
    @Published var isShowingDuplicateReview = false
    @Published var isRecoveringShareFilenames = false
    @Published var statusMessage: String?
    @Published var lastShareImportAudit: FileMannShareImportAudit?
    @Published var lastShareInboxScan = ShareInboxScanReport()
    @Published private(set) var queueStorageError: String?
    @Published var connectionTestMessage: String?
    @Published var bytesPerSecond: Double = 0
    @Published var activeWebDAVEndpoint: String?
    @Published var usesLocalLANTransfer = false
    @Published var configCenterPassword = KeychainStore.loadConfigCenterPassword()
    @Published var configCenterStatus: String?
    @Published var isConfigCenterSyncing = false

    private var worker: Task<Void, Never>?
    /// Invalidates an archive startup that is suspended inside an await
    /// when the entire task queue is cleared.
    private var queueGeneration = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var speedSampleDate = Date()
    private var speedSampleBytes: Int64 = 0
    private var notificationObservers: [NSObjectProtocol] = []

    // Retained only for the current upload batch. Avoid reconnecting,
    // re-running PUT/MOVE permission probes and re-downloading the same
    // duplicate candidates after each small HEIC finishes.
    private var webDAVBatchService: WebDAVArchiveService?
    private var webDAVBatchMode: WebDAVUploadMode?
    private var webDAVBatchSettings: SMBSettings?
    private var webDAVBatchPassword: String?
    private var checkedDuplicateTaskIDs = Set<UUID>()
    // Which queued tasks were actually duplicate-checked during this
    // scheduling pass. A BG wake scans only a bounded next window, so
    // unchecked media must never bypass full NAS duplicate detection.
    private var scannedDuplicateTaskIDsThisPass = Set<UUID>()
    // Only hash small/medium same-sized files that could overlap on LAN.
    // A byte-identical local peer must wait for NAS verification and the
    // duplicate-review flow; size alone is not proof of identical content.
    private var sourceFingerprintCache: [UUID: Data] = [:]
    private let orchestrator = TransferOrchestrator()
    private var webDAVSchedulingTask: Task<Void, Never>?
    private var checkedRecoveryAttempts: [UUID: UUID] = [:]
    private var isClosingQueue = false
    private var manualRetryPending = false
    private var nextPreparationAt = Date.distantPast
    private var preparationFailures = 0

    // URLSession can emit a callback every few KB. Throttle visual updates
    // and persist the transfer checkpoint only about once per second.
    private var lastProgressUIUpdate: [UUID: Date] = [:]

    private func resetWebDAVBatchCache() {
        webDAVBatchService = nil
        webDAVBatchMode = nil
        webDAVBatchSettings = nil
        webDAVBatchPassword = nil
        checkedDuplicateTaskIDs.removeAll()
        scannedDuplicateTaskIDsThisPass.removeAll()
        sourceFingerprintCache.removeAll()
        lastProgressUIUpdate.removeAll()
        checkedRecoveryAttempts.removeAll()
    }

    init() {
        let loaded = Result<[ArchiveTask], Error> {
            try TaskStore.loadTasksChecked()
        }
        self.tasks = (try? loaded.get()) ?? []
        self.sourceLocations = TaskStore.loadLocations()
        self.duplicateCandidates = TaskStore.loadDuplicates()
        self.lastVerification = TaskStore.loadVerification()
        self.settings = TaskStore.loadSettings()
        self.password = KeychainStore.loadPassword()
        self.webDAVPassword = KeychainStore.loadWebDAVPassword()
        if case .failure(let error) = loaded {
            self.queueStorageError = error.localizedDescription
            self.statusMessage = "任务账本读取失败；已禁止传输和清理，请保留暂存并重启 FileMann。"
        }

        // Older app versions may have already queued synthetic share names.
        // Do not silently upload them before the user chooses a filename.
        for index in tasks.indices {
            if tasks[index].isShareStaging == true,
               tasks[index].state != .completed,
               tasks[index].state != .skipped,
               tasks[index].shareFilenameDecision == nil,
               !FileMannShareFileNaming.isReliableOriginalFilename(
                    tasks[index].displayName
               ) {
                tasks[index].shareFilenameDecision = .pending
            }
        }

        if tasks.contains(where: {
            $0.state == .completed && $0.verifiedAt == nil
        }) {
            self.lastVerification = nil
            self.statusMessage =
                "存在旧版未核实的成功记录。请点击“核验已完成文件”查看实际 NAS 地址。"
        }

        let validTaskIDs = Set(tasks.map(\.id))
        self.duplicateCandidates.removeAll { !validTaskIDs.contains($0.taskID) }

        // Existing duplicates were already treated as completed without
        // uploading a new file. Keep that distinction across upgrades.
        let reusedTaskIDs = Set(duplicateCandidates.filter {
            $0.decision == .keepNAS || $0.decision == .keepBoth
        }.map(\.taskID))
        for index in tasks.indices {
            if tasks[index].state == .completed,
               tasks[index].completionKind == nil,
               reusedTaskIDs.contains(tasks[index].id) {
                tasks[index].completionKind = .alreadyOnNAS
            }
        }

        installWebDAVObservers()
        ArchiveBackgroundTaskScheduler.attach(self)
    }

    deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var totalBytes: Int64 {
        tasks.filter { $0.state != .skipped }.reduce(0) { $0 + $1.fileSize }
    }

    var transferredBytes: Int64 {
        tasks.filter { $0.state != .skipped }.reduce(0) { $0 + min($1.transferredBytes, $1.fileSize) }
    }

    var overallProgress: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(transferredBytes) / Double(totalBytes)
    }

    var completedCount: Int {
        tasks.filter {
            $0.state == .completed && $0.verifiedAt != nil
        }.count
    }

    var unresolvedDuplicateCount: Int {
        duplicateCandidates.filter { $0.decision == .unresolved }.count
    }

    var selectableKeepNASDuplicateCount: Int {
        DuplicateBatchSelection.selectableKeepNASCount(
            candidates: duplicateCandidates, tasks: tasks
        )
    }

    var unresolvedShareNamesCount: Int {
        tasks.filter { $0.needsShareFilenameDecision }.count
    }

    /// Imports shared-file references into the persistent queue without
    /// copying their bytes into FileMann's private media library.
    func importShareInbox() {
        guard queueStorageError == nil, !isClosingQueue else { return }
        guard let inbox = try? FileMannShareGroup.incomingDirectory(
            createIfMissing: false
        ) else { return }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: [
                .isRegularFileKey, .fileSizeKey, .contentModificationDateKey
            ],
            options: [.skipsHiddenFiles]
        ) else { return }

        var report = ShareInboxScanReport()
        let mediaFiles = urls.filter {
            !$0.lastPathComponent.hasSuffix(".filemann-share.json")
        }
        report.observedFiles = mediaFiles.count
        for url in mediaFiles {
            do {
                guard FileMannShared.isSupportedMediaFile(url) else {
                    report.unsupported += 1
                    continue
                }
                let values = try url.resourceValues(
                    forKeys: [
                        .isRegularFileKey, .fileSizeKey,
                        .contentModificationDateKey
                    ]
                )
                guard values.isRegularFile == true,
                      let bytes = values.fileSize, bytes > 0 else {
                    report.emptyOrUnreadable += 1
                    continue
                }

                // The share extension reuses the same staged file across
                // launches until a verified upload deletes it.
                let fileKey = url.lastPathComponent
                if tasks.contains(where: {
                    $0.isShareStaging == true &&
                    $0.sourceRelativePath == fileKey
                }) {
                    report.alreadyInQueue += 1
                    continue
                }

                let parts = fileKey.components(separatedBy: "__")
                let displayName = parts.count > 1
                    ? parts.dropFirst().joined(separator: "__")
                    : fileKey
                let metadata = FileMannShareFileNaming.readMetadata(for: url)
                let requiresNaming = metadata?.needsFilenameDecision ??
                    FileMannShareFileNaming.isGeneratedPlaceholderName(
                        displayName
                    )
                let bookmark = try url.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                var task = ArchiveTask(
                    bookmark: bookmark,
                    displayName: displayName,
                    remoteFileName: uniqueRemoteName(for: displayName),
                    sourceRelativePath: fileKey,
                    fileSize: Int64(bytes),
                    sourceModifiedAt: values.contentModificationDate
                )
                task.isShareStaging = true
                task.shareSelectionIndex = metadata?.selectionIndex
                task.shareFilenameDecision = requiresNaming
                    ? .pending
                    : (metadata?.inferredExtension == true
                        ? .inferred : .original)
                tasks.append(task)
                report.imported += 1
            } catch {
                // Keep unreadable staged files for a later retry, and
                // expose the count instead of silently losing those rows.
                report.failedToImport += 1
            }
        }

        lastShareInboxScan = report
        lastShareImportAudit = FileMannShareImportAudit.load(in: inbox)
        guard report.imported > 0 else { return }
        invalidateVerification()
        persistTasks()
        let unnamed = tasks.filter { $0.needsShareFilenameDecision }.count
        statusMessage = "已从相册分享导入 \(report.imported) 项；" +
            (unnamed > 0
                ? "\(unnamed) 项尚未确认文件名，请按相册序号和预览选择名称"
                : "已加入持久化队列") +
            (report.failedToImport + report.emptyOrUnreadable +
             report.unsupported > 0
                ? "；另有 \(report.failedToImport + report.emptyOrUnreadable + report.unsupported) 项未导入，详见数量核对"
                : "")
    }

    func addDocuments(_ urls: [URL]) {
        var added = 0
        var failures: [String] = []

        for url in urls {
            do {
                let didStart = url.startAccessingSecurityScopedResource()
                defer {
                    if didStart {
                        url.stopAccessingSecurityScopedResource()
                    }
                }

                let bookmark = try url.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                let values = try url.resourceValues(forKeys: [
                    .fileSizeKey,
                    .contentModificationDateKey,
                    .nameKey
                ])

                let size = Int64(values.fileSize ?? 0)
                let name = values.name ?? url.lastPathComponent
                let remoteName = uniqueRemoteName(for: name)

                let item = ArchiveTask(
                    bookmark: bookmark,
                    displayName: name,
                    remoteFileName: remoteName,
                    fileSize: size,
                    sourceModifiedAt: values.contentModificationDate
                )
                tasks.append(item)
                added += 1
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }

        invalidateVerification()
        persistTasks()

        if failures.isEmpty {
            statusMessage = "已加入 \(added) 个文件"
        } else {
            statusMessage = "加入 \(added) 个，失败 \(failures.count) 个\n" + failures.prefix(3).joined(separator: "\n")
        }
    }

    func addSourceLocation(_ url: URL) {
        do {
            let didStart = url.startAccessingSecurityScopedResource()
            defer {
                if didStart {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .nameKey])
            guard values.isDirectory == true else {
                statusMessage = "请选择文件夹位置"
                return
            }

            let bookmark = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let location = SourceLocation(
                bookmark: bookmark,
                displayName: values.name ?? url.lastPathComponent
            )
            sourceLocations.append(location)
            persistLocations()
            statusMessage = "已添加位置：\(location.displayName)"
            scanLocation(location.id)
        } catch {
            statusMessage = "添加位置失败：\(error.localizedDescription)"
        }
    }

    func scanLocation(_ locationID: UUID) {
        guard !isScanningLocation,
              let location = sourceLocations.first(where: { $0.id == locationID }) else {
            return
        }

        isScanningLocation = true
        statusMessage = "正在扫描 \(location.displayName)…"

        Task {
            do {
                let scanned = try await Task.detached(priority: .userInitiated) {
                    try Self.scanLocationFiles(location)
                }.value

                var added = 0
                for item in scanned.tasks {
                    let alreadyExists = tasks.contains { existing in
                        guard existing.sourceLocationID == location.id,
                              existing.sourceRelativePath == item.sourceRelativePath else {
                            return false
                        }
                        let sameSize = existing.fileSize == item.fileSize
                        let sameDate: Bool
                        if let a = existing.sourceModifiedAt, let b = item.sourceModifiedAt {
                            sameDate = abs(a.timeIntervalSince(b)) <= 1
                        } else {
                            sameDate = existing.sourceModifiedAt == nil && item.sourceModifiedAt == nil
                        }
                        return sameSize && sameDate
                    }

                    if !alreadyExists {
                        tasks.append(item)
                        added += 1
                    }
                }

                if let index = sourceLocations.firstIndex(where: { $0.id == location.id }) {
                    sourceLocations[index].lastScannedAt = Date()
                    sourceLocations[index].lastFileCount = scanned.fileCount
                    sourceLocations[index].lastTotalBytes = scanned.totalBytes
                }

                invalidateVerification()
                persistTasks()
                persistLocations()
                statusMessage = "扫描完成：\(scanned.fileCount) 个文件，\(ByteFormat.string(scanned.totalBytes))；新增 \(added) 个任务"
            } catch {
                statusMessage = "扫描位置失败：\(error.localizedDescription)"
            }
            isScanningLocation = false
        }
    }

    func removeSourceLocation(_ location: SourceLocation) {
        sourceLocations.removeAll { $0.id == location.id }
        persistLocations()
    }

    func saveSettings() {
        settings.transport = .webDAV
        TaskStore.saveSettings(settings)
        do {
            try KeychainStore.saveWebDAVPassword(webDAVPassword)
            statusMessage = "归档设置已保存"
        } catch {
            statusMessage = "密码保存失败：\(error.localizedDescription)"
        }
    }

    // Download only this app's private configuration. Running uploads
    // retain their original endpoint and will not be reconfigured mid-flight.
    func syncConfigCenter(silent: Bool = false) {
        guard !isConfigCenterSyncing else { return }
        let fixedPassword = configCenterPassword
        guard !fixedPassword.isEmpty else {
            if !silent { configCenterStatus = "请输入配置中心固定密码" }
            return
        }

        isConfigCenterSyncing = true
        if !silent { configCenterStatus = "正在读取 FileMann 配置…" }

        Task {
            defer { isConfigCenterSyncing = false }
            do {
                let remote = try await ConfigCenterClient.fetch(
                    password: fixedPassword
                )
                guard !tasks.contains(where: { $0.state == .uploading }) else {
                    configCenterStatus = "有任务正在传输；完成后才能应用配置"
                    return
                }
                let updated = try remote.applying(to: settings)

                // A private config-center record may still point at an old
                // NAS IP. Never silently replace a manually corrected LAN
                // endpoint at launch; require an explicit sync to migrate.
                if silent {
                    let current = settings.normalizedWebDAVBaseURL
                    let incoming = updated.normalizedWebDAVBaseURL
                    // Host-only comparison is insufficient: an obsolete
                    // WebDAV port or share path can also cause PUT 403.
                    if !current.isEmpty && !incoming.isEmpty &&
                        current != incoming {
                        configCenterStatus =
                            "配置中心 WebDAV 端点与本机不同（地址/端口/路径），" +
                            "保留本机设置；请在配置中心核对后手动同步。"
                        return
                    }
                }

                try KeychainStore.saveConfigCenterPassword(fixedPassword)
                try KeychainStore.saveWebDAVPassword(
                    remote.webdav?.password ?? webDAVPassword
                )
                webDAVPassword = remote.webdav?.password ?? webDAVPassword
                settings = updated
                TaskStore.saveSettings(updated)
                var missing: [String] = []
                if updated.normalizedWebDAVRemoteBaseURL.isEmpty {
                    missing.append("外网 WebDAV 地址")
                }
                if !updated.hasWebDAVArchiveDirectory {
                    missing.append("归档目录")
                }
                if updated.webDAVUsername.isEmpty ||
                    webDAVPassword.isEmpty {
                    missing.append("NAS 账号凭据")
                }
                configCenterStatus = missing.isEmpty
                    ? "WebDAV 配置已读取；请运行“测试连接与写入权限”完成验收"
                    : "已同步 WebDAV 配置；服务端待补齐：" +
                        missing.joined(separator: "、")
            } catch {
                configCenterStatus =
                    "同步失败：\(error.localizedDescription)。原配置保持不变"
            }
        }
    }

    func chooseRemoteDirectory(_ path: String) {
        settings.webDAVRemoteDirectory = path
        saveSettings()
    }

    func loadRemoteDirectories(at path: String) async throws -> [SMBDirectoryEntry] {
        let service = try await makeReachableWebDAVService()
        return try await service.listDirectories(at: path)
    }

    /// Check a selected WebDAV directory before saving it as the archive
    /// destination. Never attempt to create the SMB share or a guessed root.
    func verifyWebDAVArchiveDirectory(at path: String) async throws {
        let service = try await makeReachableWebDAVService()
        do {
            try await service.verifyWritableDirectory(at: path)
        } catch {
            throw NSError(
                domain: "FileMann.WebDAV.WritePermission",
                code: (error as NSError).code,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "目标地址：\(service.baseURLString)" +
                        (path.isEmpty ? "/" : "/\(path)") +
                        "\n\(error.localizedDescription)"
                ]
            )
        }
    }

    func testConnection() {
        connectionTestMessage = "连接中…"
        Task {
            do {
                let service = try await makeReachableWebDAVService()
                let mode = try await service.preferredUploadMode()
                connectionTestMessage =
                    "连接成功（" + (activeWebDAVEndpoint ?? "NAS") +
                    "）；" + (mode == .atomicMove
                        ? "PUT / MOVE 已验证，可原子重命名"
                        : "PUT 已验证，NAS 不支持 MOVE，启用直传模式")
            } catch {
                connectionTestMessage =
                    "WebDAV 连接或写入测试失败（" +
                    (activeWebDAVEndpoint ?? "NAS") + "）：" +
                    error.localizedDescription
            }
        }
    }

    func setDuplicateDecision(_ candidateID: UUID, decision: DuplicateDecision) {
        guard let index = duplicateCandidates.firstIndex(where: { $0.id == candidateID }) else { return }
        duplicateCandidates[index].decision = decision
        persistDuplicates()

        if unresolvedDuplicateCount == 0 {
            statusMessage = "重复项已处理，点“开始归档”继续"
        }
    }

    /// Change every not-yet-applied duplicate (including earlier pending
    /// keep-phone / keep-both selections), but never rewrite finalized
    /// records or touch NAS/files from the review screen.
    func keepNASForAllPendingDuplicates() {
        var updated = duplicateCandidates
        let count = DuplicateBatchSelection.selectKeepNAS(
            candidates: &updated, tasks: tasks
        )
        guard count > 0 else { return }
        duplicateCandidates = updated
        persistDuplicates()
        statusMessage = "已将 \(count) 项重复文件设为只保留 NAS；" +
            "开始归档后，须通过 NAS 严格校验才清理手机副本"
    }

    func start() {
        guard queueStorageError == nil, !isClosingQueue, !isRunning,
              !isRecheckingArchives else { return }
        saveSettings()
        TaskStore.setShouldResumeArchive(true)
        manualRetryPending = true
        preparationFailures = 0
        nextPreparationAt = .distantPast
        if !orchestrator.isScheduling { resetWebDAVBatchCache() }
        ArchiveBackgroundTaskScheduler.scheduleIfNeeded()
        resumeForegroundWatchdog()
        startWebDAV()
    }

    func pause() {
        if settings.transport == .webDAV {
            TaskStore.setShouldResumeArchive(false)
            ArchiveBackgroundTaskScheduler.scheduleIfNeeded()
            queueGeneration += 1
            orchestrator.clearPendingRequest()
            orchestrator.stopForegroundWatchdog()
            webDAVSchedulingTask?.cancel()
            resetWebDAVBatchCache()
            WebDAVBackgroundUploadManager.shared.suspendAll()
            isRunning = false
            for index in tasks.indices where tasks[index].state == .uploading {
                tasks[index].state = .paused
            }
            persistTasks()
            statusMessage = "后台上传已暂停，可稍后继续"
            return
        }

        worker?.cancel()
        worker = nil
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTask()

        for index in tasks.indices where tasks[index].state == .uploading {
            tasks[index].state = .paused
        }
        persistTasks()
        statusMessage = "已暂停，可稍后继续"
    }

    func retry(_ task: ArchiveTask) {
        guard queueStorageError == nil, !isClosingQueue,
              let index = tasks.firstIndex(where: { $0.id == task.id }),
              [.failed, .missingSource, .paused].contains(tasks[index].state) else { return }
        // Do not discard the previous endpoint/path. Verify it before retry.
        tasks[index].state = .queued
        tasks[index].transferredBytes = 0
        tasks[index].retryCount = 0
        tasks[index].nextRetryAt = nil
        tasks[index].errorMessage = nil
        checkedRecoveryAttempts.removeValue(forKey: task.id)
        invalidateVerification()
        guard persistTasks() else { return }
        if TaskStore.shouldResumeArchive() { startWebDAV() }
    }

    func removeTask(_ task: ArchiveTask) {
        guard queueStorageError == nil, !isClosingQueue, !isRecheckingArchives else { return }
        guard !isRunning, !orchestrator.isScheduling else {
            statusMessage = "请先暂停传输，再移除任务"
            return
        }
        isClosingQueue = true
        Task { @MainActor in
            defer { isClosingQueue = false }
            let manager = WebDAVBackgroundUploadManager.shared
            manager.cancel(taskID: task.id)
            for _ in 0..<30 {
                if !(await manager.activeTaskIDs()).contains(task.id) { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !(await manager.activeTaskIDs()).contains(task.id) else {
                statusMessage = "系统仍在处理该文件，未移除任务或暂存"
                return
            }
            guard let current = tasks.first(where: { $0.id == task.id }) else { return }
            do {
                try discardTaskStaging(current)
                tasks.removeAll { $0.id == task.id }
                guard persistTasks() else { return }
                duplicateCandidates.removeAll { $0.taskID == task.id }
                persistDuplicates()
                invalidateVerification()
            } catch {
                statusMessage = "暂存清理失败，已保留任务：" + error.localizedDescription
            }
        }
    }

    /// Rename only the queued share import. The App Group staging filename
    /// and Photos original are unaffected; only the future NAS name changes.
    func renameQueuedSharedMedia(_ task: ArchiveTask, to proposed: String) {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }),
              (!isRunning || tasks[index].needsShareFilenameDecision),
              tasks[index].isShareStaging == true,
              [.queued, .failed, .missingSource]
                  .contains(tasks[index].state) else {
            statusMessage = "只能修改尚未归档的相册分享文件"
            return
        }
        // A manual rename is explicit; never silently sanitize, truncate,
        // normalize Unicode, or change the extension's case.
        let requested = proposed
        guard !requested.isEmpty,
              !requested.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty,
              requested != ".", requested != "..",
              !requested.contains("/"),
              !requested.contains("\\"),
              !requested.contains("\0") else {
            statusMessage = "文件名包含不允许的路径字符；不会擅自替换或截断"
            return
        }
        let renamed = requested
        let otherNames = Set(tasks.filter { $0.id != task.id }
            .map { $0.remoteFileName.lowercased() })
        var remoteName = renamed
        var sequence = 2
        while otherNames.contains(remoteName.lowercased()) {
            remoteName = FileMannShareFileNaming.addingDuplicateSuffix(
                to: renamed, number: sequence
            )
            sequence += 1
        }
        tasks[index].displayName = renamed
        tasks[index].remoteFileName = remoteName
        tasks[index].shareFilenameDecision = .userRenamed
        tasks[index].remoteRelativePath = nil
        tasks[index].remoteEndpointURL = nil
        tasks[index].attemptedRemotePath = nil
        tasks[index].remoteVerifiedPath = nil
        tasks[index].verifiedAt = nil
        tasks[index].completionKind = nil
        tasks[index].transferredBytes = 0
        tasks[index].state = .queued
        tasks[index].errorMessage = nil
        duplicateCandidates.removeAll { $0.taskID == task.id }
        invalidateVerification()
        persistTasks()
        persistDuplicates()
        statusMessage = "归档文件名已改为 \(remoteName)，相册原件不受影响"
    }

    /// Match user-reselected Photos originals to old pending share files
    /// without creating new upload tasks or guessing from filenames/dates.
    /// Compare complete SHA-256 and exact byte count off the main actor.
    func recoverPendingSharedFilenames(
        from selected: [PhotoFilenameRecoveryCandidate],
        unavailable: Int
    ) {
        guard !isRecoveringShareFilenames else { return }
        guard !selected.isEmpty else {
            statusMessage = "所选照片无法读取原文件名；请确认相册访问权限及原格式"
            return
        }
        let snapshots = tasks.filter {
            $0.isShareStaging == true &&
            $0.needsShareFilenameDecision &&
            [.queued, .failed, .missingSource].contains($0.state)
        }
        guard !snapshots.isEmpty else {
            statusMessage = "队列中没有需要恢复原名的文件"
            return
        }

        isRecoveringShareFilenames = true
        statusMessage = "正在逐字节核对相册原件与 \(snapshots.count) 项待命名文件…"
        Task { @MainActor [weak self] in
            let identified: [(UUID, String)] = await Task.detached(
                priority: .userInitiated
            ) {
                var result: [(taskID: UUID, name: String, sha256: Data)] = []
                for snapshot in snapshots {
                    guard selected.contains(where: {
                        $0.byteCount == snapshot.fileSize
                    }) else { continue }
                    var stale = false
                    guard let url = try? URL(
                        resolvingBookmarkData: snapshot.bookmark,
                        options: [],
                        relativeTo: nil,
                        bookmarkDataIsStale: &stale
                    ), let digest = try? ArchiveSourceFingerprint.sha256(
                        of: url, expectedBytes: snapshot.fileSize
                    ) else { continue }
                    if let name = PhotoFilenameRecoveryPolicy.uniquelyMatchingName(
                        byteCount: snapshot.fileSize,
                        sha256: digest,
                        candidates: selected
                    ) {
                        result.append((
                            taskID: snapshot.id, name: name,
                            sha256: digest
                        ))
                    }
                }
                return PhotoFilenameRecoveryPolicy.uniquePendingMatches(
                    result
                )
            }.value

            guard let self else { return }
            defer { self.isRecoveringShareFilenames = false }
            var restored = 0
            for (taskID, filename) in identified {
                guard let task = self.tasks.first(where: {
                    $0.id == taskID && $0.needsShareFilenameDecision
                }) else { continue }
                self.renameQueuedSharedMedia(task, to: filename)
                if let index = self.tasks.firstIndex(where: { $0.id == taskID }),
                   self.tasks[index].displayName == filename {
                    self.tasks[index].shareFilenameDecision = .original
                    self.tasks[index].errorMessage =
                        "已逐字节匹配系统相册原件并恢复原文件名"
                    restored += 1
                }
            }
            self.persistTasks()
            self.statusMessage =
                "已按文件内容恢复 \(restored) 项相册原名；" +
                "\(max(0, snapshots.count - restored)) 项仍待确认。" +
                (unavailable > 0
                    ? "另外 \(unavailable) 项所选原件未能读取可靠文件名。"
                    : "")
        }
    }

    /// Explicit consent to use the temporary filename. The NAS collision
    /// guard still adds (2), (3) instead of overwriting an existing file.
    func approvePlaceholderName(for task: ArchiveTask) {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }),
              (!isRunning || tasks[index].needsShareFilenameDecision),
              tasks[index].isShareStaging == true,
              tasks[index].needsShareFilenameDecision,
              [.queued, .failed, .missingSource].contains(
                  tasks[index].state
              ) else { return }

        tasks[index].shareFilenameDecision = .placeholderApproved
        tasks[index].state = .queued
        tasks[index].transferredBytes = 0
        tasks[index].errorMessage =
            "已选择使用占位文件名；发生重名时自动追加数字后缀"
        duplicateCandidates.removeAll { $0.taskID == task.id }
        invalidateVerification()
        persistTasks()
        persistDuplicates()
        statusMessage = "已确认占位文件名：" +
            tasks[index].remoteFileName
    }

    /// Diagnose old success records without modifying any NAS or phone file.
    /// A legacy same-name/same-size match is a location *candidate*, not
    /// proof that the old upload actually wrote this file.
    func recheckCompletedArchives() {
        guard !isRecheckingArchives, !isRunning, !orchestrator.isScheduling,
              !isClosingQueue, queueStorageError == nil else { return }
        isRecheckingArchives = true
        statusMessage = "正在只读核验任务记录对应的实际 NAS 路径…"
        Task {
            defer {
                isRecheckingArchives = false
                persistTasks()
            }
            var confirmed = 0
            var foundLegacy = 0
            var missing = 0
            for index in tasks.indices {
                guard tasks[index].state == .completed else { continue }
                let snapshot = tasks[index]
                let path = snapshot.remoteVerifiedPath ??
                    snapshot.attemptedRemotePath ??
                    (snapshot.remoteRelativePath ?? snapshot.remoteFileName)
                let endpoints = snapshot.remoteEndpointURL.map { [$0] } ??
                    settings.webDAVCandidateBaseURLs
                var located = false

                for endpoint in endpoints {
                    do {
                        let service = try WebDAVArchiveService(
                            settings: settings,
                            password: webDAVPassword,
                            baseURLString: endpoint
                        )
                        let result = try await service.verifyPublishedFile(
                            at: path,
                            expectedBytes: snapshot.fileSize
                        )
                        tasks[index].remoteEndpointURL = endpoint
                        tasks[index].remoteVerifiedPath = result.remotePath
                        tasks[index].attemptedRemotePath = path

                        if snapshot.verifiedAt != nil {
                            tasks[index].verifiedAt = Date()
                            tasks[index].errorMessage = "已在原上传端点的目标目录重新确认"
                            confirmed += 1
                        } else {
                            // Old app did not record its upload endpoint.
                            // Do not equate a size match to proven delivery.
                            tasks[index].verifiedAt = nil
                            tasks[index].errorMessage =
                                "旧版上传来源未记录：已发现同名同大小候选文件，" +
                                "但不能确认就是本次上传；不会自动删除原件"
                            foundLegacy += 1
                        }
                        located = true
                        break
                    } catch {
                        continue
                    }
                }
                if !located {
                    tasks[index].verifiedAt = nil
                    tasks[index].errorMessage =
                        "未在记录的 WebDAV 目录中找到该文件；请核对实际共享映射"
                    missing += 1
                }
            }
            lastVerification = await verifyRecordedWebDAVManifest()
            TaskStore.saveVerification(lastVerification)
            statusMessage =
                "核验结束：确认 \(confirmed) 个；旧版找到候选 \(foundLegacy) 个；" +
                "未找到 \(missing) 个。点击任务查看并复制实际地址。"
        }
    }

    /// A successful upload always remains pinned to its original endpoint.
    /// Group completed tasks by that endpoint and parent directory so the
    /// final manifest needs a single PROPFIND per directory rather than
    /// N repeated listings (which can contain thousands of HEIC files).
    private func verifyRecordedWebDAVManifest() async -> BatchVerification {
        let expected = tasks.filter { $0.state != .skipped }
        let completed = expected.compactMap { task -> (
            endpoint: String, path: String, bytes: Int64
        )? in
            guard task.state == .completed,
                  task.verifiedAt != nil,
                  let endpoint = task.remoteEndpointURL,
                  let path = task.remoteVerifiedPath else {
                return nil
            }
            return (
                endpoint: endpoint,
                path: path,
                bytes: task.fileSize
            )
        }

        var verifiedCount = 0
        var verifiedBytes: Int64 = 0
        let byEndpoint = Dictionary(grouping: completed) {
            $0.endpoint
        }

        for (endpoint, entries) in byEndpoint {
            do {
                let service = try WebDAVArchiveService(
                    settings: settings,
                    password: webDAVPassword,
                    baseURLString: endpoint
                )
                let verified = await service.verifyPublishedBatch(
                    entries.map { (
                        path: $0.path, expectedBytes: $0.bytes
                    ) }
                )
                for item in entries {
                    if verified[item.path] == item.bytes {
                        verifiedCount += 1
                        verifiedBytes += item.bytes
                    }
                }
            } catch {
                // Never fall back to a different local/WAN endpoint when
                // checking the recorded upload's actual storage path.
                continue
            }
        }

        return BatchVerification(
            expectedCount: expected.count,
            expectedBytes: expected.reduce(Int64(0)) {
                $0 + $1.fileSize
            },
            verifiedCount: verifiedCount,
            verifiedBytes: verifiedBytes,
            checkedAt: Date()
        )
    }

    /// Explicitly discard the complete local archive queue. This does not
    /// delete any NAS object or the user's Photos originals. Only files
    /// owned by FileMann's disposable App Group Incoming-Share directory
    /// are purged, so importing will not re-add cleared entries on launch.
    func clearAllTasks() {
        guard queueStorageError == nil, !isClosingQueue, !isRecheckingArchives else { return }
        isClosingQueue = true
        TaskStore.setShouldResumeArchive(false)
        ArchiveBackgroundTaskScheduler.scheduleIfNeeded()
        queueGeneration += 1
        resetWebDAVBatchCache()
        orchestrator.stopForegroundWatchdog()
        orchestrator.clearPendingRequest()
        let pending = webDAVSchedulingTask
        pending?.cancel()
        worker?.cancel()
        let previousWorker = worker
        worker = nil
        let manager = WebDAVBackgroundUploadManager.shared
        manager.cancelAll()
        isRunning = false
        bytesPerSecond = 0
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTask()

        Task { @MainActor in
            defer { isClosingQueue = false }
            await pending?.value
            await previousWorker?.value
            for _ in 0..<30 {
                if !(await manager.hasAnySubmittedTasks()) { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !(await manager.hasAnySubmittedTasks()), queueStorageError == nil else {
                statusMessage = "系统仍有未结束的上传，保留队列及暂存，请稍后重试清空"
                return
            }
            var removed = Set<UUID>()
            var failures = 0
            for task in tasks {
                do {
                    try discardTaskStaging(task)
                    removed.insert(task.id)
                } catch { failures += 1 }
            }
            tasks.removeAll { removed.contains($0.id) }
            guard persistTasks() else { return }
            duplicateCandidates.removeAll { removed.contains($0.taskID) }
            persistDuplicates()
            invalidateVerification()
            for receipt in WebDAVBackgroundReceiptStore.load() where removed.contains(receipt.taskID) {
                WebDAVBackgroundReceiptStore.remove(receipt)
            }
            statusMessage = failures == 0
                ? "已清空归档任务及其暂存；未删除 NAS 或相册原件"
                : "已清理 \(removed.count) 项；\(failures) 项暂存清理失败，仍保留任务"
        }
    }

    func clearCompleted() {
        guard queueStorageError == nil, !isClosingQueue, !isRunning,
              !orchestrator.isScheduling, !isRecheckingArchives else {
            statusMessage = "请等待当前传输和校验结束再清理任务记录"
            return
        }
        var removed = Set<UUID>()
        for index in tasks.indices {
            let task = tasks[index]
            if task.state == .completed && task.verifiedAt != nil {
                cleanupShareStaging(at: index)
                if task.isShareStaging != true || tasks[index].sourceDeleted {
                    removed.insert(task.id)
                }
            } else if task.state == .skipped && task.isShareStaging != true {
                removed.insert(task.id)
            }
        }
        guard queueStorageError == nil else { return }
        tasks.removeAll { removed.contains($0.id) }
        guard persistTasks() else { return }
        duplicateCandidates.removeAll { removed.contains($0.taskID) }
        persistDuplicates()
        invalidateVerification()
        statusMessage = "已清理 \(removed.count) 条记录；保留仍需处理的暂存"
    }

    func task(for candidate: DuplicateCandidate) -> ArchiveTask? {
        tasks.first { $0.id == candidate.taskID }
    }

    private func startWebDAV(retryFailed: Bool = false) {
        if retryFailed { manualRetryPending = true }
        guard queueStorageError == nil, !isClosingQueue,
              TaskStore.shouldResumeArchive(), Date() >= nextPreparationAt else { return }
        guard settings.isValid, settings.hasWebDAVArchiveDirectory else {
            isRunning = false
            statusMessage = "请先配置可写的 QNAP WebDAV 归档目录"
            if UIApplication.shared.applicationState == .active { isShowingSettings = true }
            return
        }
        guard orchestrator.begin() else { return }
        let generation = queueGeneration
        let manual = manualRetryPending
        manualRetryPending = false
        if !isRunning {
            speedSampleDate = Date()
            speedSampleBytes = transferredBytes
            bytesPerSecond = 0
        }
        isRunning = true

        webDAVSchedulingTask = Task { @MainActor in
            defer {
                webDAVSchedulingTask = nil
                let again = orchestrator.finish()
                if again && !isClosingQueue && queueStorageError == nil &&
                    TaskStore.shouldResumeArchive() {
                    startWebDAV()
                }
            }
            do {
                let existingIDs = await restoreWebDAVBackgroundTasks()
                guard generation == queueGeneration, !Task.isCancelled,
                      queueStorageError == nil, TaskStore.shouldResumeArchive() else { return }

                let now = Date()
                for index in tasks.indices {
                    let row = tasks[index]
                    guard !existingIDs.contains(row.id) else { continue }
                    if row.state == .paused ||
                       (row.state == .failed && (manual || (row.nextRetryAt.map { $0 <= now } ?? false))) ||
                       (row.state == .missingSource && manual) {
                        tasks[index].state = .queued
                        tasks[index].nextRetryAt = nil
                        if manual { tasks[index].retryCount = 0 }
                    }
                }
                guard persistTasks() else { return }
                await recoverInterruptedPublishedFiles(excluding: existingIDs)
                guard generation == queueGeneration, !Task.isCancelled,
                      queueStorageError == nil, TaskStore.shouldResumeArchive() else { return }
                let manager = WebDAVBackgroundUploadManager.shared
                manager.resumeAll()

                if !tasks.contains(where: { $0.state == .queued && !$0.needsShareFilenameDecision }) {
                    settleTransferStatus()
                    await finishWebDAVBatchIfPossible()
                    return
                }

                let service: WebDAVArchiveService
                let uploadMode: WebDAVUploadMode
                if let cached = webDAVBatchService, let mode = webDAVBatchMode,
                   webDAVBatchSettings == settings, webDAVBatchPassword == webDAVPassword {
                    service = cached
                    uploadMode = mode
                } else {
                    let resolved = try await makeReachableWebDAVService()
                    guard generation == queueGeneration, !Task.isCancelled else { return }
                    let mode = try await resolved.preferredUploadMode()
                    guard generation == queueGeneration, !Task.isCancelled else { return }
                    webDAVBatchService = resolved
                    webDAVBatchMode = mode
                    webDAVBatchSettings = settings
                    webDAVBatchPassword = webDAVPassword
                    service = resolved
                    uploadMode = mode
                }
                preparationFailures = 0
                nextPreparationAt = .distantPast

                let localLAN = WebDAVUploadSchedulingPolicy.usesLocalLAN(
                    endpoint: service.baseURLString, settings: settings
                )
                let foreground = UIApplication.shared.applicationState == .active
                let limit = TransferExecutionPolicy.slotLimit(isForeground: foreground, localLAN: localLAN)
                var inFlightIDs = existingIDs
                var inFlightSizes = tasks.filter { inFlightIDs.contains($0.id) }.map(\.fileSize)
                if inFlightIDs.count >= limit {
                    settleTransferStatus()
                    return
                }

                _ = try await scanForDuplicates(using: service, excludingTaskIDs: existingIDs)
                guard generation == queueGeneration, !Task.isCancelled else { return }
                try await applyResolvedDuplicates(using: service)
                guard generation == queueGeneration, !Task.isCancelled, queueStorageError == nil else { return }

                let duplicateIDs = Set(duplicateCandidates.map(\.taskID))
                if unresolvedDuplicateCount > 0 && foreground { isShowingDuplicateReview = true }
                let order = tasks.enumerated().filter {
                    $0.element.state == .queued &&
                    !$0.element.needsShareFilenameDecision &&
                    !duplicateIDs.contains($0.element.id)
                }.sorted {
                    let a = WebDAVUploadSchedulingPolicy.priority(for: $0.element.fileSize)
                    let b = WebDAVUploadSchedulingPolicy.priority(for: $1.element.fileSize)
                    return a == b ? $0.offset < $1.offset : a < b
                }.map { $0.element.id }

                for id in order {
                    guard generation == queueGeneration, !Task.isCancelled,
                          queueStorageError == nil, TaskStore.shouldResumeArchive() else { return }
                    guard let index = tasks.firstIndex(where: { $0.id == id }),
                          tasks[index].state == .queued, !inFlightIDs.contains(id) else { continue }
                    if inFlightIDs.count >= limit { break }
                    guard scannedDuplicateTaskIDsThisPass.contains(id) ||
                          checkedDuplicateTaskIDs.contains(id) else { continue }
                    let snapshot = tasks[index]
                    if snapshot.fileSize <= 0 {
                        tasks[index].state = .failed
                        tasks[index].errorMessage = "源文件大小为 0"
                        continue
                    }
                    let sameSize = inFlightSizes.contains(snapshot.fileSize)
                    let different = localLAN && sameSize &&
                        snapshot.fileSize <= WebDAVUploadSchedulingPolicy.largeFileThresholdBytes &&
                        canOverlapSameSizeOnLAN(candidate: snapshot, inFlightIDs: inFlightIDs)
                    guard WebDAVUploadSchedulingPolicy.canSchedule(
                        fileSize: snapshot.fileSize, inFlightSizes: inFlightSizes,
                        isLocalLAN: localLAN, verifiedDifferentContentAtSameSize: different
                    ) else { continue }

                    do {
                        let source = try resolveBookmark(snapshot.bookmark)
                        let sourceName = snapshot.remoteRelativePath.map { ($0 as NSString).lastPathComponent } ?? snapshot.displayName
                        let relativeDirectory = snapshot.remoteRelativePath.map { ($0 as NSString).deletingLastPathComponent }
                        var candidate = snapshot
                        var path = service.desiredRemotePath(for: candidate)
                        var suffix = 2
                        while true {
                            let reserved = tasks.contains { peer in
                                peer.id != id && inFlightIDs.contains(peer.id) &&
                                peer.remoteEndpointURL == service.baseURLString &&
                                peer.attemptedRemotePath == path
                            }
                            var exists = reserved
                            if !reserved { exists = await service.remoteFileSize(atPath: path) != nil }
                            guard generation == queueGeneration, !Task.isCancelled else { return }
                            if !exists { break }
                            guard suffix <= 10000 else { throw WebDAVArchiveError.remoteConflict(sourceName) }
                            let name = FileMannShareFileNaming.addingDuplicateSuffix(to: sourceName, number: suffix)
                            candidate.remoteFileName = name
                            if let relativeDirectory {
                                candidate.remoteRelativePath = relativeDirectory.isEmpty || relativeDirectory == "."
                                    ? name : (relativeDirectory as NSString).appendingPathComponent(name)
                            }
                            path = service.desiredRemotePath(for: candidate)
                            suffix += 1
                        }
                        try await service.prepareParentDirectory(for: path)
                        guard generation == queueGeneration, !Task.isCancelled,
                              TaskStore.shouldResumeArchive(),
                              let current = tasks.firstIndex(where: { $0.id == id }),
                              tasks[current].state == .queued,
                              tasks[current].bookmark == snapshot.bookmark,
                              tasks[current].displayName == snapshot.displayName else { continue }
                        let partial = uploadMode == .atomicMove
                            ? path + ".filemann-" + id.uuidString.lowercased() + ".partial" : path
                        var request = try service.makeUploadRequest(path: partial, failIfExists: uploadMode == .directPut)
                        request.allowsCellularAccess = !settings.webDAVWiFiOnly
                        let lane = TransferExecutionPolicy.lane(
                            isForeground: UIApplication.shared.applicationState == .active,
                            fileSize: snapshot.fileSize
                        )
                        let attempt = UUID()
                        tasks[current].remoteFileName = candidate.remoteFileName
                        tasks[current].remoteRelativePath = candidate.remoteRelativePath
                        tasks[current].remoteEndpointURL = service.baseURLString
                        tasks[current].attemptedRemotePath = path
                        tasks[current].uploadAttemptID = attempt
                        tasks[current].uploadLane = lane
                        tasks[current].lastAppliedReceiptAt = nil
                        tasks[current].nextRetryAt = nil
                        tasks[current].verifiedAt = nil
                        tasks[current].completionKind = nil
                        tasks[current].transferredBytes = 0
                        tasks[current].state = .uploading
                        tasks[current].errorMessage = lane == .foreground ? "前台并发上传" : "已提交系统后台"
                        // Write-ahead checkpoint before URLSession.resume().
                        guard persistTasks() else { return }
                        try manager.schedule(
                            taskID: id, sourceURL: source, request: request,
                            partialPath: partial, finalPath: path,
                            expectedBytes: snapshot.fileSize, baseURLString: service.baseURLString,
                            uploadMode: uploadMode, usesLocalLAN: localLAN, attemptID: attempt, lane: lane
                        )
                        inFlightIDs.insert(id)
                        inFlightSizes.append(snapshot.fileSize)
                    } catch {
                        guard generation == queueGeneration,
                              let current = tasks.firstIndex(where: { $0.id == id }) else { return }
                        if isSourceAccessError(error) {
                            tasks[current].state = .missingSource
                            tasks[current].errorMessage = error.localizedDescription
                        } else {
                            registerTransferFailure(at: current, message: error.localizedDescription,
                                retryable: TransferExecutionPolicy.isRetryableNetwork(error))
                        }
                        guard persistTasks() else { return }
                    }
                }
                guard persistTasks() else { return }
                settleTransferStatus()
                await finishWebDAVBatchIfPossible()
            } catch is CancellationError {
                if generation == queueGeneration { isRunning = false }
            } catch {
                if generation == queueGeneration {
                    resetWebDAVBatchCache()
                    preparationFailures += 1
                    nextPreparationAt = Date().addingTimeInterval(
                        min(60, pow(2, Double(min(preparationFailures, 4))) * 5)
                    )
                    isRunning = false
                    statusMessage = "连接或准备失败，保留队列：" + error.localizedDescription
                }
            }
        }
    }

    private func settleTransferStatus() {
        let active = tasks.filter { $0.state == .uploading }
        let queued = tasks.filter { $0.state == .queued && !$0.needsShareFilenameDecision }
        let retrying = tasks.filter { $0.state == .failed && $0.nextRetryAt != nil }
        isRunning = !active.isEmpty
        if !active.isEmpty {
            let foreground = active.filter { $0.uploadLane == .foreground }.count
            statusMessage = "前台 \(foreground) 项 · 系统后台 \(active.count - foreground) 项 · 排队 \(queued.count) 项"
        } else if !retrying.isEmpty {
            statusMessage = "\(retrying.count) 项网络中断，等待自动退避重试"
        } else if unresolvedDuplicateCount > 0 || unresolvedShareNamesCount > 0 {
            statusMessage = "待处理：重复 \(unresolvedDuplicateCount) 项，待命名 \(unresolvedShareNamesCount) 项"
        } else if !queued.isEmpty {
            statusMessage = "队列已保留，等待下一轮调度"
        }
    }

    /// Calculate content signatures only for equal-sized LAN contenders.
    /// This permits parallel photos with the same size, but never queues
    /// identical bytes simultaneously before the NAS duplicate review.
    private func sourceFingerprint(for task: ArchiveTask) throws -> Data {
        if let cached = sourceFingerprintCache[task.id] {
            return cached
        }
        let sourceURL = try resolveBookmark(task.bookmark)
        let fingerprint = try ArchiveSourceFingerprint.sha256(
            of: sourceURL, expectedBytes: task.fileSize
        )
        sourceFingerprintCache[task.id] = fingerprint
        return fingerprint
    }

    private func canOverlapSameSizeOnLAN(
        candidate: ArchiveTask,
        inFlightIDs: Set<UUID>
    ) -> Bool {
        let sameSizePeers = tasks.filter {
            inFlightIDs.contains($0.id) &&
            $0.fileSize == candidate.fileSize
        }
        guard !sameSizePeers.isEmpty else { return false }
        do {
            let digest = try sourceFingerprint(for: candidate)
            for peer in sameSizePeers {
                if try sourceFingerprint(for: peer) == digest {
                    return false
                }
            }
            return true
        } catch {
            // When a scoped source can no longer be opened, keep the
            // conservative serial behavior rather than risk duplicates.
            return false
        }
    }

    private func scanForDuplicates(
        using service: WebDAVArchiveService,
        excludingTaskIDs activeTaskIDs: Set<UUID> = []
    ) async throws -> Bool {
        let knownTaskIDs = Set(duplicateCandidates.map(\.taskID))
        // Completed files are already in the live NAS inventory. Counting
        // them as pending forced perpetual rechecks on later callbacks.
        let sizeCounts = Dictionary(
            tasks.filter {
                [.queued, .uploading].contains($0.state)
            }.map { ($0.fileSize, 1) },
            uniquingKeysWith: +
        )
        scannedDuplicateTaskIDsThisPass.removeAll()
        // The first foreground start can review all duplicates together.
        // A short system wake should examine only the next 64 candidates;
        // the rest stay queued until the next refill, never unchecked PUT.
        let limit = UIApplication.shared.applicationState == .active
            ? 16
            : WebDAVUploadSchedulingPolicy.maximumPreparedSmallUploads
        let candidateIndices = tasks.indices.filter { index in
            let task = tasks[index]
            // Failed tasks wait for explicit retry; they cannot starve
            // the healthy queued tail during an opportunistic wake.
            return task.state == .queued &&
                !activeTaskIDs.contains(task.id) &&
                !knownTaskIDs.contains(task.id) &&
                !checkedDuplicateTaskIDs.contains(task.id) &&
                !task.needsShareFilenameDecision
        }.sorted { first, second in
            let a = WebDAVUploadSchedulingPolicy.priority(
                for: tasks[first].fileSize
            )
            let b = WebDAVUploadSchedulingPolicy.priority(
                for: tasks[second].fileSize
            )
            return a == b ? first < second : a < b
        }
        let candidates = Array(candidateIndices.prefix(limit).map {
            tasks[$0]
        })

        guard !candidates.isEmpty else { return false }

        var found = false
        for (offset, task) in candidates.enumerated() {
            try Task.checkCancellation()
            statusMessage =
                "正在通过 WebDAV 检查重复文件 \(offset + 1)/\(candidates.count)：\(task.displayName)"

            do {
                let sourceURL = try resolveBookmark(task.bookmark)
                if let remote = try await service.findExactDuplicate(
                    task: task,
                    sourceURL: sourceURL
                ) {
                    guard tasks.contains(where: { $0.id == task.id }) else {
                        return false
                    }
                    duplicateCandidates.append(
                        DuplicateCandidate(
                            taskID: task.id,
                            remotePath: remote.path,
                            remoteName: remote.name,
                            fileSize: remote.size
                        )
                    )
                    found = true
                    persistDuplicates()
                }
                // A successful negative check unlocks only this pass.
                // Same-sized files are checked again after a newly
                // published peer appears, avoiding intra-batch duplicates.
                scannedDuplicateTaskIDsThisPass.insert(task.id)
                if sizeCounts[task.fileSize] == 1 {
                    checkedDuplicateTaskIDs.insert(task.id)
                }
            } catch WebDAVArchiveError.sourceUnavailable {
                if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                    tasks[index].state = .missingSource
                    tasks[index].errorMessage =
                        WebDAVArchiveError.sourceUnavailable.localizedDescription
                }
            }
        }

        return found
    }

    private func applyResolvedDuplicates(using service: WebDAVArchiveService) async throws {
        let generation = queueGeneration
        for candidate in duplicateCandidates where candidate.decision != .unresolved {
            try Task.checkCancellation()
            guard generation == queueGeneration, queueStorageError == nil,
                  let index = tasks.firstIndex(where: { $0.id == candidate.taskID }),
                  tasks[index].state == .queued else { continue }
            let snapshot = tasks[index]
            do {
                let source = try resolveBookmark(snapshot.bookmark)
                _ = try await service.verifyPublishedFile(at: candidate.remotePath, expectedBytes: candidate.fileSize)
                guard try await service.exactCompare(sourceURL: source, remotePath: candidate.remotePath,
                                                    sourceAlreadyScoped: false) else {
                    throw WebDAVArchiveError.remoteConflict(candidate.remoteName)
                }
                guard generation == queueGeneration, !Task.isCancelled,
                      TaskStore.shouldResumeArchive(),
                      let current = tasks.firstIndex(where: { $0.id == candidate.taskID }),
                      tasks[current].state == .queued,
                      duplicateCandidates.contains(candidate) else { continue }

                if candidate.decision == .keepPhone {
                    guard persistTasks() else { return }
                    try await service.deleteRemoteFile(at: candidate.remotePath)
                    guard generation == queueGeneration,
                          let row = tasks.firstIndex(where: { $0.id == candidate.taskID }) else { return }
                    tasks[row].state = .skipped
                    tasks[row].transferredBytes = 0
                    tasks[row].shouldDeleteSource = false
                    tasks[row].errorMessage = "重复文件：仅保留手机原件"
                } else {
                    tasks[current].state = .completed
                    tasks[current].transferredBytes = snapshot.fileSize
                    tasks[current].remoteVerifiedPath = candidate.remotePath
                    tasks[current].attemptedRemotePath = candidate.remotePath
                    tasks[current].remoteEndpointURL = service.baseURLString
                    tasks[current].verifiedAt = Date()
                    tasks[current].completionKind = .alreadyOnNAS
                    tasks[current].shouldDeleteSource = candidate.decision == .keepNAS
                    tasks[current].nextRetryAt = nil
                    tasks[current].errorMessage = "已核实 NAS 重复副本"
                }
                guard persistTasks() else { return }
                if let row = tasks.firstIndex(where: { $0.id == candidate.taskID }),
                   tasks[row].state == .completed {
                    cleanupShareStaging(at: row)
                    guard persistTasks() else { return }
                }
            } catch {
                guard generation == queueGeneration,
                      let current = tasks.firstIndex(where: { $0.id == candidate.taskID }) else { continue }
                if let choice = duplicateCandidates.firstIndex(where: { $0.id == candidate.id }) {
                    duplicateCandidates[choice].decision = .unresolved
                    persistDuplicates()
                }
                tasks[current].errorMessage = "重复副本已变化或无法核验，需重新确认：" + error.localizedDescription
                guard persistTasks() else { return }
            }
        }
    }

    private func installWebDAVObservers() {
        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: .fileMannWebDAVProgress, object: nil, queue: .main
        ) { [weak self] note in
            guard let id = note.userInfo?["taskID"] as? UUID,
                  let sent = note.userInfo?["sent"] as? Int64 else { return }
            let attempt = note.userInfo?["attemptID"] as? UUID
            Task { @MainActor in
                guard let self,
                      let index = self.tasks.firstIndex(where: { $0.id == id }),
                      self.tasks[index].state == .uploading,
                      self.tasks[index].uploadAttemptID == attempt,
                      TaskStore.shouldResumeArchive() else { return }
                self.updateProgress(id: id, bytes: sent)
            }
        })
        for event in [Notification.Name.fileMannWebDAVCompleted, .fileMannWebDAVFailed] {
            notificationObservers.append(center.addObserver(
                forName: event, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.queueStorageError == nil,
                          !self.isClosingQueue else { return }
                    self.applyBackgroundReceipts()
                    if TaskStore.shouldResumeArchive() { self.startWebDAV() }
                    else { self.isRunning = false }
                }
            })
        }
    }

    private func registerTransferFailure(at index: Int, message: String,
                                         retryable: Bool, handoff: Bool = false) {
        tasks[index].state = .failed
        tasks[index].errorMessage = message
        tasks[index].nextRetryAt = nil
        tasks[index].transferredBytes = 0
        if handoff {
            tasks[index].state = TaskStore.shouldResumeArchive() ? .queued : .paused
            return
        }
        let count = (tasks[index].retryCount ?? 0) + 1
        tasks[index].retryCount = count
        if retryable, let delay = TransferExecutionPolicy.retryDelay(afterFailures: count) {
            tasks[index].nextRetryAt = Date().addingTimeInterval(delay)
            tasks[index].errorMessage = "网络重试 \(count)/\(TransferExecutionPolicy.maximumRetries)：\(message)"
        }
    }

    /// Commit the exact-attempt receipt before releasing app-owned staging.
    /// Replaying a callback after a crash must neither double-count a retry
    /// nor allow a stale attempt to mark a newer PUT complete.
    private func applyBackgroundReceipts() {
        guard queueStorageError == nil, !isClosingQueue else { return }
        for receipt in WebDAVBackgroundReceiptStore.load() {
            guard let index = tasks.firstIndex(where: { $0.id == receipt.taskID }),
                  receipt.matchesCurrentAttempt(tasks[index]) else {
                WebDAVBackgroundReceiptStore.remove(receipt)
                continue
            }
            if let applied = tasks[index].lastAppliedReceiptAt, applied >= receipt.recordedAt {
                if tasks[index].state == .completed {
                    cleanupShareStaging(at: index)
                    guard persistTasks() else { return }
                }
                WebDAVBackgroundReceiptStore.remove(receipt)
                continue
            }
            switch receipt.outcome {
            case .verified:
                guard receipt.matchesVerifiedUpload(tasks[index]),
                      let endpoint = receipt.endpoint, let path = receipt.remotePath,
                      let size = receipt.remoteSize else {
                    WebDAVBackgroundReceiptStore.remove(receipt)
                    continue
                }
                tasks[index].transferredBytes = size
                tasks[index].remoteVerifiedPath = path
                tasks[index].remoteEndpointURL = endpoint
                tasks[index].verifiedAt = receipt.recordedAt
                tasks[index].completionKind = .uploaded
                tasks[index].state = .completed
                tasks[index].nextRetryAt = nil
                tasks[index].errorMessage = "NAS 实际目录已确认文件"
                if webDAVBatchService?.baseURLString == endpoint {
                    webDAVBatchService?.recordPublishedFile(path: path, size: size)
                }
            case .failed:
                if tasks[index].state != .completed {
                    registerTransferFailure(at: index, message: receipt.message ?? "上传未完成",
                        retryable: receipt.retryable == true, handoff: receipt.handoff == true)
                }
            }
            tasks[index].lastAppliedReceiptAt = receipt.recordedAt
            lastProgressUIUpdate.removeValue(forKey: receipt.taskID)
            guard persistTasks() else { return }
            if tasks[index].state == .completed {
                cleanupShareStaging(at: index)
                guard persistTasks() else { return }
            }
            WebDAVBackgroundReceiptStore.remove(receipt)
        }
    }

    /// An ambiguous PUT is checked against the actual previous endpoint
    /// and source bytes. A matching path and size alone cannot prove success.
    private func recoverInterruptedPublishedFiles(excluding activeIDs: Set<UUID>) async {
        let generation = queueGeneration
        let snapshots = tasks.filter {
            $0.state == .queued && !activeIDs.contains($0.id) &&
            !$0.needsShareFilenameDecision && $0.verifiedAt == nil &&
            $0.remoteEndpointURL != nil && $0.attemptedRemotePath != nil &&
            checkedRecoveryAttempts[$0.id] != ($0.uploadAttemptID ?? $0.id)
        }
        var services: [String: WebDAVArchiveService] = [:]
        for snapshot in snapshots {
            guard generation == queueGeneration, !Task.isCancelled,
                  TaskStore.shouldResumeArchive(),
                  let endpoint = snapshot.remoteEndpointURL,
                  let path = snapshot.attemptedRemotePath else { return }
            do {
                let service: WebDAVArchiveService
                if let cached = services[endpoint] { service = cached }
                else {
                    service = try WebDAVArchiveService(settings: settings, password: webDAVPassword,
                                                       baseURLString: endpoint)
                    services[endpoint] = service
                }
                let source = try resolveBookmark(snapshot.bookmark)
                var result = try await recoverExactFile(service: service, path: path, task: snapshot, source: source)
                if result == nil {
                    let partial = path + ".filemann-" + snapshot.id.uuidString.lowercased() + ".partial"
                    let verifiedPartial = try await recoverExactFile(service: service, path: partial,
                                                                    task: snapshot, source: source)
                    if verifiedPartial != nil,
                       await service.remoteFileSize(atPath: path) == nil,
                       generation == queueGeneration, !Task.isCancelled,
                       TaskStore.shouldResumeArchive() {
                        result = try await service.finalizeBackgroundUpload(
                            partialPath: partial, finalPath: path,
                            expectedBytes: snapshot.fileSize, uploadMode: .atomicMove
                        )
                    }
                }
                guard generation == queueGeneration, !Task.isCancelled,
                      let index = tasks.firstIndex(where: { $0.id == snapshot.id }),
                      tasks[index].state == .queued,
                      tasks[index].uploadAttemptID == snapshot.uploadAttemptID,
                      tasks[index].attemptedRemotePath == path,
                      tasks[index].remoteEndpointURL == endpoint else { continue }
                checkedRecoveryAttempts[snapshot.id] = snapshot.uploadAttemptID ?? snapshot.id
                guard let result else { continue }
                tasks[index].state = .completed
                tasks[index].transferredBytes = result.remoteSize
                tasks[index].remoteVerifiedPath = result.remotePath
                tasks[index].verifiedAt = Date()
                tasks[index].completionKind = .uploaded
                tasks[index].nextRetryAt = nil
                tasks[index].errorMessage = "恢复成功：原 NAS 端点及内容已核验"
                guard persistTasks() else { return }
                cleanupShareStaging(at: index)
                guard persistTasks() else { return }
                if webDAVBatchService?.baseURLString == endpoint {
                    webDAVBatchService?.recordPublishedFile(path: result.remotePath, size: result.remoteSize)
                }
                invalidateVerification()
            } catch is CancellationError {
                return
            } catch {
                // Preserve the exact previous endpoint until the old write
                // has been resolved. Do not blindly PUT to another share.
                guard generation == queueGeneration,
                      let index = tasks.firstIndex(where: { $0.id == snapshot.id }),
                      tasks[index].state == .queued,
                      tasks[index].uploadAttemptID == snapshot.uploadAttemptID else { continue }
                if isSourceAccessError(error) {
                    tasks[index].state = .missingSource
                    tasks[index].errorMessage = error.localizedDescription
                } else {
                    registerTransferFailure(at: index, message: "原上传端点待核验：" + error.localizedDescription,
                                            retryable: true)
                }
                guard persistTasks() else { return }
            }
        }
    }

    private func recoverExactFile(service: WebDAVArchiveService, path: String,
                                  task: ArchiveTask, source: URL) async throws -> ArchiveResult? {
        do {
            let result = try await service.verifyPublishedFile(at: path, expectedBytes: task.fileSize)
            guard try await service.exactCompare(sourceURL: source, remotePath: path,
                                                sourceAlreadyScoped: false) else { return nil }
            return result
        } catch WebDAVArchiveError.remoteFileNotListed {
            return nil
        } catch WebDAVArchiveError.remoteFileSizeMismatch {
            return nil
        }
    }

    func refillAfterSystemWake() async -> Bool {
        guard queueStorageError == nil, !isClosingQueue else { return false }
        applyBackgroundReceipts()
        guard queueStorageError == nil else { return false }
        guard TaskStore.shouldResumeArchive() else { return true }
        startWebDAV()
        if let scheduling = webDAVSchedulingTask {
            await withTaskCancellationHandler {
                await scheduling.value
            } onCancel: {
                scheduling.cancel()
            }
        }
        return !Task.isCancelled && queueStorageError == nil
    }

    private func resumeForegroundWatchdog() {
        orchestrator.startForegroundWatchdog { [weak self] in
            guard let self, UIApplication.shared.applicationState == .active,
                  TaskStore.shouldResumeArchive(), self.queueStorageError == nil,
                  !self.orchestrator.isScheduling, !self.isClosingQueue else { return }
            let now = Date()
            let runnable = self.tasks.contains { row in
                if row.state == .uploading || row.state == .paused { return true }
                if row.state == .failed { return row.nextRetryAt.map { $0 <= now } ?? false }
                if row.state == .queued && !row.needsShareFilenameDecision {
                    return !self.duplicateCandidates.contains {
                        $0.taskID == row.id && $0.decision == .unresolved
                    }
                }
                return false
            }
            guard runnable else { return }
            _ = await self.refillAfterSystemWake()
        }
    }

    func resumeOnForegroundIfNeeded() {
        resumeForegroundWatchdog()
        Task { @MainActor in
            _ = await refillAfterSystemWake()
        }
    }

    func enterBackground() {
        orchestrator.stopForegroundWatchdog()
        guard TaskStore.shouldResumeArchive(), queueStorageError == nil, !isClosingQueue else { return }
        beginBackgroundTask()
        ArchiveBackgroundTaskScheduler.scheduleIfNeeded()
        Task { @MainActor in
            await WebDAVBackgroundUploadManager.shared.handoffForegroundTransfers()
            _ = await refillAfterSystemWake()
            endBackgroundTask()
        }
    }

    @discardableResult
    private func restoreWebDAVBackgroundTasks() async -> Set<UUID> {
        guard settings.transport == .webDAV, queueStorageError == nil else { return [] }
        WebDAVBackgroundUploadManager.shared.reconnectBackgroundSession()
        applyBackgroundReceipts()
        let active = await WebDAVBackgroundUploadManager.shared.activeTaskIDs()
        applyBackgroundReceipts()
        guard queueStorageError == nil else { return active }
        let settled = Set(tasks.filter { $0.lastAppliedReceiptAt != nil }.map(\.id))
        _ = BackgroundTransferReconciliation.reconcile(tasks: &tasks,
            activeIDs: active.subtracting(settled), shouldResume: TaskStore.shouldResumeArchive())
        _ = persistTasks()
        return active
    }

    private func finishWebDAVBatchIfPossible() async {
        guard settings.transport == .webDAV, queueStorageError == nil,
              !isClosingQueue, TaskStore.shouldResumeArchive() else { return }

        if tasks.contains(where: {
            $0.state == .uploading ||
            $0.state == .queued ||
            $0.state == .paused ||
            ($0.state == .failed && $0.nextRetryAt != nil)
        }) {
            return
        }

        isRunning = false
        resetWebDAVBatchCache()
        TaskStore.setShouldResumeArchive(false)
        ArchiveBackgroundTaskScheduler.scheduleIfNeeded()

        if tasks.contains(where: {
            $0.state == .failed || $0.state == .missingSource
        }) {
            statusMessage = "部分文件未完成，未执行整批删除"
            return
        }

        do {
            let snapshot = tasks
            let generation = queueGeneration
            let policy = settings
            let verification = await verifyRecordedWebDAVManifest()
            guard generation == queueGeneration, tasks == snapshot, policy == settings,
                  !Task.isCancelled, !isClosingQueue, queueStorageError == nil else { return }
            lastVerification = verification
            TaskStore.saveVerification(verification)

            guard verification.passed, persistTasks() else {
                statusMessage =
                    "WebDAV 整批校验失败：清单 \(verification.expectedCount) 个 / " +
                    "\(ByteFormat.string(verification.expectedBytes))，NAS 已确认 " +
                    "\(verification.verifiedCount) 个 / " +
                    "\(ByteFormat.string(verification.verifiedBytes))。未删除手机源文件。"
                return
            }

            if tasks.contains(where: {
                $0.state == .completed &&
                !$0.sourceDeleted &&
                $0.shouldCleanupLocalCopy(
                    defaultDeleteAfterArchive: settings.deleteAfterArchive
                )
            }) {
                // Used only to safely clean local sources after a
                // per-endpoint remote manifest check has passed.
                let service = try WebDAVArchiveService(
                    settings: settings,
                    password: webDAVPassword
                )
                var deletionFailures = 0

                for index in tasks.indices {
                    guard tasks[index].state == .completed,
                          !tasks[index].sourceDeleted,
                          tasks[index].shouldCleanupLocalCopy(
                              defaultDeleteAfterArchive: settings.deleteAfterArchive
                          ) else {
                        continue
                    }

                    if tasks[index].isShareStaging == true {
                        cleanupShareStaging(at: index)
                        if !tasks[index].sourceDeleted { deletionFailures += 1 }
                        guard persistTasks() else { return }
                        continue
                    }
                    do {
                        let sourceURL = try resolveBookmark(tasks[index].bookmark)
                        try service.deleteSourceFile(at: sourceURL)
                        tasks[index].sourceDeleted = true
                    } catch {
                        deletionFailures += 1
                        tasks[index].errorMessage =
                            "NAS 整批校验已通过，但本地文件删除失败：\(error.localizedDescription)"
                    }

                    guard persistTasks() else { return }
                }

                if deletionFailures == 0 {
                    statusMessage =
                        "后台归档完成并通过整批校验：\(verification.verifiedCount) 个 / " +
                        "\(ByteFormat.string(verification.verifiedBytes))。本地副本已按设置删除。"
                } else {
                    statusMessage =
                        "后台归档与整批校验通过，但有 \(deletionFailures) 个本地文件删除失败。"
                }
            } else {
                statusMessage =
                    "后台归档完成并通过整批校验：\(verification.verifiedCount) 个 / " +
                    "\(ByteFormat.string(verification.verifiedBytes))。本地副本已保留。"
            }
        } catch {
            statusMessage = "WebDAV 整批校验失败：\(error.localizedDescription)"
        }
    }

    private func runQueue() async {
        defer {
            isRunning = false
            worker = nil
            UIApplication.shared.isIdleTimerDisabled = false
            endBackgroundTask()
            persistTasks()
        }

        do {
            let service = try SMBArchiveService(settings: settings, password: password)
            try await service.connectAndPrepare()

            let foundNewDuplicates = try await scanForDuplicates(using: service)
            if foundNewDuplicates || unresolvedDuplicateCount > 0 {
                isShowingDuplicateReview = true
                statusMessage = "发现 \(unresolvedDuplicateCount) 个内容完全相同的文件，请先选择保留方式"
                return
            }

            try await applyResolvedDuplicates(using: service)

            let ids = tasks
                .filter { $0.state != .completed && $0.state != .skipped }
                .map(\.id)

            for id in ids {
                try Task.checkCancellation()
                guard let index = tasks.firstIndex(where: { $0.id == id }) else { continue }

                tasks[index].state = .uploading
                tasks[index].errorMessage = nil
                persistTasks()

                let taskSnapshot = tasks[index]

                do {
                    let sourceURL = try resolveBookmark(taskSnapshot.bookmark)

                    let result = try await service.archive(
                        task: taskSnapshot,
                        sourceURL: sourceURL,
                        progress: { [weak self] bytes in
                            Task { @MainActor in
                                self?.updateProgress(id: id, bytes: bytes)
                            }
                        }
                    )

                    guard let current = tasks.firstIndex(where: { $0.id == id }) else { continue }
                    tasks[current].transferredBytes = result.remoteSize
                    tasks[current].remoteVerifiedPath = result.remotePath
                    tasks[current].state = .completed
                    cleanupShareStaging(at: current)
                    persistTasks()
                } catch is CancellationError {
                    if let current = tasks.firstIndex(where: { $0.id == id }) {
                        tasks[current].state = .paused
                    }
                    persistTasks()
                    return
                } catch {
                    guard let current = tasks.firstIndex(where: { $0.id == id }) else { continue }
                    tasks[current].state = isSourceAccessError(error) ? .missingSource : .failed
                    tasks[current].errorMessage = error.localizedDescription
                    persistTasks()
                }
            }

            let verification = await service.verifyManifest(tasks)
            lastVerification = verification
            TaskStore.saveVerification(verification)

            guard verification.passed else {
                statusMessage = "整批校验失败：手机清单 \(verification.expectedCount) 个 / \(ByteFormat.string(verification.expectedBytes))，NAS 已确认 \(verification.verifiedCount) 个 / \(ByteFormat.string(verification.verifiedBytes))。未删除任何手机源文件。"
                return
            }

            if tasks.contains(where: {
                $0.state == .completed &&
                !$0.sourceDeleted &&
                $0.shouldCleanupLocalCopy(
                    defaultDeleteAfterArchive: settings.deleteAfterArchive
                )
            }) {
                var deletionFailures = 0
                for index in tasks.indices {
                    guard tasks[index].state == .completed,
                          !tasks[index].sourceDeleted,
                          tasks[index].shouldCleanupLocalCopy(
                              defaultDeleteAfterArchive: settings.deleteAfterArchive
                          ) else {
                        continue
                    }

                    do {
                        let sourceURL = try resolveBookmark(tasks[index].bookmark)
                        try service.deleteSourceFile(at: sourceURL)
                        tasks[index].sourceDeleted = true
                    } catch {
                        deletionFailures += 1
                        tasks[index].errorMessage = "NAS 整批校验已通过，但源文件删除失败：\(error.localizedDescription)"
                    }
                    persistTasks()
                }

                if deletionFailures == 0 {
                    statusMessage = "整批校验通过：\(verification.verifiedCount) 个 / \(ByteFormat.string(verification.verifiedBytes))。手机源文件已按设置删除。"
                } else {
                    statusMessage = "整批校验通过，但有 \(deletionFailures) 个手机源文件删除失败。"
                }
            } else {
                statusMessage = "整批校验通过：\(verification.verifiedCount) 个 / \(ByteFormat.string(verification.verifiedBytes))。手机源文件已保留。"
            }
        } catch is CancellationError {
            statusMessage = "已暂停"
        } catch {
            statusMessage = "SMB 处理失败：\(error.localizedDescription)"
        }
    }

    private func scanForDuplicates(using service: SMBArchiveService) async throws -> Bool {
        let knownTaskIDs = Set(duplicateCandidates.map(\.taskID))
        let candidates = tasks.filter {
            $0.state != .completed &&
            $0.state != .skipped &&
            !knownTaskIDs.contains($0.id)
        }

        guard !candidates.isEmpty else { return false }

        var found = false
        for (offset, task) in candidates.enumerated() {
            try Task.checkCancellation()
            statusMessage = "正在检查重复文件 \(offset + 1)/\(candidates.count)：\(task.displayName)"

            do {
                let sourceURL = try resolveBookmark(task.bookmark)
                if let remote = try await service.findExactDuplicate(task: task, sourceURL: sourceURL) {
                    duplicateCandidates.append(
                        DuplicateCandidate(
                            taskID: task.id,
                            remotePath: remote.path,
                            remoteName: remote.name,
                            fileSize: remote.size
                        )
                    )
                    found = true
                    persistDuplicates()
                }
            } catch ArchiveServiceError.sourceUnavailable {
                if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                    tasks[index].state = .missingSource
                    tasks[index].errorMessage = ArchiveServiceError.sourceUnavailable.localizedDescription
                }
            }
        }

        return found
    }

    private func applyResolvedDuplicates(using service: SMBArchiveService) async throws {
        for candidate in duplicateCandidates where candidate.decision != .unresolved {
            guard let index = tasks.firstIndex(where: { $0.id == candidate.taskID }),
                  tasks[index].state != .completed,
                  tasks[index].state != .skipped else {
                continue
            }

            switch candidate.decision {
            case .unresolved:
                break

            case .keepNAS:
                tasks[index].state = .completed
                tasks[index].transferredBytes = tasks[index].fileSize
                tasks[index].remoteVerifiedPath = candidate.remotePath
                tasks[index].shouldDeleteSource = true
                tasks[index].errorMessage = "重复文件：使用 NAS 已有副本，整批校验后删除手机副本"

            case .keepPhone:
                try await service.deleteRemoteFile(at: candidate.remotePath)
                tasks[index].state = .skipped
                tasks[index].transferredBytes = 0
                tasks[index].shouldDeleteSource = false
                tasks[index].errorMessage = "重复文件：已删除 NAS 副本，仅保留手机文件"

            case .keepBoth:
                tasks[index].state = .completed
                tasks[index].transferredBytes = tasks[index].fileSize
                tasks[index].remoteVerifiedPath = candidate.remotePath
                tasks[index].shouldDeleteSource = false
                tasks[index].errorMessage = "重复文件：两边都保留，不重复上传"
            }
            persistTasks()
        }
    }

    private func resolveBookmark(_ bookmark: Data) throws -> URL {
        var stale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )

        if stale {
            statusMessage = "部分文件/位置授权已过期，如访问失败请重新选择"
        }
        return url
    }

    private func updateProgress(id: UUID, bytes: Int64) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince(speedSampleDate)
        let displayedElapsed = now.timeIntervalSince(
            lastProgressUIUpdate[id] ?? .distantPast
        )
        // Coalesce bursts of URLSession progress callbacks; keep the final
        // 100% event and the per-second throughput sample visible.
        if bytes < tasks[index].fileSize &&
            displayedElapsed < 0.25 && elapsed < 1 {
            return
        }

        tasks[index].transferredBytes = min(bytes, tasks[index].fileSize)
        lastProgressUIUpdate[id] = now
        if elapsed >= 1 {
            let currentTotal = transferredBytes
            bytesPerSecond = max(
                0, Double(currentTotal - speedSampleBytes) / elapsed
            )
            speedSampleDate = now
            speedSampleBytes = currentTotal
        }
    }

    private func uniqueRemoteName(for original: String) -> String {
        let existing = Set(tasks.map { $0.remoteFileName.lowercased() })
        guard existing.contains(original.lowercased()) else { return original }
        var counter = 2
        while true {
            let candidate = FileMannShareFileNaming.addingDuplicateSuffix(
                to: original, number: counter
            )
            if !existing.contains(candidate.lowercased()) { return candidate }
            counter += 1
        }
    }

    private func makeReachableWebDAVService(
        forceRemote: Bool = false
    ) async throws -> WebDAVArchiveService {
        let resolved = try await WebDAVArchiveService.resolveBestBaseURL(
            settings: settings,
            password: webDAVPassword,
            forceRemote: forceRemote
        )

        let service = try WebDAVArchiveService(
            settings: settings,
            password: webDAVPassword,
            baseURLString: resolved
        )
        usesLocalLANTransfer = WebDAVUploadSchedulingPolicy.usesLocalLAN(
            endpoint: service.baseURLString, settings: settings
        )
        let endpoint = URL(string: service.baseURLString)
        let port = endpoint?.port.map { ":\($0)" } ?? ""
        activeWebDAVEndpoint =
            "\(service.endpointLabel) · \(endpoint?.host ?? "NAS")\(port)"
        return service
    }

    // Share-sheet staging is disposable, unlike the Photos original.
    // Clean it immediately after the NAS file is verified, even when a
    // different task in the batch later fails. Never delete arbitrary paths.
    private func discardTaskStaging(_ task: ArchiveTask) throws {
        guard task.isShareStaging == true, !task.sourceDeleted else { return }
        let inbox = try FileMannShareGroup.incomingDirectory(createIfMissing: false)
        let url: URL
        if let name = task.sourceRelativePath, !name.isEmpty, name != ".", name != "..",
           (name as NSString).lastPathComponent == name {
            url = inbox.appendingPathComponent(name)
        } else {
            url = try resolveBookmark(task.bookmark)
        }
        guard url.deletingLastPathComponent().standardizedFileURL == inbox.standardizedFileURL else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileMannShareFileNaming.discardStagedFile(url)
    }

    private func cleanupShareStaging(at index: Int) {
        guard tasks.indices.contains(index),
              tasks[index].isShareStaging == true,
              tasks[index].state == .completed,
              tasks[index].verifiedAt != nil,
              !tasks[index].sourceDeleted,
              queueStorageError == nil, persistTasks() else { return }
        do {
            try discardTaskStaging(tasks[index])
            tasks[index].sourceDeleted = true
            tasks[index].errorMessage = "已验证归档；分享暂存已清理，相册原件不受影响"
        } catch {
            tasks[index].errorMessage = "已验证归档；分享暂存清理失败：\(error.localizedDescription)"
        }
    }

    private func isSourceAccessError(_ error: Error) -> Bool {
        if let value = error as? ArchiveServiceError,
           case .sourceUnavailable = value {
            return true
        }
        if let value = error as? WebDAVArchiveError,
           case .sourceUnavailable = value {
            return true
        }
        return false
    }

    private func invalidateVerification() {
        lastVerification = nil
        TaskStore.saveVerification(nil)
    }

    @discardableResult
    private func persistTasks() -> Bool {
        guard queueStorageError == nil else { return false }
        do {
            try TaskStore.saveTasksChecked(tasks)
            return true
        } catch {
            queueStorageError = error.localizedDescription
            TaskStore.setShouldResumeArchive(false)
            isRunning = false
            statusMessage = "任务账本写入失败；已停止提交和清理，上传回执与原文件保留。"
            ArchiveBackgroundTaskScheduler.scheduleIfNeeded()
            return false
        }
    }

    private func persistLocations() {
        TaskStore.saveLocations(sourceLocations)
    }

    private func persistDuplicates() {
        TaskStore.saveDuplicates(duplicateCandidates)
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "FileMann archive") { [weak self] in
            Task { @MainActor in
                // Expiration is not a user Pause; keep durable resume intent.
                self?.webDAVSchedulingTask?.cancel()
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private nonisolated static func scanLocationFiles(_ location: SourceLocation) throws -> (tasks: [ArchiveTask], fileCount: Int, totalBytes: Int64) {
        var stale = false
        let folderURL = try URL(
            resolvingBookmarkData: location.bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )

        let didStart = folderURL.startAccessingSecurityScopedResource()
        defer {
            if didStart {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }

        guard didStart || FileManager.default.isReadableFile(atPath: folderURL.path) else {
            throw ArchiveServiceError.sourceUnavailable
        }

        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .nameKey
        ]

        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw ArchiveServiceError.sourceUnavailable
        }

        let basePath = folderURL.standardizedFileURL.path
        var result: [ArchiveTask] = []
        var totalBytes: Int64 = 0

        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { continue }

            let standardizedPath = fileURL.standardizedFileURL.path
            let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
            let relativePath: String
            if standardizedPath.hasPrefix(prefix) {
                relativePath = String(standardizedPath.dropFirst(prefix.count))
            } else {
                relativePath = fileURL.lastPathComponent
            }

            let bookmark = try fileURL.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let size = Int64(values.fileSize ?? 0)
            let name = values.name ?? fileURL.lastPathComponent

            result.append(
                ArchiveTask(
                    bookmark: bookmark,
                    displayName: name,
                    remoteFileName: name,
                    remoteRelativePath: relativePath,
                    sourceLocationID: location.id,
                    sourceRelativePath: relativePath,
                    fileSize: size,
                    sourceModifiedAt: values.contentModificationDate
                )
            )
            totalBytes += size
        }

        return (result, result.count, totalBytes)
    }
}
