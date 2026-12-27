import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Selects the highest-fidelity representation actually advertised by an
/// NSItemProvider. The Photos share sheet can advertise both HEIC and JPEG;
/// requesting a generic image or the JPEG representation silently transcodes.
/// A provider advertising only JPEG cannot be forced to yield HEIC.
enum FileMannMediaRepresentation {
    enum RepresentationError: LocalizedError {
        case missingMedia
        case convertedHEICToJPEG
        case mismatchedHEICData

        var errorDescription: String? {
            switch self {
            case .missingMedia:
                return "分享来源没有提供可读取的照片或视频文件"
            case .convertedHEICToJPEG:
                return "iOS 返回 JPEG 而不是 HEIC 原件。请在“照片 → 分享 → 选项 → 格式”选择“当前”，或在 FileMann“传输”页使用原格式相册导入；若仍只有 JPEG，可先在照片中导出未修改原件到“文件”后再添加。不会将 JPEG 假装成 HEIC 上传。"
            case .mismatchedHEICData:
                return "收到的文件类型与 HEIC 声明不一致，已阻止错误格式的归档"
            }
        }
    }

    enum FileSignature: Equatable {
        case heic
        case jpeg
        case png
        case other
    }

    static func preferredTypeIdentifier(
        from registered: [String]
    ) -> String? {
        let isLive = registered.contains(LivePhotoArchive.identifier)
        let supported = registered.filter { identifier in
            guard let type = UTType(identifier) else { return false }
            if isLive {
                // Neither the Live Photo container nor its paired movie is a still.
                return identifier != LivePhotoArchive.identifier && type.conforms(to: .image)
            }
            return type.conforms(to: .image) ||
                type.conforms(to: .movie) ||
                type.conforms(to: .video)
        }
        // Explicitly prefer high-efficiency originals over compatibility
        // JPEG, irrespective of the provider's ordering.
        if let heic = supported.first(where: {
            $0 == UTType.heic.identifier ||
                $0 == UTType.heif.identifier
        }) {
            return heic
        }
        return supported.first(where: { identifier in
            guard let t = UTType(identifier) else { return false }
            return t != .image && t != .movie && t != .video
        }) ?? supported.first
    }

    // HEIF is ISO BMFF: a major brand and zero or more compatible
    // brands. A generic container brand alone does not identify HEVC.
    private static let hevcImageBrands: Set<String> = [
        "heic", "heix", "hevc", "hevx", "heim", "heis",
        "hevm", "hevs", "heif"
    ]
    private static let headerBudget = 64 * 1024

    private static func unsigned32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        bytes[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func fileTypeBrands(_ header: Data) -> Set<String> {
        let bytes = Array(header.prefix(headerBudget))
        var offset = 0
        while bytes.count - offset >= 8 {
            let size = UInt64(unsigned32(bytes, at: offset))
            let kind = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            var boxHeader = 8
            var length = size
            if size == 1 {
                guard bytes.count - offset >= 16 else { return [] }
                boxHeader = 16
                length = (UInt64(unsigned32(bytes, at: offset + 8)) << 32) |
                    UInt64(unsigned32(bytes, at: offset + 12))
            }
            guard length >= UInt64(boxHeader),
                  length <= UInt64(bytes.count - offset) else { return [] }
            let end = offset + Int(length)
            if kind == "ftyp" {
                let start = offset + boxHeader
                guard end - start >= 8, (end - start - 8) % 4 == 0 else { return [] }
                var brands: Set<String> = [
                    String(decoding: bytes[start..<(start + 4)], as: UTF8.self)
                ]
                var cursor = start + 8 // skip minor version
                while cursor < end {
                    brands.insert(String(decoding: bytes[cursor..<(cursor + 4)], as: UTF8.self))
                    cursor += 4
                }
                return brands
            }
            // Some valid containers have a small padding box before ftyp.
            guard ["free", "skip", "wide"].contains(kind) else { return [] }
            offset = end
        }
        return []
    }

    static func fileSignature(at url: URL) throws -> FileSignature {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: headerBudget) ?? Data()
        let result = signature(of: header)
        if result != .other { return result }
        // Generic mif1/msf1 can represent non-HEVC images (e.g. AVIF).
        // Use ImageIO's actual identified type, not the filename or UTI
        // advertised by Photos, for a structural-only HEIF container.
        let brands = fileTypeBrands(header)
        guard !brands.isEmpty,
              brands.isDisjoint(with: ["avif", "avis"]),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let detected = CGImageSourceGetType(source) as String? else {
            return .other
        }
        return isHEICType(detected) ? .heic : .other
    }

