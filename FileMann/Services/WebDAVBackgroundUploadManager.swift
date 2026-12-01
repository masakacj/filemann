import Foundation

extension Notification.Name {
    static let fileMannWebDAVProgress = Notification.Name("filemann.webdav.progress")
    static let fileMannWebDAVCompleted = Notification.Name("filemann.webdav.completed")
    static let fileMannWebDAVFailed = Notification.Name("filemann.webdav.failed")
}

private struct BackgroundUploadDescriptor: Codable {
    let taskID: UUID
    let partialPath: String
    let finalPath: String
    let expectedBytes: Int64
    let baseURLString: String
    // Optional for decoding tasks scheduled by previous releases.
    let uploadMode: WebDAVUploadMode?
    var attemptID: UUID? = nil
    var lane: TransferUploadLane? = nil
}

final class WebDAVBackgroundUploadManager: NSObject {
    static let shared = WebDAVBackgroundUploadManager()
    // Retain the original identifier so tasks submitted by older versions
    // are still reattached and finished after an in-place upgrade.
    static let sessionIdentifier = "com.masakacj.filemann.webdav.background"
    static let localSessionIdentifier =
        "com.masakacj.filemann.webdav.background.local"
    static let remoteSessionIdentifier =
        "com.masakacj.filemann.webdav.background.remote"
    private static let supportedSessionIdentifiers: Set<String> = [
        sessionIdentifier, localSessionIdentifier, remoteSessionIdentifier
    ]

    private var backgroundCompletionHandlers: [String: () -> Void] = [:]
    // Do not tell UIKit that all background callbacks have been processed
    // while an asynchronous NAS MOVE + parent PROPFIND is still running.
    private let pendingFinalizations = DispatchGroup()
    private let finalizingLock = NSLock()
    private var finalizingTaskIDs = Set<UUID>()
    // Register before resume(), and retain through receipt persistence.
    // Prevents a short getAllTasks/delegate race from re-submitting a PUT.
    private var submittedAttempts: [UUID: UUID] = [:]
    private var foregroundScopes: [UUID: URL] = [:]
    private var foregroundAttempts = Set<UUID>()
    private var handoffAttempts = Set<UUID>()

    private lazy var legacySession: URLSession = makeSession(
        identifier: Self.sessionIdentifier,
        maximumConnections: WebDAVUploadSchedulingPolicy.maximumWANHTTPConnections
    )
    private lazy var localSession: URLSession = makeSession(
        identifier: Self.localSessionIdentifier,
        maximumConnections: WebDAVUploadSchedulingPolicy.maximumLANHTTPConnections
    )
    private lazy var remoteSession: URLSession = makeSession(
        identifier: Self.remoteSessionIdentifier,
        maximumConnections: WebDAVUploadSchedulingPolicy.maximumWANHTTPConnections
    )
    private lazy var foregroundSession = makeForegroundSession()
    private var allSessions: [URLSession] {
        [legacySession, localSession, remoteSession, foregroundSession]
    }

    private override init() {
        super.init()
        // Instantiate once before publication of the singleton. Session
        // lookup is subsequently read-only across UI/cleanup actors.
        _ = allSessions
    }

