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
    static var isAuthorized: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    static func originalFilename(
        assetIdentifier: String?,
        provider: NSItemProvider
    ) -> String? {
        guard isAuthorized,
              let assetIdentifier,
              let asset = PHAsset.fetchAssets(
                  withLocalIdentifiers: [assetIdentifier], options: nil
              ).firstObject else { return nil }

        let selectedType = FileMannMediaRepresentation
            .preferredTypeIdentifier(
                from: provider.registeredTypeIdentifiers
            )
        let movieType = selectedType.flatMap { UTType($0) }
        let isVideo = movieType?.conforms(to: .movie) == true ||
            movieType?.conforms(to: .video) == true ||
            (movieType == nil && asset.mediaType == .video)

        let resourceKinds: [PHAssetResourceType] = isVideo
            ? [.video, .pairedVideo, .fullSizeVideo]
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
