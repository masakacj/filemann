import SwiftUI
import UIKit
import Photos

/// Persisted archive queue, independent from which media tab is open.
struct TransferQueueView: View {
    @EnvironmentObject private var model: ArchiveViewModel
    private enum ImportMode: String, Identifiable {
        case originals, live
        var id: String { rawValue }
    }
    @State private var importMode: ImportMode?
    @State private var showLiveRecovery = false
    @State private var showLiveLog = false
    @State private var requestingLiveAccess = false
    @State private var isShowingClearConfirmation = false
    @State private var isShowingRename = false
    @State private var renamingTask: ArchiveTask?
    @State private var filenameDraft = ""
    @State private var showOnlyUnnamed = false
    @State private var isShowingFilenameRecoveryPicker = false
    @State private var isRequestingPhotoNameAccess = false

    private func beginPhotoFilenameRecovery() {
        guard !isRequestingPhotoNameAccess else { return }
        isRequestingPhotoNameAccess = true
        Task { @MainActor in
            defer { isRequestingPhotoNameAccess = false }
            let permission = await PHPhotoLibrary.requestAuthorization(
                for: .readWrite
            )
            guard permission == .authorized || permission == .limited else {
                model.statusMessage =
                    "未授权读取相册原名。可到 iPhone 设置 → FileMann → 照片" +
                    "允许访问后再尝试；不会根据时间或照片序号猜名字。"
                return
            }
            isShowingFilenameRecoveryPicker = true
        }
    }

    private var outstandingCount: Int {
        model.tasks.filter { task in
            switch task.state {
            case .queued, .uploading, .paused, .failed, .missingSource:
                return true
            case .completed, .skipped:
                return false
            }
        }.count
    }

