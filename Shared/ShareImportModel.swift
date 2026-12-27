import Foundation
import Combine

struct ShareIssue: Identifiable {
    let id: Int
    let provider: NSItemProvider
    let name: String?
    var reason: String
    var jpeg: ShareJPEGReview?
}

@MainActor
final class ShareImportModel: ObservableObject {
    enum Phase { case ready, reading, review, saving, closed }

    private struct Incoming {
        let provider: NSItemProvider
        let hint: String?
        var name: String? { hint ?? provider.suggestedName }
    }

    private let providers: [Incoming]
    private let finish: (Bool) -> Void
    private let inboxDirectory: () throws -> URL
    private(set) var work: Task<Void, Never>?
    private var batch: ShareBatch?
    @Published private(set) var phase = Phase.ready
    @Published private(set) var issues: [ShareIssue] = []
    @Published private(set) var staged = 0
    @Published private(set) var liveCount = 0
    @Published private(set) var unnamed = 0
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""

    var received: Int { providers.count }
    var pendingJPEGs: Int { issues.filter { $0.jpeg != nil }.count }

    init(
        items: [NSExtensionItem],
        inboxDirectory: @escaping () throws -> URL = { try FileMannShareGroup.incomingDirectory() },
        finish: @escaping (Bool) -> Void
    ) {
        self.inboxDirectory = inboxDirectory
        providers = items.flatMap { item -> [Incoming] in
            let attachments = item.attachments ?? []
            let hint = attachments.count == 1
                ? FileMannShareFileNaming.filenameHintFromShareTitle(item.attributedTitle?.string)
                : nil
            return attachments.map { Incoming(provider: $0, hint: hint) }
        }
        self.finish = finish
    }

    func close() {
        guard phase != .closed else { return }
        phase = .closed
        work?.cancel()
        issues.forEach { $0.jpeg?.discard() }
        issues.removeAll()
        finish(staged > 0)
    }

    func start() {
        guard phase == .ready, received > 0 else { return }
        phase = .reading
        work = Task {
            defer { work = nil }
            do {
                let inbox = try inboxDirectory()
                let receipt = try ShareBatch.begin(received: received, in: inbox)
                batch = receipt
                for (offset, item) in providers.enumerated() {
                    try Task.checkCancellation()
                    let index = offset + 1
                    message = "正在读取第 \(index) 项，共 \(received) 项"
                    let provider = item.provider
                    if LivePhotoArchive.isLive(provider) {
                        do {
                            let file = try await LivePhotoArchive.stage(
                                provider: provider, index: index, batchID: receipt.id, inbox: inbox
                            )
                            try Task.checkCancellation()
                            record(file)
                            liveCount += 1
                        } catch {
                            try Task.checkCancellation()
                            issues.append(ShareIssue(
                                id: index, provider: provider, name: item.name,
                                reason: "实况未成对暂存。\(error.localizedDescription)"
                            ))
                        }
                    } else if FileMannMediaRepresentation.preferredTypeIdentifier(
                        from: provider.registeredTypeIdentifiers
                    ) == nil {
                        issues.append(ShareIssue(id: index, provider: provider, name: item.name,
                                                 reason: "没有可用的图片或视频格式"))
                    } else {
                        do {
                            let outcome = try await ShareJPEGReview.receive(
                                provider, index: index, batchID: receipt.id,
                                inbox: inbox, filenameHint: item.hint
                            )
                            try Task.checkCancellation()
                            switch outcome {
                            case .original(let url): record(url)
                            case .needsApproval(let jpeg):
                                issues.append(ShareIssue(
                                    id: index, provider: provider, name: item.name ?? jpeg.name?.value,
                                    reason: "未取得 HEIC 原件，可保留 JPEG 副本", jpeg: jpeg
                                ))
                            }
                        } catch {
                            try Task.checkCancellation()
                            issues.append(ShareIssue(id: index, provider: provider, name: item.name,
                                                     reason: error.localizedDescription))
                        }
                    }
                    progress = Double(index) / Double(received)
                }
                if issues.isEmpty { close() } else { phase = .review }
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
                phase = .ready
            }
        }
    }

    private func record(_ file: URL) {
        staged += 1
        if FileMannShareFileNaming.readMetadata(for: file)?.needsFilenameDecision == true {
            unnamed += 1
        }
    }

    // After a partial save, only failed candidates remain eligible for retry.
    func approveJPEGs() {
        guard phase == .review, let batch, pendingJPEGs > 0 else { return }
        let pending = issues.compactMap(\.jpeg)
        phase = .saving
        progress = 0
        work = Task {
            defer { work = nil }
            for (offset, candidate) in pending.enumerated() {
                guard !Task.isCancelled, candidate.batchID == batch.id else { return }
                message = "正在保留 JPEG 副本 \(offset + 1)/\(pending.count)"
                do {
                    let url = try await candidate.approve(in: inboxDirectory())
                    guard !Task.isCancelled else { return }
                    record(url)
                    issues.removeAll { $0.id == candidate.selectionIndex }
                } catch {
                    guard !Task.isCancelled else { return }
                    if let i = issues.firstIndex(where: { $0.id == candidate.selectionIndex }) {
                        issues[i].reason = "暂存失败，可重试。\(error.localizedDescription)"
                    }
                }
                progress = Double(offset + 1) / Double(pending.count)
            }
            if issues.isEmpty { close() } else { phase = .review }
        }
    }
}