    static func signature(of header: Data) -> FileSignature {
        let prefix = Array(header.prefix(8))
        if prefix.count >= 3, Array(prefix.prefix(3)) == [0xFF, 0xD8, 0xFF] {
            return .jpeg
        }
        if prefix == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            return .png
        }
        let brands = fileTypeBrands(header)
        if !brands.isDisjoint(with: hevcImageBrands),
           brands.isDisjoint(with: ["avif", "avis"]) {
            return .heic
        }
        return .other
    }

    static func isHEICType(_ identifier: String) -> Bool {
        identifier == UTType.heic.identifier || identifier == UTType.heif.identifier
    }

    /// Hold the provider's read coordination for signature, metadata,
    /// byte hashing and the actual copy. Never use its callback URL later.
    static func coordinatedRead<T>(at url: URL, _ read: (URL) throws -> T) throws -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: url, options: [], error: &coordinationError
        ) { coordinated in
            result = Result { try read(coordinated) }
        }
        if let result { return try result.get() }
        if let coordinationError { throw coordinationError }
        throw RepresentationError.missingMedia
    }

    static func verifyOriginalRepresentation(
        at url: URL,
        typeIdentifier: String,
        suggestedName: String?
    ) throws -> FileSignature {
        let signature = try fileSignature(at: url)
        let type = UTType(typeIdentifier)
        let heicRequested = isHEICType(typeIdentifier)
        let claimedHEIC = [url.lastPathComponent, suggestedName ?? ""]
            .contains { name in
                let ext = (name as NSString).pathExtension.lowercased()
                return ext == "heic" || ext == "heif"
            }

        if signature == .jpeg && (heicRequested || claimedHEIC) {
            throw RepresentationError.convertedHEICToJPEG
        }
        if (heicRequested || (claimedHEIC && type?.conforms(to: .image) == true)) && signature != .heic {
            throw RepresentationError.mismatchedHEICData
        }
        return signature
    }

    /// In-place and copied representations can behave differently for
    /// Photos/iCloud. Retry only the requested original-format family:
    /// no JPEG downgrade when the preferred representation is HEIC.
    static func candidateTypeIdentifiers(from registered: [String]) -> [String] {
        guard let first = preferredTypeIdentifier(from: registered) else { return [] }
        guard isHEICType(first) else { return [first] }
        var result = [first]
        for id in registered where isHEICType(id) && !result.contains(id) {
            result.append(id)
        }
        return result
    }

    static func tryOriginalRepresentations<T>(
        registered: [String],
        load: (String, Bool) async throws -> T
    ) async throws -> T {
        var lastError: Error = RepresentationError.missingMedia
        var formatError: RepresentationError?
        for identifier in candidateTypeIdentifiers(from: registered) {
            for inPlace in [true, false] {
                try Task.checkCancellation()
                do { return try await load(identifier, inPlace) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    lastError = error
                    if let format = error as? RepresentationError {
                        switch format {
                        case .convertedHEICToJPEG: formatError = format
                        case .mismatchedHEICData:
                            if formatError == nil { formatError = format }
                        case .missingMedia: break
                        }
                    }
                }
            }
        }
        // A concrete format mismatch is more informative than a later
        // provider's generic "no file" error.
        if let formatError { throw formatError }
        throw lastError
    }

    static func withProviderFile<T>(
        _ provider: NSItemProvider,
        restrictedTo types: [String]? = nil,
        process: @escaping (URL, String) throws -> T
    ) async throws -> T {
        try await tryOriginalRepresentations(
            registered: types ?? provider.registeredTypeIdentifiers
        ) { identifier, inPlace in
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<T, Error>) in
                func receive(_ url: URL?, _ error: Error?) {
                    guard let url else {
                        continuation.resume(throwing: error ?? RepresentationError.missingMedia)
                        return
                    }
                    // The work must finish before the provider callback returns.
                    continuation.resume(with: Result {
                        try process(url, identifier)
                    })
                }
                if inPlace {
                    provider.loadInPlaceFileRepresentation(forTypeIdentifier: identifier) {
                        url, _, error in receive(url, error)
                    }
                } else {
                    provider.loadFileRepresentation(forTypeIdentifier: identifier) {
                        url, error in receive(url, error)
                    }
                }
            }
        }
    }

    static func stageProvider(
        _ provider: NSItemProvider,
        selectionIndex: Int,
        inbox: URL,
        batchID: UUID? = nil,
        originalFilenameHint: String? = nil,
        jpegReview: ShareStillReview? = nil
    ) async throws -> URL {
        let name = originalFilenameHint ?? provider.suggestedName
        return try await withProviderFile(provider) { url, identifier in
            try FileMannShareFileNaming.stageForQueue(
                sourceURL: url, suggestedName: name,
                typeIdentifier: identifier, selectionIndex: selectionIndex,
                batchID: batchID, jpegReview: jpegReview, in: inbox
            )
        }
    }
}
