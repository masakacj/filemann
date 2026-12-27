import Foundation
import Photos
import UniformTypeIdentifiers

struct LivePhotoPart: Codable, Equatable {
    enum Role: String, Codable { case still, motion }
    let id: UUID
    let role: Role
    var edited: Bool? = nil

    var label: String {
        let version = edited == true ? "编辑版 · " : ""
        let still = edited == true ? "静态图" : "静态原图"
        return "实况 · \(id.uuidString.prefix(6)) · \(version)\(role == .still ? still : "配对 MOV")"
    }
}

/// One user selection, two unmodified resources. Never render a PHLivePhoto
/// into a UIImage or infer a relationship from matching filenames.
enum LivePhotoArchive {
    static let identifier = "com.apple.live-photo"

    /// Preserve only an unambiguous public PhotoKit locator across retries.
    final class Source {
        private var identifiers = Set<String>()
        var assetID: String? { identifiers.count == 1 ? identifiers.first : nil }
        func observe(_ ids: [String]) {
            identifiers.formUnion(ids.filter { !$0.isEmpty })
        }
    }

    enum Version: Equatable {
        case original, edited
        var still: PHAssetResourceType { self == .original ? .photo : .fullSizePhoto }
        var movie: PHAssetResourceType { self == .original ? .pairedVideo : .fullSizePairedVideo }
    }

    static func version(for types: [PHAssetResourceType]) -> Version? {
        [Version.original, .edited].first { types.contains($0.still) && types.contains($0.movie) }
    }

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

