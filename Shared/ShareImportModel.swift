import Foundation
import Combine
import UIKit
import ImageIO
import Photos
import UniformTypeIdentifiers

struct ShareIssue: Identifiable {
    let id: Int
    let provider: NSItemProvider
    let name: String?
    var reason: String
    var still: ShareStillReview?
    var isLive = false
    var assetID: String?
    var candidates: [PHAsset] = []

    func request(batch: UUID, preview: Data? = nil, created: Date = Date()) -> LiveRecoveryRequest {
        LiveRecoveryRequest(batchID: batch, index: id, assetID: assetID, name: name,
                            details: still?.details, preview: preview, created: created,
                            capturedAt: still?.capturedAt, pairingID: still?.pairingID)
    }

    func reference(batch: UUID, created: Date = Date()) async -> LiveRecoveryRequest {
        let image = await preview(maxPixels: 200)
        var thumb = image?.jpegData(compressionQuality: 0.72)
        if (thumb?.count ?? 0) > 60_000 {
            let smaller = image?.preparingThumbnail(of: CGSize(width: 128, height: 128))
            thumb = smaller?.jpegData(compressionQuality: 0.65)
        }
        return request(batch: batch, preview: (thumb?.count ?? 0) <= 60_000 ? thumb : nil, created: created)
    }

    /// Sender previews are only for visual matching and display.
    func preview(maxPixels: Int) async -> UIImage? {
        if let url = still?.file,
           let image = ShareStillReview.preview(at: url, maxPixels: maxPixels) {
            return UIImage(cgImage: image)
        }
        let size = CGSize(width: CGFloat(maxPixels), height: CGFloat(maxPixels))
        return await withCheckedContinuation { continuation in
            provider.loadPreviewImage(options: [
                NSItemProviderPreferredImageSizeKey: NSValue(cgSize: size)
            ]) { value, _ in
                let result: UIImage?
                if let image = value as? UIImage {
                    result = image.preparingThumbnail(of: size) ?? image
                } else if let data = value as? Data,
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let cg = ShareStillReview.thumbnail(source, maxPixels: maxPixels) {
                    result = UIImage(cgImage: cg)
                } else if let url = value as? URL, url.isFileURL,
                          let cg = try? FileMannMediaRepresentation.coordinatedRead(at: url, {
                              ShareStillReview.preview(at: $0, maxPixels: maxPixels)
                          }) {
                    result = UIImage(cgImage: cg)
                } else {
                    result = nil
                }
                continuation.resume(returning: result)
            }
        }
    }
}

@MainActor
final class ShareImportModel: ObservableObject {
    enum Phase { case ready, reading, matching, recovering, review, saving, closed }

    private struct Incoming {
        let provider: NSItemProvider
        let hint: String?
        var name: String? { hint ?? provider.suggestedName }
    }

    private let providers: [Incoming]
    private let finish: (Bool) -> Void
    private let inboxDirectory: () throws -> URL
    private(set) var work: Task<Void, Never>?
    private var includeHidden = false
    private var batch: ShareBatch?
    @Published private(set) var phase = Phase.ready
    @Published private(set) var issues: [ShareIssue] = []
    @Published private(set) var staged = 0
    @Published private(set) var liveCount = 0
    @Published private(set) var deferredCount = 0
    @Published private(set) var unnamed = 0
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""

