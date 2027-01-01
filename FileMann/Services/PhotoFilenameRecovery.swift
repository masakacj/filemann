import Foundation
import Photos
import UniformTypeIdentifiers

/// A filename is restored only for an exact-byte match with a user-selected
/// Photos resource. Neither a matching size nor timestamp proves identity.
struct PhotoFilenameRecoveryCandidate: Sendable {
    let originalFilename: String
    let byteCount: Int64
    let sha256: Data
}

enum PhotoFilenameRecoveryPolicy {
    /// Identical bytes may belong to different Photos assets with
    /// different original names. Never assign one guessed name to
    /// multiple distinct staged queue entries.
    static func uniquePendingMatches(
        _ candidates: [(taskID: UUID, name: String, sha256: Data)]
    ) -> [(UUID, String)] {
        var counts: [Data: Int] = [:]
        for candidate in candidates {
            counts[candidate.sha256, default: 0] += 1
        }
        return candidates.compactMap { item in
            counts[item.sha256] == 1
                ? (item.taskID, item.name) : nil
        }
    }

    static func uniquelyMatchingName(
        byteCount: Int64,
        sha256: Data,
        candidates: [PhotoFilenameRecoveryCandidate]
    ) -> String? {
        let names = Set(candidates.compactMap { candidate -> String? in
            guard candidate.byteCount == byteCount,
                  candidate.sha256 == sha256,
                  FileMannShareFileNaming.isReliableOriginalFilename(
                    candidate.originalFilename
                  ) else { return nil }
            return candidate.originalFilename
        })
        return names.count == 1 ? names.first : nil
    }
}

enum PhotoAssetFilenameResolver {
    static func accessibleAsset(_ id: String?, includeHidden: Bool = false) -> PHAsset? {
        guard isAuthorized, let id else { return nil }
        let options = PHFetchOptions()
        options.includeHiddenAssets = includeHidden
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
    }

    static var isAuthorized: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    static func originalFilename(
        assetIdentifier: String?,
        provider: NSItemProvider
    ) -> String? {
        guard let asset = accessibleAsset(assetIdentifier) else { return nil }

        let selectedType = FileMannMediaRepresentation
            .preferredTypeIdentifier(
                from: provider.registeredTypeIdentifiers
            )
        let movieType = selectedType.flatMap { UTType($0) }
        let isVideo = !asset.mediaSubtypes.contains(.photoLive) &&
            (movieType?.conforms(to: .movie) == true ||
            movieType?.conforms(to: .video) == true ||
            (movieType == nil && asset.mediaType == .video))

        let resourceKinds: [PHAssetResourceType] = isVideo
            ? [.video, .fullSizeVideo]
            : [.photo, .fullSizePhoto, .alternatePhoto]
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resourceKinds.lazy.compactMap { kind in
            resources.first(where: { $0.type == kind })
        }.first

        // originalFilename is supported on the iOS 17 deployment target.
        // On newer SDKs it is deprecated in favor of filename, but does
        // not require a private Photos API.
        guard let name = original?.originalFilename,
              FileMannShareFileNaming.isReliableOriginalFilename(name) else {
            return nil
        }
        return name
    }
}
