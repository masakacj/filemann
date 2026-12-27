import Foundation
import Photos

enum LivePhotoRestore {
    enum Failure: LocalizedError {
        case incomplete, noPermission, unsupported

        var errorDescription: String? {
            switch self {
            case .incomplete: return "下载的文件不完整，请刷新 NAS 目录后重试。"
            case .noPermission: return "未获得添加照片权限，可在系统设置中允许 FileMann 添加照片。"
            case .unsupported: return "当前设备不支持把这组资源写入实况相册。"
            }
        }
    }

    static func isStill(_ item: RemoteMediaEntry) -> Bool {
        item.kind == .image && ["heic", "heif", "jpg", "jpeg"].contains(
            (item.name as NSString).pathExtension.lowercased()
        )
    }

    static func sameStem(_ photo: RemoteMediaEntry, _ movie: RemoteMediaEntry) -> Bool {
        (photo.name as NSString).deletingPathExtension.caseInsensitiveCompare(
            (movie.name as NSString).deletingPathExtension
        ) == .orderedSame
    }

    static func candidates(for photo: RemoteMediaEntry, in entries: [RemoteMediaEntry]) -> [RemoteMediaEntry] {
        guard isStill(photo) else { return [] }
        return entries.filter {
            $0.kind == .video && ($0.name as NSString).pathExtension.lowercased() == "mov" &&
            ($0.path as NSString).deletingLastPathComponent == (photo.path as NSString).deletingLastPathComponent
        }.sorted {
            let left = sameStem(photo, $0), right = sameStem(photo, $1)
            if left != right { return left }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// A name match never authorizes a restore. Fetch both originals, ignoring
    /// the thumbnail and display caches, and let Photos validate their metadata.
    static func restore(
        photo: RemoteMediaEntry, movie: RemoteMediaEntry,
        download: (String) async throws -> URL,
        save: (URL, URL) async throws -> Void
    ) async throws {
        guard !candidates(for: photo, in: [movie]).isEmpty else { throw Failure.incomplete }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func fetch(_ entry: RemoteMediaEntry) async throws -> URL {
            try Task.checkCancellation()
            let tmp = try await download(entry.path)
            defer { try? fm.removeItem(at: tmp) }
            let size = try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, entry.size <= 0 || Int64(size) == entry.size else {
                throw Failure.incomplete
            }
            let target = dir.appendingPathComponent((entry.name as NSString).lastPathComponent)
            try fm.moveItem(at: tmp, to: target)
            return target
        }
        let still = try await fetch(photo)
        let clip = try await fetch(movie)
        _ = try await LivePhotoArchive.validate(photo: still, movie: clip)
        try Task.checkCancellation()
        try await save(still, clip)
    }

    /// Called only after the person confirms the selected resources.
    static func addToLibrary(photo: URL, movie: URL) async throws {
        let types = [PHAssetResourceType.photo, .pairedVideo].map { NSNumber(value: $0.rawValue) }
        guard PHAssetCreationRequest.supportsAssetResourceTypes(types) else { throw Failure.unsupported }
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else { throw Failure.noPermission }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let stillOptions = PHAssetResourceCreationOptions()
            stillOptions.originalFilename = photo.lastPathComponent
            let movieOptions = PHAssetResourceCreationOptions()
            movieOptions.originalFilename = movie.lastPathComponent
            request.addResource(with: .photo, fileURL: photo, options: stillOptions)
            request.addResource(with: .pairedVideo, fileURL: movie, options: movieOptions)
        }
    }
}