    static func load(from provider: NSItemProvider, log: LivePhotoLog? = nil) async throws -> PHLivePhoto {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadObject(ofClass: PHLivePhoto.self) { object, error in
                guard let photo = object as? PHLivePhoto else {
                    log?.note("系统未返回实况对象", error: error)
                    continuation.resume(throwing: Issue.missingPair)
                    return
                }
                continuation.resume(returning: photo)
            }
        }
    }

    /// The public PhotoKit validator may issue a degraded placeholder first.
    /// A filename match or a still-only callback is not proof of a valid pair.
    static func validate(photo: URL, movie: URL, log: LivePhotoLog? = nil) async throws -> PHLivePhoto {
        try Task.checkCancellation()
        log?.note("开始系统配对验证")
        return try await withCheckedThrowingContinuation { continuation in
            PHLivePhoto.request(
                withResourceFileURLs: [photo, movie], placeholderImage: nil,
                targetSize: CGSize(width: 320, height: 320), contentMode: .aspectFit
            ) { result, info in
                if info[PHLivePhotoInfoIsDegradedKey] as? Bool == true { return }
                if let result {
                    log?.note("系统配对验证通过")
                    continuation.resume(returning: result)
                } else {
                    log?.note("系统配对验证失败", error: info[PHLivePhotoInfoErrorKey] as? Error)
                    continuation.resume(throwing: Issue.invalidPair)
                }
            }
        }
    }

    static func stage(
        provider: NSItemProvider, index: Int, batchID: UUID?, inbox: URL,
        review: ShareStillReview? = nil, source: Source? = nil
    ) async throws -> URL {
        let log = LivePhotoLog(batchID, index)
        log.provider(provider)
        var failure: Error = Issue.missingPair
        if provider.canLoadObject(ofClass: PHLivePhoto.self) {
            for attempt in 1...2 {
                try Task.checkCancellation()
                do {
                    log.note("请求实况对象", ["尝试": attempt])
                    let live = try await load(from: provider, log: log)
                    defer { withExtendedLifetime(live) {} }
                    let resources = PHAssetResource.assetResources(for: live)
                    source?.observe(resources.map(\.assetLocalIdentifier))
                    return try await stage(
                        resources: resources,
                        index: index, batchID: batchID, inbox: inbox, review: review
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log.note("实况对象读取或暂存失败", ["尝试": attempt], error: error)
                    failure = error
                }
            }
        }

        // A Live Photo sender can expose individual file representations
        // without providing a loadable PHLivePhoto. Only accept two files
        // from this selection, after PhotoKit validates the original pair.
        let types = provider.registeredTypeIdentifiers
        let photos = types.filter {
            FileMannMediaRepresentation.isHEICType($0) ||
                $0 == UTType.jpeg.identifier || $0 == UTType.image.identifier
        }
        guard !photos.isEmpty,
              let movieType = [UTType.quickTimeMovie, .movie, .video].first(where: {
                  types.contains($0.identifier)
              }) else {
            log.note("独立文件资源不全", ["可读图类型数": photos.count])
            throw failure
        }
        log.note("尝试单独读取图像和视频")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hint = provider.suggestedName
        let image = try await FileMannMediaRepresentation.withProviderFile(
            provider, restrictedTo: photos
        ) { url, type -> (URL, String, String) in
            try FileMannMediaRepresentation.coordinatedRead(at: url) { source in
                let signature: FileMannMediaRepresentation.FileSignature
                do {
                    signature = try FileMannMediaRepresentation.verifyOriginalRepresentation(
                        at: source, typeIdentifier: type, suggestedName: hint
                    )
                } catch {
                    // This representation may disappear as soon as we return.
                    review?.capture(source, sourceName: url.lastPathComponent)
                    throw error
                }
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
        var published = false
        defer {
            if !published && !Task.isCancelled {
                review?.capture(image.0, sourceName: image.1)
            }
        }
        let movie = root.appendingPathComponent("movie.mov")
        log.note("已读取图像，开始读取视频")
        let movieName = try await FileMannMediaRepresentation.withProviderFile(
            provider, restrictedTo: [movieType.identifier]
        ) { url, _ -> String in
            try FileMannMediaRepresentation.coordinatedRead(at: url) { source in
                guard movieType == .quickTimeMovie || url.pathExtension.lowercased() == "mov" else {
                    throw Issue.missingPair
                }
                try FileManager.default.copyItem(at: source, to: movie)
                return url.lastPathComponent
            }
        }
        _ = try await validate(photo: image.0, movie: movie, log: log)
        try Task.checkCancellation()
        let result = try publish(
            photo: image.0, movie: movie, photoName: image.1, movieName: movieName,
            photoType: image.2, index: index, batchID: batchID, inbox: inbox
        )
        published = true
        log.note("独立文件验证后已成对暂存")
        return result
    }

    /// Prefer the original pair. Apple also delivers edited-only pairs.
    /// Never mix versions or silently downgrade on a network failure.
    static func stage(
        resources: [PHAssetResource], index: Int, batchID: UUID?, inbox: URL,
        review: ShareStillReview? = nil
    ) async throws -> URL {
        let log = LivePhotoLog(batchID, index)
        log.resources(resources)
        let version = Self.version(for: resources.map(\.type))
        switch version {
        case .original: log.note("选用原始配对")
        case .edited: log.note("选用编辑版配对")
        case nil: log.note("缺少同一版本的静态图或配对视频")
        }
        let stillType = version?.still ?? (resources.contains { $0.type == .photo } ? .photo : .fullSizePhoto)
        guard let still = resources.first(where: { $0.type == stillType }),
              version != nil || review != nil else { throw Issue.missingPair }
        let type = still.uniformTypeIdentifier
        let requestedHEIC = FileMannMediaRepresentation.isHEICType(type) ||
            ["heic", "heif"].contains((still.originalFilename as NSString).pathExtension.lowercased())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent(requestedHEIC ? "image.heic" : "image.jpg")
        let movie = root.appendingPathComponent("movie.mov")
        try Task.checkCancellation()
        try await readResource(still, to: photo, log: log, motion: false)
        var published = false
        defer {
            if !published && !Task.isCancelled {
                review?.capture(photo, sourceName: still.originalFilename)
            }
        }
        try Task.checkCancellation()
        guard let version, let clip = resources.first(where: { $0.type == version.movie }) else {
            throw Issue.missingPair
        }
        guard still.assetLocalIdentifier == clip.assetLocalIdentifier else {
            log.note("图像与视频的资源标识不同")
            throw Issue.invalidPair
        }
        try await readResource(clip, to: movie, log: log, motion: true)
        try Task.checkCancellation()
        let signature = try FileMannMediaRepresentation.fileSignature(at: photo)
        guard signature == .heic || (!requestedHEIC && signature == .jpeg) else {
            log.note("图像格式与原件不符", ["要求HEIC": requestedHEIC ? 1 : 0, "收到JPEG": signature == .jpeg ? 1 : 0])
            throw Issue.incompatibleStill
        }
        _ = try await validate(photo: photo, movie: movie, log: log)
        try Task.checkCancellation()
        let result = try publish(
            photo: photo, movie: movie, photoName: still.originalFilename,
            movieName: clip.originalFilename, photoType: type, index: index,
            batchID: batchID, inbox: inbox, edited: version == .edited
        )
        published = true
        log.note("相册实况已成对暂存")
        return result
    }

    private static func readResource(
        _ resource: PHAssetResource, to file: URL, log: LivePhotoLog, motion: Bool
    ) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let progress = CloudProgress()
        options.progressHandler = { fraction in
            if let percent = progress.sample(fraction) {
                log.note("iCloud 下载进度", ["视频": motion ? 1 : 0, "百分比": percent])
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        log.note("开始读取资源", ["视频": motion ? 1 : 0, "允许联网": 1])
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options)
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            log.note("资源读取完成", ["视频": motion ? 1 : 0, "耗时毫秒": elapsed])
        } catch {
            log.note("资源读取失败", ["视频": motion ? 1 : 0], error: error)
            throw error
        }
    }

    private final class CloudProgress {
        private let lock = NSLock()
        private var last = -1
        func sample(_ fraction: Double) -> Int? {
            guard fraction.isFinite else { return nil }
            let value = Int(min(1, max(0, fraction)) * 100)
            lock.lock()
            defer { lock.unlock() }
            guard value / 25 > last else { return nil }
            last = value / 25
            return value
        }
    }

    static func publish(
        photo: URL, movie: URL, photoName: String, movieName: String,
        photoType: String, index: Int, batchID: UUID?, inbox: URL, edited: Bool = false
    ) throws -> URL {
        let id = UUID()
        let first = try FileMannShareFileNaming.stageForQueue(
            sourceURL: photo, suggestedName: photoName, typeIdentifier: photoType,
            selectionIndex: index, batchID: batchID,
            livePart: LivePhotoPart(id: id, role: .still, edited: edited), in: inbox
        )
        do {
            try Task.checkCancellation()
            _ = try FileMannShareFileNaming.stageForQueue(
                sourceURL: movie, suggestedName: movieName, typeIdentifier: UTType.quickTimeMovie.identifier,
                selectionIndex: index, batchID: batchID,
                livePart: LivePhotoPart(id: id, role: .motion, edited: edited), in: inbox
            )
            return first
        } catch {
            try? FileMannShareFileNaming.discardStagedFile(first)
            throw error
        }
    }
}