    func schedule(
        taskID: UUID,
        sourceURL: URL,
        request: URLRequest,
        partialPath: String,
        finalPath: String,
        expectedBytes: Int64,
        baseURLString: String,
        uploadMode: WebDAVUploadMode,
        usesLocalLAN: Bool,
        attemptID: UUID,
        lane: TransferUploadLane
    ) throws {
        let descriptor = BackgroundUploadDescriptor(
            taskID: taskID,
            partialPath: partialPath,
            finalPath: finalPath,
            expectedBytes: expectedBytes,
            baseURLString: baseURLString,
            uploadMode: uploadMode,
            attemptID: attemptID,
            lane: lane
        )
        let data = try JSONEncoder().encode(descriptor)

        guard let description = String(data: data, encoding: .utf8) else {
            throw WebDAVArchiveError.invalidResponse
        }

        let didStart = sourceURL.startAccessingSecurityScopedResource()
        var retainedScope = false
        defer {
            if didStart && !retainedScope {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard didStart || FileManager.default.isReadableFile(atPath: sourceURL.path) else {
            throw WebDAVArchiveError.sourceUnavailable
        }

        finalizingLock.lock()
        guard submittedAttempts[taskID] == nil,
              !finalizingTaskIDs.contains(taskID) else {
            finalizingLock.unlock()
            throw WebDAVArchiveError.invalidResponse
        }
        submittedAttempts[taskID] = attemptID
        // A foreground upload can continue reading the security-scoped
        // source, without a permanent duplicate in the app's tmp.
        if lane == .foreground {
            foregroundAttempts.insert(attemptID)
            if didStart {
                foregroundScopes[attemptID] = sourceURL
                retainedScope = true
            }
        }
        finalizingLock.unlock()

        let uploadSession = lane == .foreground
            ? foregroundSession : (usesLocalLAN ? localSession : remoteSession)
        let upload = uploadSession.uploadTask(with: request, fromFile: sourceURL)
        upload.taskDescription = description
        upload.resume()
    }

    private func forEachSubmittedTask(
        _ action: @escaping (URLSessionTask) -> Void
    ) {
        for session in allSessions {
            session.getAllTasks { tasks in
                tasks.forEach(action)
            }
        }
    }

    func suspendAll() {
        forEachSubmittedTask {
            if !TaskStore.shouldResumeArchive() && $0.state == .running {
                $0.suspend()
            }
        }
    }

    func resumeAll() {
        forEachSubmittedTask {
            if TaskStore.shouldResumeArchive() && $0.state == .suspended {
                $0.resume()
            }
        }
    }

    /// A normal foreground URLSession cannot be converted in-place to a
    /// background task. Cancel only those foreground PUTs and retry them
    /// under a new durable attempt after their callbacks have settled.
    /// Large videos already use the system session and are not cancelled.
    func handoffForegroundTransfers() async {
        let _: Void = await withCheckedContinuation { continuation in
            foregroundSession.getAllTasks { tasks in
                defer { continuation.resume() }
                guard TaskStore.shouldResumeArchive() else { return }
                for task in tasks {
                    guard let descriptor = self.descriptor(for: task),
                          let attempt = descriptor.attemptID,
                          task.state == .running || task.state == .suspended else { continue }
                    self.finalizingLock.lock()
                    self.handoffAttempts.insert(attempt)
                    self.finalizingLock.unlock()
                    task.cancel()
                }
            }
        }
        for _ in 0..<20 {
            if !hasForegroundAttempts() || !TaskStore.shouldResumeArchive() || Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private func hasForegroundAttempts() -> Bool {
        finalizingLock.lock()
        defer { finalizingLock.unlock() }
        return !foregroundAttempts.isEmpty
    }

    /// Cancels all current and legacy FileMann URLSession uploads only.
    /// This never deletes NAS or Photos originals.
    func cancelAll() {
        forEachSubmittedTask { $0.cancel() }
    }

    func cancel(taskID: UUID) {
        forEachSubmittedTask { task in
            guard self.descriptor(for: task)?.taskID == taskID else {
                return
            }
            task.cancel()
        }
    }

    func activeTaskIDs() async -> Set<UUID> {
        var active = pendingFinalizingIDs()
        for session in allSessions {
            let ids: Set<UUID> = await withCheckedContinuation {
                continuation in
                session.getAllTasks { tasks in
                    let ids = Set(tasks.compactMap {
                        self.descriptor(for: $0)?.taskID
                    })
                    continuation.resume(returning: ids)
                }
            }
            active.formUnion(ids)
        }
        // The system can remove a PUT task before its MOVE/PROPFIND
        // finishes. Keep it in-flight until a verified receipt exists.
        active.formUnion(pendingFinalizingIDs())
        return active
    }

    /// Include unknown/legacy URLSession tasks too, not just those with a
    /// decodable taskDescription. Storage cleanup must fail closed if iOS
    /// still owns any background upload, even after the UI queue is empty.
    func hasAnySubmittedTasks() async -> Bool {
        if !pendingFinalizingIDs().isEmpty { return true }
        for session in allSessions {
            let count: Int = await withCheckedContinuation { continuation in
                session.getAllTasks { tasks in
                    continuation.resume(returning: tasks.count)
                }
            }
            if count > 0 { return true }
        }
        return !pendingFinalizingIDs().isEmpty
    }

    private func pendingFinalizingIDs() -> Set<UUID> {
        finalizingLock.lock()
        defer { finalizingLock.unlock() }
        return finalizingTaskIDs.union(submittedAttempts.keys)
    }

    private func finishSubmission(_ descriptor: BackgroundUploadDescriptor) {
        finalizingLock.lock()
        var source: URL?
        if let attempt = descriptor.attemptID {
            if submittedAttempts[descriptor.taskID] == attempt {
                submittedAttempts.removeValue(forKey: descriptor.taskID)
            }
            source = foregroundScopes.removeValue(forKey: attempt)
            handoffAttempts.remove(attempt)
            foregroundAttempts.remove(attempt)
        }
        finalizingTaskIDs.remove(descriptor.taskID)
        finalizingLock.unlock()
        source?.stopAccessingSecurityScopedResource()
        pendingFinalizations.leave()
    }

    private func wasHandoff(_ descriptor: BackgroundUploadDescriptor) -> Bool {
        finalizingLock.lock()
        defer { finalizingLock.unlock() }
        return descriptor.attemptID.map { handoffAttempts.contains($0) } ?? false
    }

    private func markFinalizing(_ id: UUID, active: Bool) {
        finalizingLock.lock()
        defer { finalizingLock.unlock() }
        if active {
            finalizingTaskIDs.insert(id)
        } else {
            finalizingTaskIDs.remove(id)
        }
    }

    /// Re-attach to tasks held by iOS's background transfer daemon.
    /// Lazy session construction alone is insufficient on a background
    /// relaunch because the UI might never be presented.
    func reconnectBackgroundSession() {
        // Re-create all identifiers: the system may wake either new session,
        // or the original pre-upgrade session, without displaying SwiftUI.
        _ = allSessions
    }

    func setBackgroundCompletionHandler(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard Self.supportedSessionIdentifiers.contains(identifier) else {
            completionHandler()
            return
        }
        backgroundCompletionHandlers[identifier] = completionHandler
        reconnectBackgroundSession()
    }

    private func makeSession(
        identifier: String,
        maximumConnections: Int
    ) -> URLSession {
        let settings = TaskStore.loadSettings()
        let configuration = URLSessionConfiguration.background(
            withIdentifier: identifier
        )
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true
        configuration.allowsCellularAccess = !settings.webDAVWiFiOnly
        configuration.httpMaximumConnectionsPerHost = maximumConnections
        configuration.timeoutIntervalForResource = 60 * 60 * 24 * 7

        let queue = OperationQueue()
        queue.name = "FileMann.WebDAV.Background"
        queue.maxConcurrentOperationCount = 1

        return URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: queue
        )
    }

    private func makeForegroundSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost =
            WebDAVUploadSchedulingPolicy.maximumLANHTTPConnections
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 60 * 60 * 24
        let queue = OperationQueue()
        queue.name = "FileMann.WebDAV.Foreground"
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    private func descriptor(for task: URLSessionTask) -> BackgroundUploadDescriptor? {
        guard let value = task.taskDescription,
              let data = value.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(BackgroundUploadDescriptor.self, from: data)
    }

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        baseURLString: String?,
        completionHandler: @escaping (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        let settings = TaskStore.loadSettings()
        let password = KeychainStore.loadWebDAVPassword()

        let candidate: String? = {
            if let baseURLString {
                return baseURLString
            }

            return settings.webDAVCandidateBaseURLs
                .first { value in
                    let endpoint =
                        WebDAVChallengeHandler.endpoint(
                            from: value
                        )

                    return endpoint.host?
                        .caseInsensitiveCompare(
                            challenge.protectionSpace.host
                        ) == .orderedSame &&
                        endpoint.port ==
                            challenge.protectionSpace.port
                }
        }()

        guard let candidate else {
            completionHandler(
                .performDefaultHandling,
                nil
            )
            return
        }

        let endpoint =
            WebDAVChallengeHandler.endpoint(
                from: candidate
            )

        WebDAVChallengeHandler.handle(
            challenge: challenge,
            username: settings.webDAVUsername,
            password: password,
            allowInvalidCertificate:
                settings.webDAVAllowsInvalidCertificate(
                    for: candidate
                ),
            trustedHost: endpoint.host,
            trustedPort: endpoint.port,
            completionHandler: completionHandler
        )
    }
}

extension WebDAVBackgroundUploadManager: URLSessionTaskDelegate, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Do not silently upload media to a reverse proxy login page,
        // another share, or a different host.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        handleChallenge(
            challenge,
            baseURLString: nil,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        handleChallenge(
            challenge,
            baseURLString:
                descriptor(for: task)?.baseURLString,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard let descriptor = descriptor(for: task) else { return }

        NotificationCenter.default.post(
            name: .fileMannWebDAVProgress,
            object: nil,
            userInfo: [
                "taskID": descriptor.taskID,
                "sent": totalBytesSent,
                "expected": max(totalBytesExpectedToSend, descriptor.expectedBytes),
                "attemptID": descriptor.attemptID as Any
            ]
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let descriptor = descriptor(for: task) else { return }
        pendingFinalizations.enter()
        markFinalizing(descriptor.taskID, active: true)
        let handoff = wasHandoff(descriptor)
        let status = (task.response as? HTTPURLResponse)?.statusCode

        Task {
            let receipt: WebDAVBackgroundReceipt
            if let error {
                receipt = .failed(
                    taskID: descriptor.taskID,
                    message: handoff ? "前台传输切换为系统后台" : error.localizedDescription,
                    attemptID: descriptor.attemptID,
                    retryable: handoff || TransferExecutionPolicy.isRetryableNetwork(error),
                    handoff: handoff
                )
            } else if let status, (200...299).contains(status) {
                do {
                    let service = try WebDAVArchiveService(
                        settings: TaskStore.loadSettings(),
                        password: KeychainStore.loadWebDAVPassword(),
                        baseURLString: descriptor.baseURLString
                    )
                    let result = try await service.finalizeBackgroundUpload(
                        partialPath: descriptor.partialPath,
                        finalPath: descriptor.finalPath,
                        expectedBytes: descriptor.expectedBytes,
                        uploadMode: descriptor.uploadMode ?? .atomicMove
                    )
                    receipt = .verified(
                        taskID: descriptor.taskID,
                        endpoint: descriptor.baseURLString,
                        path: result.remotePath,
                        size: result.remoteSize,
                        attemptID: descriptor.attemptID
                    )
                } catch {
                    let retryable: Bool
                    if let dav = error as? WebDAVArchiveError {
                        switch dav {
                        case .unexpectedStatus(let code):
                            retryable = TransferExecutionPolicy.isRetryableHTTP(code)
                        case .remoteFileNotListed, .remoteFileSizeMismatch,
                             .remoteVerificationFailed:
                            retryable = true
                        default: retryable = false
                        }
                    } else {
                        retryable = TransferExecutionPolicy.isRetryableNetwork(error)
                    }
                    receipt = .failed(
                        taskID: descriptor.taskID,
                        message: "目标文件尚未确认：" + error.localizedDescription,
                        attemptID: descriptor.attemptID, retryable: retryable
                    )
                }
            } else {
                let code = status ?? -1
                receipt = .failed(
                    taskID: descriptor.taskID,
                    message: [409, 412].contains(code)
                        ? "NAS 已有同名文件，已阻止覆盖"
                        : "WebDAV PUT 失败：HTTP \(code)",
                    attemptID: descriptor.attemptID,
                    retryable: TransferExecutionPolicy.isRetryableHTTP(code)
                )
            }

            // Never treat the delegate's HTTP result as durable success
            // until its exact-attempt receipt is atomically committed.
            do {
                try WebDAVBackgroundReceiptStore.save(receipt)
            } catch {
                NSLog("FileMann receipt write failed: %@", error.localizedDescription)
            }
            // Remove ownership before requesting another scheduling pass.
            self.finishSubmission(descriptor)
            NotificationCenter.default.post(
                name: receipt.outcome == .verified
                    ? .fileMannWebDAVCompleted : .fileMannWebDAVFailed,
                object: nil, userInfo: ["taskID": descriptor.taskID]
            )
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else {
            return
        }
        pendingFinalizations.notify(queue: .main) {
            let handler = self.backgroundCompletionHandlers.removeValue(
                forKey: identifier
            )
            handler?()
        }
    }
}
