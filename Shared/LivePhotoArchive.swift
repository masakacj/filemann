import Foundation
import Photos
import UniformTypeIdentifiers

struct LivePhotoPart: Codable, Equatable {
    enum Role: String, Codable { case still, motion }
    let id: UUID
    let role: Role
}

/// One user selection, two unmodified resources. Never render a PHLivePhoto
/// into a UIImage or infer a relationship from matching filenames.
enum LivePhotoArchive {
    static let identifier = "com.apple.live-photo"

    enum Issue: LocalizedError {
        case missingPair, invalidPair, incompatibleStill

        var errorDescription: String? {
            switch self {
            case .missingPair:
                return "实况照片缺少可读取的静态原图或配对 MOV。请在 FileMann「传输」中从相册导入实况原件。"
            case .invalidPair:
                return "系统无法将这两个文件验证为同一张实况照片。请检查是否为未经转换的原始配对文件。"
            case .incompatibleStill:
                return "实况静态图格式与原件不符，不能将转换后的副本当作可恢复的实况。"
            }
        }
    }

    static func isLive(_ provider: NSItemProvider) -> Bool {
        provider.registeredTypeIdentifiers.contains(identifier) ||
            provider.canLoadObject(ofClass: PHLivePhoto.self)
    }

    static func load(from provider: NSItemProvider) async throws -> PHLivePhoto {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadObject(ofClass: PHLivePhoto.self) { object, _ in
                guard let photo = object as? PHLivePhoto else {
                    continuation.resume(throwing: Issue.missingPair)
                    return
                }
                continuation.resume(returning: photo)
            }
        }
    }

    /// The public PhotoKit validator may issue a degraded placeholder first.
    /// A filename match or a still-only callback is not proof of a valid pair.
    static func validate(photo: URL, movie: URL) async throws -> PHLivePhoto {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            PHLivePhoto.request(
                withResourceFileURLs: [photo, movie], placeholderImage: nil,
                targetSize: CGSize(width: 320, height: 320), contentMode: .aspectFit
            ) { result, info in
                if info[PHLivePhotoInfoIsDegradedKey] as? Bool == true { return }
                if let result {
                    continuation.resume(returning: result)
                } else {
                    continuation.resume(throwing: Issue.invalidPair)
                }
            }
        }
    }

    static func stage(
        provider: NSItemProvider, index: Int, batchID: UUID?, inbox: URL
    ) async throws -> URL {
        let live = try await load(from: provider)
        defer { withExtendedLifetime(live) {} }
        return try await stage(
            resources: PHAssetResource.assetResources(for: live),
            index: index, batchID: batchID, inbox: inbox
        )
    }

    /// Only take the two original components from the same PhotoKit object.
    /// Do not combine the edited still with the original movie, or vice versa.
    static func stage(
        resources: [PHAssetResource], index: Int, batchID: UUID?, inbox: URL
    ) async throws -> URL {
        guard let still = resources.first(where: { $0.type == .photo }),
              let clip = resources.first(where: { $0.type == .pairedVideo })
        else { throw Issue.missingPair }
        let type = still.uniformTypeIdentifier
        let requestedHEIC = FileMannMediaRepresentation.isHEICType(type) ||
            ["heic", "heif"].contains((still.originalFilename as NSString).pathExtension.lowercased())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent(requestedHEIC ? "image.heic" : "image.jpg")
        let movie = root.appendingPathComponent("movie.mov")
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try Task.checkCancellation()
        try await manager.writeData(for: still, toFile: photo, options: options)
        try Task.checkCancellation()
        try await manager.writeData(for: clip, toFile: movie, options: options)
        try Task.checkCancellation()
        let signature = try FileMannMediaRepresentation.fileSignature(at: photo)
        guard signature == .heic || (!requestedHEIC && signature == .jpeg) else {
            throw Issue.incompatibleStill
        }
        return try publish(
            photo: photo, movie: movie, photoName: still.originalFilename,
            movieName: clip.originalFilename, photoType: type, index: index,
            batchID: batchID, inbox: inbox
        )
    }

    static func publish(
        photo: URL, movie: URL, photoName: String, movieName: String,
        photoType: String, index: Int, batchID: UUID?, inbox: URL
    ) throws -> URL {
        let id = UUID()
        let first = try FileMannShareFileNaming.stageForQueue(
            sourceURL: photo, suggestedName: photoName, typeIdentifier: photoType,
            selectionIndex: index, batchID: batchID,
            livePart: LivePhotoPart(id: id, role: .still), in: inbox
        )
        do {
            try Task.checkCancellation()
            _ = try FileMannShareFileNaming.stageForQueue(
                sourceURL: movie, suggestedName: movieName, typeIdentifier: UTType.quickTimeMovie.identifier,
                selectionIndex: index, batchID: batchID,
                livePart: LivePhotoPart(id: id, role: .motion), in: inbox
            )
            return first
        } catch {
            try? FileMannShareFileNaming.discardStagedFile(first)
            throw error
        }
    }
}