    var body: some View {
        NavigationStack {
            List {
                if !model.pendingLive.isEmpty {
                    Section {
                        Button { showLiveRecovery = true } label: {
                            Label("待补全实况（\(model.pendingLive.count)）", systemImage: "livephoto")
                        }
                        .disabled(model.isRunning)
                        Text(model.isRunning ? "请先暂停传输再补全。" : "从相册读取原图与配对视频，验证后再加入队列。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("传输进度").font(.headline)
                            Spacer()
                            Text("\(model.completedCount) / \(model.tasks.count)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: model.overallProgress)
                        if TaskStore.shouldResumeArchive() || model.isRunning {
                            let submitted = model.tasks.filter {
                                $0.state == .uploading
                            }.count
                            let waiting = model.tasks.filter {
                                $0.state == .queued || $0.state == .paused
                            }.count
                            Label(
                                "已交系统后台 \(submitted) 项 · 待调度 \(waiting) 项；" +
                                "iOS 可以在锁屏后继续已提交的文件，剩余文件由后台任务补队列",
                                systemImage: "iphone.gen3.radiowaves.left.and.right"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        HStack {
                            Label(
                                "\(outstandingCount) 项待处理",
                                systemImage: "tray.full"
                            )
                            Spacer()
                            Text(model.activeWebDAVEndpoint ?? "NAS")
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if model.isRunning && model.bytesPerSecond > 0 {
                            Label(
                                "当前总上传速度：\(ByteFormat.string(Int64(model.bytesPerSecond)))/s",
                                systemImage: "speedometer"
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }

                        Label(
                            ArchiveBackgroundTaskScheduler.backgroundRefreshExplanation,
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        Label(
                            ArchiveBackgroundTaskScheduler.lastSystemWakeDescription,
                            systemImage: "clock.arrow.circlepath"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        Text(
                            "没有“永久后台运行”权限开关。" +
                            "可在 iPhone 设置 → 通用 → 后台 App 刷新中检查是否允许 FileMann；" +
                            "强制上划关闭应用后，系统不会保证继续上传。"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        Button {
                            guard let url = URL(
                                string: UIApplication.openSettingsURLString
                            ) else { return }
                            UIApplication.shared.open(url)
                        } label: {
                            Label(
                                "打开 FileMann 系统设置",
                                systemImage: "gearshape"
                            )
                        }
                        .font(.caption)

                        if model.usesLocalLANTransfer {
                            Label(
                                "局域网自动并发：最多 4 路小文件传输；" +
                                "中等文件最多 2 路，大于 64 MiB 的视频仍单独上传。",
                                systemImage: "wifi"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        } else if model.activeWebDAVEndpoint != nil {
                            Label(
                                "正在使用远程 WebDAV（最多 2 路）；若 iPhone 与 NAS 在同一 Wi-Fi，" +
                                "配置可达的本地 WebDAV 地址通常能减少公网绕行。",
                                systemImage: "wifi.exclamationmark"
                            )
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 5)
                }

                Section {
                    Button {
                        importMode = .originals
                    } label: {
                        Label(
                            "从相册导入原格式（优先 HEIC）",
                            systemImage: "photo.on.rectangle.angled"
                        )
                    }
                    Button {
                        requestingLiveAccess = true
                        Task { @MainActor in
                            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                            }
                            requestingLiveAccess = false
                            importMode = .live
                        }
                    } label: {
                        Label("从相册导入实况原件", systemImage: "livephoto")
                    }
                    .disabled(requestingLiveAccess)
                    Text("实况导入会显示全部照片，便于选择下载的实况。仅收取可验证的原图与 MOV，可能从 iCloud 下载。两项均归档后，在 NAS 打开原图即可恢复。")
                        .font(.caption).foregroundStyle(.secondary)

                    HStack {
                        Button {
                            model.start()
                        } label: {
                            Label(
                                model.isRunning ? "传输中" : "开始 / 继续",
                                systemImage: "play.fill"
                            )
                        }
                        .disabled(model.isRunning || outstandingCount == 0)
                        Spacer()
                        Button {
                            model.pause()
                        } label: {
                            Label("暂停", systemImage: "pause.fill")
                        }
                        .disabled(!model.isRunning)
                    }
                    if let message = model.statusMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let summary = model.shareInboxSummary {
                    Section("系统分享") {
                        Text(summary).font(.callout)
                        Button("重新检查分享暂存区") { model.importShareInbox() }
                    }
                }

                Section("任务列表（\(model.tasks.count)）") {
                    if model.unresolvedShareNamesCount > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                beginPhotoFilenameRecovery()
                            } label: {
                                Label(
                                    model.isRecoveringShareFilenames
                                        ? "正在匹配相册原名…"
                                        : "从相册匹配待命名文件的原名",
                                    systemImage: "photo.badge.checkmark"
                                )
                            }
                            .disabled(
                                model.isRecoveringShareFilenames ||
                                isRequestingPhotoNameAccess
                            )
                            .accessibilityIdentifier(
                                "recover-pending-photos-filenames"
                            )
                            Text(
                                "重新选中相册里的相同照片；仅当文件字节完全一致时，" +
                                "恢复照片的原始文件名，不再重复创建上传任务。" +
                                "需要允许读取所选相册原件。"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }

                        HStack {
                            Label(
                                "\(model.unresolvedShareNamesCount) 项待确认文件名",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .foregroundStyle(.orange)
                            Spacer()
                            Button(
                                showOnlyUnnamed ? "显示全部" : "只看待命名"
                            ) {
                                showOnlyUnnamed.toggle()
                            }
                            .buttonStyle(.bordered)
                        }
                        .font(.caption)
                    }
                    if model.tasks.isEmpty {
                        ContentUnavailableView(
                            "暂无归档任务",
                            systemImage: "arrow.up.doc",
                            description: Text(
                                "从本地媒体页面添加任务后，会在这里持久保存"
                            )
                        )
                    }
                    ForEach(
                        showOnlyUnnamed && model.unresolvedShareNamesCount > 0
                            ? model.tasks.filter {
                                $0.needsShareFilenameDecision
                            }
                            : model.tasks
                    ) { task in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text(task.displayName)
                                    .lineLimit(1)
                                Spacer()
                                Text(task.completionDescription)
                                    .font(.caption)
                                    .foregroundStyle(
                                        task.state == .failed
                                            ? .red : .secondary
                                    )
                            }
                            if let part = task.livePart {
                                Label(part.label, systemImage: "livephoto")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if task.isCompatibilityJPEG == true || task.isLiveStillOnly == true {
                                let format = task.isCompatibilityJPEG == true ? "JPEG 兼容副本" : "HEIC"
                                let suffix = task.isLiveStillOnly == true ? " · 仅静态图，无配对 MOV" : ""
                                Label(format + suffix + (task.shareSelectionIndex.map {
                                    " · 分享第 \($0) 项"
                                } ?? ""), systemImage: "photo.on.rectangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            }
                            if task.needsShareFilenameDecision {
                                HStack(alignment: .top, spacing: 10) {
                                    FileThumbnailView(bookmark: task.bookmark)
                                        .frame(width: 64, height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(task.shareSelectionIndex.map {
                                            "相册第 \($0) 项，原文件名不可确定"
                                        } ?? "原文件名不可确定")
                                            .font(.caption.bold())
                                            .foregroundStyle(.orange)
                                        HStack {
                                            Button("自定义文件名") {
                                                renamingTask = task
                                                filenameDraft = ""
                                                isShowingRename = true
                                            }
                                            .buttonStyle(.bordered)
                                            Button("使用占位名") {
                                                model.approvePlaceholderName(for: task)
                                            }
                                            .buttonStyle(.bordered)
                                        }
                                        .font(.caption2)
                                    }
                                }
                            }
                            ProgressView(value: task.progress)
                            HStack {
                                Text(
                                    ByteCountFormatter.string(
                                        fromByteCount:
                                            task.transferredBytes,
                                        countStyle: .file
                                    )
                                )
                                Spacer()
                                if [.failed, .paused, .missingSource]
                                    .contains(task.state) {
                                    Button("重试") {
                                        model.retry(task)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            if let message = task.errorMessage {
                                Text(message)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        .padding(.vertical, 4)
                        .swipeActions {
                            Button("移除", role: .destructive) {
                                model.removeTask(task)
                            }
                        }
                    }
                }
            }
            .navigationTitle("传输队列")
            .onAppear { model.importShareInbox() }
            .refreshable { model.importShareInbox() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("实况日志") { showLiveLog = true }
                        .accessibilityIdentifier("open-live-log")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("清理已完成任务") {
                            model.clearCompleted()
                        }
                        if !model.tasks.isEmpty || !model.pendingLive.isEmpty {
                            Button("清空全部任务", role: .destructive) {
                                isShowingClearConfirmation = true
                            }
                        }
                        Button("NAS / 配置中心设置") {
                            model.isShowingSettings = true
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showLiveLog) { LivePhotoLogView() }
        .sheet(isPresented: $showLiveRecovery) {
            LiveRecoveryView().environmentObject(model)
        }
        .sheet(isPresented: $isShowingFilenameRecoveryPicker) {
            PhotoFilenameRecoveryPicker(
                onProgress: { current, total in
                    model.statusMessage =
                        "正在读取系统相册原件 \(current)/\(total)…"
                },
                onFinish: { candidates, unavailable in
                    isShowingFilenameRecoveryPicker = false
                    guard !candidates.isEmpty || unavailable > 0 else {
                        return
                    }
                    model.recoverPendingSharedFilenames(
                        from: candidates, unavailable: unavailable
                    )
                }
            )
        }
        .sheet(item: $importMode) { mode in
            OriginalPhotosPicker(
                liveOnly: mode == .live,
                onProgress: { processed, total in
                    model.statusMessage =
                        "正在从相册导入原格式 \(processed)/\(total)…"
                },
                onBatchStaged: {
                    model.importShareInbox()
                },
                onFinish: { imported, failed, errors in
                    model.importShareInbox()
                    let detail = errors.prefix(2).joined(separator: "\n")
                    model.statusMessage =
                        "原格式相册导入：已暂存 \(imported) 项，" +
                        "失败 \(failed) 项。" +
                        (detail.isEmpty ? "" : "\n" + detail)
                    importMode = nil
                }
            )
        }
        .alert("自定义原文件名", isPresented: $isShowingRename) {
            TextField("完整文件名（含扩展名）", text: $filenameDraft)
            Button("保存") {
                if let task = renamingTask {
                    model.renameQueuedSharedMedia(task, to: filenameDraft)
                }
                renamingTask = nil
            }
            Button("取消", role: .cancel) {
                renamingTask = nil
            }
        } message: {
            Text("只有你确认后才会用此名称传输；原件不会被重命名")
        }
        .confirmationDialog(
            "确定清空全部传输任务？",
            isPresented: $isShowingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清空全部任务", role: .destructive) {
                model.clearAllTasks()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会取消当前上传并删除 FileMann 暂存任务及待补全记录。相册原件和 NAS 已有文件会保留。")
        }
    }
}
