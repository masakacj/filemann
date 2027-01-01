import Foundation
import Photos

/// Only the system's original identifier may initiate automatic recovery.
/// Time, visual and filename matches are suggestions. They need user confirmation.
enum LivePhotoRecovery {
    enum Match {
        case exact(PHAsset)
        case suggestions([PHAsset], reason: String?)
    }

    static func lookup(_ request: LiveRecoveryRequest) async -> Match {
        let matches = await lookup([request], bookmarks: [:]) { _, _ in true }
        return matches[request.id] ?? .suggestions([], reason: "没有可用候选。")
    }

    static func lookup(
        _ requests: [LiveRecoveryRequest], bookmarks: [String: Data], includeHidden: Bool = false,
        progress: @MainActor (Int, Int) -> Bool
    ) async -> [String: Match] {
        var matches: [String: Match] = [:]
        var references: [LivePreviewSearch.Reference] = []
        for request in requests {
            if Task.isCancelled { return [:] }
            let match = locate(request, stillBookmark: bookmarks[request.id],
                               includeHidden: includeHidden, references: &references)
            matches[request.id] = match
        }
        let suggestions = await LivePreviewSearch.search(references, includeHidden: includeHidden, progress: progress)
        matches.merge(suggestions) { _, newer in newer }
        return matches
    }

    private static func locate(
        _ request: LiveRecoveryRequest, stillBookmark: Data?, includeHidden: Bool,
        references: inout [LivePreviewSearch.Reference]
    ) -> Match {
        let log = request.log
        log.note("开始匹配", ["标识": request.assetID == nil ? 0 : 1,
                          "拍摄时间": request.capturedAt == nil ? 0 : 1,
                          "转交预览": request.preview == nil ? 0 : 1,
                          "队列静态图": stillBookmark == nil ? 0 : 1])
        guard PhotoAssetFilenameResolver.isAuthorized else {
            log.permission(PHPhotoLibrary.authorizationStatus(for: .readWrite))
            return .suggestions([], reason: "未授权读取相册，可手动指定。")
        }
        var reason = "分享未提供照片标识"
        if let id = request.assetID, !id.isEmpty {
            if let asset = PhotoAssetFilenameResolver.accessibleAsset(id, includeHidden: includeHidden),
               asset.localIdentifier == id {
                if asset.mediaSubtypes.contains(.photoLive) || hasPair(asset) {
                    log.note("系统标识精确匹配")
                    return .exact(asset)
                }
                log.note("标识对应的项目未标记为实况")
                log.resources(PHAssetResource.assetResources(for: asset))
                reason = "标识对应的照片没有实况标记"
            } else {
                log.note("授权范围内找不到对应标识")
                reason = "授权范围内找不到原件"
            }
        }
        var capture = request.capturedAt
        var still: URL?
        if let bookmark = stillBookmark {
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                  bookmarkDataIsStale: &stale)
                still = url
                if capture == nil {
                    capture = ShareStillReview.captureDate(at: url)
                    log.note("从队列静态图重读拍摄时间", ["取得": capture == nil ? 0 : 1, "书签过期": stale ? 1 : 0])
                }
            } catch {
                log.note("静态图书签不可读", error: error)
            }
        }
        if let date = capture {
            let suggestions = near(date, includeHidden: includeHidden, log: log)
            if !suggestions.isEmpty {
                return .suggestions(suggestions, reason: "拍摄时间相近，请点开核对后确认。")
            }
            reason += "，拍摄时间附近未找到实况"
        } else {
            log.note("无可用拍摄时间")
            reason += "，没有可用的拍摄时间"
        }
        if let reference = LivePreviewSearch.Reference(request, still: still) {
            references.append(reference)
            return .suggestions([], reason: "未完成本机查找，请检查相册权限或手动指定。")
        }
        return .suggestions([], reason: reason + "。缺少可用预览和文件名，请手动指定。")
    }

    private static func near(_ date: Date, includeHidden: Bool, log: LivePhotoLog) -> [PHAsset] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = includeHidden
        options.predicate = NSPredicate(
            format: "creationDate >= %@ AND creationDate <= %@",
            date.addingTimeInterval(-2) as NSDate, date.addingTimeInterval(2) as NSDate
        )
        let found = PHAsset.fetchAssets(with: .image, options: options)
        var suggestions: [PHAsset] = []
        for index in 0..<found.count {
            let asset = found.object(at: index)
            if asset.mediaSubtypes.contains(.photoLive) || hasPair(asset) { suggestions.append(asset) }
            if suggestions.count == 4 { break }
        }
        log.note("按拍摄时间查找", ["范围秒": 2, "图像数": found.count, "实况候选": suggestions.count])
        return suggestions
    }

    static func hasPair(_ asset: PHAsset) -> Bool {
        LivePhotoArchive.version(for: PHAssetResource.assetResources(for: asset).map(\.type)) != nil
    }

    @discardableResult
    static func stage(
        _ request: LiveRecoveryRequest, asset: PHAsset, in inbox: URL,
        confirmed: Bool = false
    ) async throws -> URL {
        request.log.note("准备从相册读取", ["手动确认": confirmed ? 1 : 0,
                                       "实况标记": asset.mediaSubtypes.contains(.photoLive) ? 1 : 0])
        guard asset.mediaType == .image,
              confirmed || request.assetID == asset.localIdentifier else {
            request.log.note("跳过非实况或未经确认的项目")
            throw LivePhotoArchive.Issue.invalidPair
        }
        try Task.checkCancellation()
        return try await importPair(asset, in: inbox, index: request.index, batch: request.batchID,
                                    expectedID: request.pairingID)
    }

    /// A downloaded image may be playable in Photos even when the picker
    /// does not expose it through its Live Photos filter.
    @discardableResult
    static func importPair(_ asset: PHAsset, in inbox: URL, index: Int,
                           batch: UUID? = nil, expectedID: UUID? = nil) async throws -> URL {
        let log = LivePhotoLog(batch, index)
        let files = PHAssetResource.assetResources(for: asset)
        var live: PHLivePhoto?
        if LivePhotoArchive.version(for: files.map(\.type)) == nil {
            log.resources(files)
            log.note("相册未列出完整配对，向系统请求实况原件")
            let options = PHLivePhotoRequestOptions()
            options.version = .original
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            live = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PHLivePhoto, Error>) in
                PHImageManager.default().requestLivePhoto(
                    for: asset, targetSize: PHImageManagerMaximumSize, contentMode: .aspectFit, options: options
                ) { value, info in
                    if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                    if let value { continuation.resume(returning: value) }
                    else {
                        log.note("未取得系统实况原件", error: info?[PHImageErrorKey] as? Error)
                        continuation.resume(throwing: LivePhotoArchive.Issue.missingPair)
                    }
                }
            }
        }
        defer { withExtendedLifetime(live) {} }
        let resources = live.map { PHAssetResource.assetResources(for: $0) } ?? files
        return try await LivePhotoArchive.stage(resources: resources, index: index, batchID: batch, inbox: inbox,
                                                expectedID: expectedID)
    }
}
