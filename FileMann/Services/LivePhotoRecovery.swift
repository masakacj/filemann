import Foundation
import Photos

/// Only the system's original identifier may initiate automatic recovery.
/// A time match is a suggestion. It always needs a separate user decision.
enum LivePhotoRecovery {
    enum Match {
        case exact(PHAsset)
        case suggestions([PHAsset])
    }

    static func lookup(_ request: LiveRecoveryRequest) async -> Match {
        guard PhotoAssetFilenameResolver.isAuthorized else { return .suggestions([]) }
        if let id = request.assetID, !id.isEmpty,
           let asset = PhotoAssetFilenameResolver.accessibleAsset(id),
           asset.localIdentifier == id, asset.mediaSubtypes.contains(.photoLive) {
            return .exact(asset)
        }
        guard let date = request.capturedAt else { return .suggestions([]) }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "creationDate >= %@ AND creationDate <= %@",
            date.addingTimeInterval(-2) as NSDate, date.addingTimeInterval(2) as NSDate
        )
        options.fetchLimit = 16
        let found = PHAsset.fetchAssets(with: .image, options: options)
        var suggestions: [PHAsset] = []
        for index in 0..<found.count {
            let asset = found.object(at: index)
            if asset.mediaSubtypes.contains(.photoLive) { suggestions.append(asset) }
            if suggestions.count == 4 { break }
        }
        return .suggestions(suggestions)
    }

    static func stage(
        _ request: LiveRecoveryRequest, asset: PHAsset, in inbox: URL,
        confirmed: Bool = false
    ) async throws {
        guard asset.mediaSubtypes.contains(.photoLive),
              confirmed || request.assetID == asset.localIdentifier else {
            throw LivePhotoArchive.Issue.invalidPair
        }
        try Task.checkCancellation()
        _ = try await LivePhotoArchive.stage(
            resources: PHAssetResource.assetResources(for: asset),
            index: request.index, batchID: request.batchID, inbox: inbox
        )
    }
}
