import Foundation
import Photos
import UniformTypeIdentifiers

/// Both targets use the same small log outside Incoming-Share. Never pass
/// provider text, file names, URLs, library IDs, EXIF values or error messages.
struct LivePhotoLog {
    let batch: UUID?
    let index: Int?
    let store: Store

    init(_ batch: UUID? = nil, _ index: Int? = nil, store: Store = .shared) {
        self.batch = batch
        self.index = index
        self.store = store
    }

    private static let origin: String = {
        let bundle = Bundle.main
        let name = bundle.bundleURL.pathExtension == "appex" ? "分享" : "主App"
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(name) \(version)/\(build)"
    }()

    func note(_ stage: StaticString, _ counts: [String: Int] = [:], error: Error? = nil) {
        var parts = [Self.origin]
        if let batch { parts.append(String(batch.uuidString.prefix(6))) }
        if let index { parts.append("#\(index)") }
        parts.append(stage.description)
        for (key, value) in counts.sorted(by: { $0.key < $1.key }) { parts.append("\(key)=\(value)") }
        if let error { parts.append("错误=" + Self.reason(error)) }
        // Logging failures must never abort a share or change recovery decisions.
        try? store.append(parts.joined(separator: " "))
    }

    static func reason(_ error: Error) -> String {
        if let issue = error as? LivePhotoArchive.Issue {
            switch issue {
            case .missingPair: return "缺少原图或配对视频"
            case .invalidPair: return "实况配对不符"
            case .incompatibleStill: return "静态图格式与原件不符"
            case .differentSource: return "实况配对标识与分享图不同"
            }
        }
        if let issue = error as? FileMannMediaRepresentation.RepresentationError {
            switch issue {
            case .missingMedia: return "媒体不可读"
            case .convertedHEICToJPEG: return "HEIC转为JPEG"
            case .mismatchedHEICData: return "HEIC内容不符"
            }
        }
        if error is CancellationError { return "取消" }
        let allowed = [
            "PHPhotosErrorDomain", "PhotosErrorDomain", "CloudPhotoLibraryErrorDomain",
            "NSItemProviderErrorDomain", "NSCocoaErrorDomain", "NSURLErrorDomain",
            "NSPOSIXErrorDomain", "AVFoundationErrorDomain", "NSOSStatusErrorDomain",
            "CKErrorDomain", "PLPhotosErrorDomain", "com.apple.accounts", "kCFErrorDomainCFNetwork"
        ]
        var chain: [String] = []
        var next: NSError? = error as NSError
        while let err = next, chain.count < 3 {
            let domain = allowed.contains(err.domain) ? err.domain : "其他"
            chain.append("\(domain)(\(err.code))")
            next = err.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain.joined(separator: "→")
    }

    func provider(_ input: NSItemProvider) {
        let types = input.registeredTypeIdentifiers
        note("来源格式", [
            "实况声明": input.hasItemConformingToTypeIdentifier(LivePhotoArchive.identifier) ? 1 : 0,
            "实况包": types.contains(LivePhotoArchive.bundleIdentifier) ? 1 : 0,
            "实况可加载": input.canLoadObject(ofClass: PHLivePhoto.self) ? 1 : 0,
            "HEIC": types.contains(where: FileMannMediaRepresentation.isHEICType) ? 1 : 0,
            "JPEG": types.contains(UTType.jpeg.identifier) ? 1 : 0,
            "通用图": types.contains(UTType.image.identifier) ? 1 : 0,
            "MOV": types.contains(UTType.quickTimeMovie.identifier) ? 1 : 0,
            "通用视频": types.contains(UTType.movie.identifier) || types.contains(UTType.video.identifier) ? 1 : 0
        ])
    }

    func resources(_ files: [PHAssetResource]) {
        var counts: [String: Int] = ["总数": files.count]
        for file in files {
            let key: String
            switch file.type {
            case .photo: key = "原图"
            case .pairedVideo: key = "配对视频"
            case .fullSizePhoto: key = "编辑图"
            case .fullSizePairedVideo: key = "编辑配对视频"
            default: key = "类型\(file.type.rawValue)"
            }
            counts[key, default: 0] += 1
        }
        note("相册资源", counts)
    }

    func permission(_ access: PHAuthorizationStatus) {
        switch access {
        case .authorized: note("相册权限：完全访问")
        case .limited: note("相册权限：有限访问")
        case .denied: note("相册权限：已拒绝")
        case .restricted: note("相册权限：受限制")
        case .notDetermined: note("相册权限：未选择")
        @unknown default: note("相册权限：未知")
        }
    }

    struct Store {
        static let shared: Store = {
            let group = FileMannShareGroup.sharedContainer()
            let base = group ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            return Store(directory: base.appendingPathComponent("FileMann/LiveDiagnostics", isDirectory: true),
                         isShared: group != nil)
        }()

        let directory: URL
        var isShared = false
        var limit = 512 * 1024

        // NSFileCoordinator serializes read/append/truncate with the other process.
        private func access<T>(_ work: (URL) throws -> T) throws -> T {
            var folder = directory
            let fm = FileManager.default
            if !fm.fileExists(atPath: folder.path) {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try? folder.setResourceValues(flags)
            }
            let url = folder.appendingPathComponent("live.log")
            var failure: NSError?
            var result: Result<T, Error>?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &failure) { file in
                result = Result { try work(file) }
            }
            if let result { return try result.get() }
            if let failure { throw failure }
            throw CocoaError(.fileWriteUnknown)
        }

        fileprivate func append(_ text: String) throws {
            try access { url in
                let stamp = Date().ISO8601Format()
                let bytes = Data("\(stamp) \(text)\n".utf8)
                guard bytes.count < limit else { return }
                if !FileManager.default.fileExists(atPath: url.path) {
                    try bytes.write(to: url, options: .atomic)
                    return
                }
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                if try file.seekToEnd() + UInt64(bytes.count) > UInt64(limit) {
                    let previous = try Data(contentsOf: url)
                    var tail = previous.suffix(min(limit * 3 / 4, limit - bytes.count))
                    if let newline = tail.firstIndex(of: 10) {
                        tail = tail[tail.index(after: newline)...]
                    } else { tail = Data() }
                    try (Data(tail) + bytes).write(to: url, options: .atomic)
                } else {
                    try file.write(contentsOf: bytes)
                }
            }
        }

        func lines() throws -> [String] {
            try access { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return [] }
                return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
            }
        }

        func clear() throws {
            try access { url in try Data().write(to: url, options: .atomic) }
        }

        func report(_ lines: [String]) -> String {
            let scope = isShared ? "分享扩展与主 App 共用" : "仅当前进程，未连接共享目录"
            let os = ProcessInfo.processInfo.operatingSystemVersion
            return (["FileMann 实况诊断日志 · iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                     "\(scope) · UTC · 1=是，0=否 · # 为本批次序号",
                     ""] + lines).joined(separator: "\n")
        }
    }
}

extension LiveRecoveryRequest {
    var log: LivePhotoLog { LivePhotoLog(batchID, index) }
}