    var received: Int { providers.count }
    var pendingStills: Int { issues.filter { $0.still != nil }.count }
    var pendingJPEGs: Int { issues.filter { $0.still?.signature == .jpeg }.count }
    var hasLiveIssues: Bool { issues.contains(where: { $0.isLive }) }
    var liveIssueCount: Int { issues.filter(\.isLive).count }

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
        LivePhotoLog(batch?.id).note("分享结束", ["收到": received, "暂存": staged, "完整实况": liveCount,
                                               "转交": deferredCount, "未处理": issues.count])
        phase = .closed
        work?.cancel()
        issues.forEach { $0.still?.discard() }
        issues.removeAll()
        finish(staged > 0 || deferredCount > 0)
    }

    func start(recoverHiddenLivePhotos: Bool = false) {
        guard phase == .ready, received > 0 else { return }
        includeHidden = recoverHiddenLivePhotos
        phase = .reading
        work = Task {
            defer { work = nil }
            do {
                let inbox = try inboxDirectory()
                let receipt = try ShareBatch.begin(received: received, in: inbox)
                batch = receipt
                LivePhotoLog(receipt.id).note("系统分享开始", ["收到": received])
                for (offset, item) in providers.enumerated() {
                    try Task.checkCancellation()
                    let index = offset + 1
                    message = "正在读取第 \(index) 项，共 \(received) 项"
                    let provider = item.provider
                    let type = FileMannMediaRepresentation.preferredTypeIdentifier(
                        from: provider.registeredTypeIdentifiers
                    )
                    let recoverStill = recoverHiddenLivePhotos && type.map {
                        $0 == UTType.jpeg.identifier || $0 == UTType.image.identifier ||
                            FileMannMediaRepresentation.isHEICType($0)
                    } == true
                    let declaredLive = LivePhotoArchive.isLive(provider)
                    let live = declaredLive || recoverStill
                    let source = LivePhotoArchive.Source()
                    if !live && type == nil {
                        issues.append(ShareIssue(id: index, provider: provider, name: item.name,
                                                 reason: "没有可用的图片或视频格式"))
                    } else {
                        do {
                            let outcome = try await ShareStillReview.receive(
                                provider, index: index, batchID: receipt.id,
                                inbox: inbox, filenameHint: item.hint, isLive: live, source: source
                            )
                            try Task.checkCancellation()
                            switch outcome {
                            case .original(let url):
                                record(url)
                                if live { liveCount += 1 }
                            case .needsApproval(let still):
                                let format = still.signature == .heic ? "HEIC" : "JPEG"
                                let log = LivePhotoLog(receipt.id, index)
                                if !live { log.provider(provider) }
                                log.note("静态图待确认", ["识别实况": declaredLive ? 1 : 0, "按实况处理": live ? 1 : 0, "标识": source.assetID == nil ? 0 : 1,
                                                      "含配对标识": still.pairingID == nil ? 0 : 1,
                                                      "HEIC": still.signature == .heic ? 1 : 0,
                                                      "拍摄时间": still.capturedAt == nil ? 0 : 1])
                                issues.append(ShareIssue(
                                    id: index, provider: provider, name: still.name?.value ?? item.name,
                                    reason: live ? "实况配对未成功，可仅保留 \(format) 静态图。"
                                                 : "未取得 HEIC 原件，可保留 JPEG 副本。",
                                    still: still, isLive: live, assetID: source.assetID
                                ))
                            }
                        } catch {
                            try Task.checkCancellation()
                            LivePhotoLog(receipt.id, index).note("分享未暂存", ["识别实况": declaredLive ? 1 : 0, "按实况处理": live ? 1 : 0], error: error)
                            issues.append(ShareIssue(
                                id: index, provider: provider, name: item.name,
                                reason: live ? "实况未成对暂存。\(error.localizedDescription)"
                                             : error.localizedDescription,
                                isLive: live, assetID: source.assetID
                            ))
                        }
                    }
                    progress = Double(index) / Double(received)
                }
                message = ""
                if issues.isEmpty { close() } else { phase = .review }
            } catch {
                guard !Task.isCancelled else { return }
                LivePhotoLog(batch?.id).note("分享目录或批次初始化失败", error: error)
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

    func matchLivePhotos() {
        guard phase == .review, let batch, hasLiveIssues else { return }
        phase = .matching
        message = "正在查找相册实况"
        progress = 0
        work = Task {
            defer {
                work = nil
                if phase == .matching && Task.isCancelled {
                    message = ""
                    phase = .review
                }
            }
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            guard !Task.isCancelled else { return }
            guard PhotoAssetFilenameResolver.isAuthorized else {
                message = "无法读取相册。请在设置中允许 FileMann 访问对应照片，或转交主 App 补全。"
                phase = .review
                return
            }
            var requests = [LiveRecoveryRequest]()
            for issue in issues where issue.isLive {
                requests.append(await issue.reference(batch: batch.id))
                guard !Task.isCancelled else { return }
            }
            let results = await LivePhotoRecovery.lookup(
                requests, bookmarks: [:], includeHidden: includeHidden
            ) { done, total in
                guard !Task.isCancelled else { return false }
                self.message = "正在比对本机照片 \(done)/\(total)"
                self.progress = Double(done) / Double(total)
                return true
            }
            guard !Task.isCancelled else { return }
            for request in requests {
                guard let i = issues.firstIndex(where: { $0.id == request.index }),
                      let match = results[request.id] else { continue }
                switch match {
                case .exact(let asset):
                    await recover(request, from: .library(asset, confirmed: false))
                case .suggestions(let assets, let reason):
                    issues[i].candidates = assets
                    issues[i].reason = reason ?? "请核对候选实况。"
                }
            }
            finishMatching()
        }
    }

    func stopMatching() {
        guard phase == .matching else { return }
        work?.cancel()
        message = "正在停止查找"
    }

    func confirmMatch(_ index: Int, asset: PHAsset) {
        guard phase == .review, let batch,
              let issue = issues.first(where: { $0.id == index && $0.isLive }),
              issue.candidates.contains(where: { $0.localIdentifier == asset.localIdentifier }) else { return }
        beginRecovery(issue.request(batch: batch.id), from: .library(asset, confirmed: true))
    }

    func usePickedPhoto(_ index: Int, provider: NSItemProvider) {
        guard phase == .review, let batch,
              let issue = issues.first(where: { $0.id == index && $0.isLive }) else { return }
        beginRecovery(issue.request(batch: batch.id), from: .picker(provider))
    }

    private enum RecoverySource {
        case library(PHAsset, confirmed: Bool)
        case picker(NSItemProvider)
    }

    private func beginRecovery(_ request: LiveRecoveryRequest, from source: RecoverySource) {
        phase = .recovering
        work = Task {
            defer { work = nil }
            await recover(request, from: source)
            finishMatching()
        }
    }

    private func recover(_ request: LiveRecoveryRequest, from source: RecoverySource) async {
        phase = .recovering
        message = "正在验证第 \(request.index) 项的原图和 MOV"
        do {
            let url: URL
            switch source {
            case .library(let asset, let confirmed):
                url = try await LivePhotoRecovery.stage(request, asset: asset, in: inboxDirectory(),
                                                       confirmed: confirmed)
            case .picker(let provider):
                // A locked hidden asset may be available only through the user's picker grant.
                request.log.note("分享页手动指定实况")
                url = try await LivePhotoArchive.stage(
                    provider: provider, index: request.index, batchID: request.batchID,
                    inbox: inboxDirectory(), expectedID: request.pairingID
                )
            }
            guard !Task.isCancelled else { return }
            record(url)
            liveCount += 1
            issues.first { $0.id == request.index }?.still?.discard()
            issues.removeAll { $0.id == request.index }
        } catch {
            if let i = issues.firstIndex(where: { $0.id == request.index }) {
                issues[i].reason = "未能补全。\(error.localizedDescription)"
            }
        }
    }

    private func finishMatching() {
        guard !Task.isCancelled else { return }
        message = ""
        if issues.isEmpty { close() } else { phase = .review }
    }

    /// Recovery and retaining a standalone still are separate decisions.
    /// Pending originals are not counted as staged files or passed to WebDAV.
    func handOffLivePhotos() {
        guard phase == .review, let batch, hasLiveIssues else { return }
        let pending = issues.filter(\.isLive)
        phase = .saving
        progress = 0
        work = Task {
            defer { work = nil }
            let created = Date()
            var records: [LiveRecoveryRequest] = []
            do {
                for (offset, issue) in pending.enumerated() {
                    message = "正在记录待补全实况 \(offset + 1)/\(pending.count)"
                    records.append(await issue.reference(batch: batch.id, created: created))
                    try Task.checkCancellation()
                    progress = Double(offset + 1) / Double(pending.count)
                }
                try LiveRecoveryRequest.save(records, in: inboxDirectory())
                LivePhotoLog(batch.id).note("转交成功", ["数量": records.count,
                    "含预览": records.filter { $0.preview != nil }.count,
                    "含标识": records.filter { $0.assetID != nil }.count,
                    "含拍摄时间": records.filter { $0.capturedAt != nil }.count])
                deferredCount += records.count
                pending.forEach { $0.still?.discard() }
                issues.removeAll { $0.isLive }
                message = ""
                if issues.isEmpty { close() } else { phase = .review }
            } catch {
                guard !Task.isCancelled else { return }
                LivePhotoLog(batch.id).note("转交失败", error: error)
                message = "未能保存待补全列表，可重试。\(error.localizedDescription)"
                phase = .review
            }
        }
    }

    // After a partial save, only failed candidates remain eligible for retry.
    func approveStills() {
        guard phase == .review, let batch, pendingStills > 0 else { return }
        let pending = issues.compactMap(\.still)
        message = ""
        phase = .saving
        progress = 0
        work = Task {
            defer { work = nil }
            for (offset, candidate) in pending.enumerated() {
                guard !Task.isCancelled, candidate.batchID == batch.id else { return }
                message = "正在保留静态图 \(offset + 1)/\(pending.count)"
                do {
                    let url = try await candidate.approve(in: inboxDirectory())
                    guard !Task.isCancelled else { return }
                    record(url)
                    if candidate.isLiveStill {
                        LivePhotoLog(batch.id, candidate.selectionIndex).note("已确认仅保留静态图")
                    }
                    issues.removeAll { $0.id == candidate.selectionIndex }
                } catch {
                    guard !Task.isCancelled else { return }
                    LivePhotoLog(batch.id, candidate.selectionIndex).note("保留静态图失败", error: error)
                    if let i = issues.firstIndex(where: { $0.id == candidate.selectionIndex }) {
                        issues[i].reason = "暂存失败，可重试。\(error.localizedDescription)"
                    }
                }
                progress = Double(offset + 1) / Double(pending.count)
            }
            message = ""
            if issues.isEmpty { close() } else { phase = .review }
        }
    }
}
