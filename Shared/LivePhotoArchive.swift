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
        provider.hasItemConformingToTypeIdentifier(identifier) ||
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
        if provider.canLoadObject(ofClass: PHLivePhoto.self),
           let live = try? await load(from: provider) {
            defer { withExtendedLifetime(live) {} }
            let resources = PHAssetResource.assetResources(for: live)
            if resources.contains(where: { $0.type == .photo }),
               resources.contains(where: { $0.type == .pairedVideo }) {
                return try await stage(
                    resources: resources, index: index, batchID: batchID, inbox: inbox
                )
            }
        }

        // A Live Photo sender can expose individual file representations
        // without providing a loadable PHLivePhoto. Only accept two files
        // from this selection, after PhotoKit validates the original pair.
        let types = provider.registeredTypeIdentifiers
        let photos = types.filter {
            FileMannMediaRepresentation.isHEICType($0) || $0 == UTType.jpeg.identifier
        }
        guard !photos.isEmpty, types.contains(UTType.quickTimeMovie.identifier) else {
            throw Issue.missingPair
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hint = provider.suggestedName
        let image = try await FileMannMediaRepresentation.withProviderFile(
            provider, restrictedTo: photos
        ) { url, type -> (URL, String, String) in
            try FileMannMediaRepresentation.coordinatedRead(at: url) { source in
                let signature = try FileMannMediaRepresentation.verifyOriginalRepresentation(
                    at: source, typeIdentifier: type, suggestedName: hint
                )
                guard signature == .jpeg || signature == .heic else { throw Issue.incompatibleStill }
                let copy = root.appendingPathComponent(signature == .heic ? "image.heic" : "image.jpg")
                let name = FileMannShareFileNaming.resolveStagedName(
                    suggestedName: hint, sourceFilename: url.lastPathComponent,
                    typeIdentifier: type, signature: signature
                )
                try FileManager.default.copyItem(at: source, to: copy)
                return (copy, name?.value ?? url.lastPathComponent, type)
            }
        }
        let movie = root.appendingPathComponent("movie.mov")
        let movieName = try await FileMannMediaRepresentation.withProviderFile(
            provider, restrictedTo: [UTType.quickTimeMovie.identifier]
        ) { url, _ -> String in
            try FileMannMediaRepresentation.coordinatedRead(at: url) { source in
                try FileManager.default.copyItem(at: source, to: movie)
                return url.lastPathComponent
            }
        }
        _ = try await validate(photo: image.0, movie: movie)
        try Task.checkCancellation()
        return try publish(
            photo: image.0, movie: movie, photoName: image.1, movieName: movieName,
            photoType: image.2, index: index, batchID: batchID, inbox: inbox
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
