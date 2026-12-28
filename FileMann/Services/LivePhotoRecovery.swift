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
        _ requests: [LiveRecoveryRequest], bookmarks: [String: Data],
        progress: @MainActor (Int, Int) -> Bool
    ) async -> [String: Match] {
        var matches: [String: Match] = [:]
        var references: [LivePreviewSearch.Reference] = []
        for request in requests {
            if Task.isCancelled { return [:] }
            let match = locate(request, stillBookmark: bookmarks[request.id], references: &references)
            matches[request.id] = match
        }
        let suggestions = await LivePreviewSearch.search(references, progress: progress)
        matches.merge(suggestions) { _, newer in newer }
        return matches
    }

    private static func locate(
        _ request: LiveRecoveryRequest, stillBookmark: Data?, references: inout [LivePreviewSearch.Reference]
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
            if let asset = PhotoAssetFilenameResolver.accessibleAsset(id), asset.localIdentifier == id {
                if asset.mediaSubtypes.contains(.photoLive) {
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
            let suggestions = near(date, log: log)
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

    private static func near(_ date: Date, log: LivePhotoLog) -> [PHAsset] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "creationDate >= %@ AND creationDate <= %@ AND (mediaSubtypes & %d) != 0",
            date.addingTimeInterval(-2) as NSDate, date.addingTimeInterval(2) as NSDate,
            PHAssetMediaSubtype.photoLive.rawValue
        )
        options.fetchLimit = 4
        let found = PHAsset.fetchAssets(with: .image, options: options)
        var suggestions: [PHAsset] = []
        for index in 0..<found.count {
            let asset = found.object(at: index)
            if asset.mediaSubtypes.contains(.photoLive) { suggestions.append(asset) }
            if suggestions.count == 4 { break }
        }
        log.note("按拍摄时间查找", ["范围秒": 2, "图像数": found.count, "实况候选": suggestions.count])
        return suggestions
    }

    static func stage(
        _ request: LiveRecoveryRequest, asset: PHAsset, in inbox: URL,
        confirmed: Bool = false
    ) async throws {
        request.log.note("准备从相册读取", ["手动确认": confirmed ? 1 : 0,
                                       "实况标记": asset.mediaSubtypes.contains(.photoLive) ? 1 : 0])
        guard asset.mediaSubtypes.contains(.photoLive),
              confirmed || request.assetID == asset.localIdentifier else {
            request.log.note("跳过非实况或未经确认的项目")
            throw LivePhotoArchive.Issue.invalidPair
        }
        try Task.checkCancellation()
        _ = try await LivePhotoArchive.stage(
            resources: PHAssetResource.assetResources(for: asset),
            index: request.index, batchID: request.batchID, inbox: inbox
        )
    }
}
