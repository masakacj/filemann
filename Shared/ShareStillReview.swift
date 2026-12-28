import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A private, file-backed still. Only an explicit decision may publish it
/// to the App Group. Never keep a provider URL or archive a UI thumbnail.
final class ShareStillReview {
    enum Outcome {
        case original(URL)
        case needsApproval(ShareStillReview)
    }

    let selectionIndex: Int
    let batchID: UUID
    let suggestedName: String?
    let isLiveStill: Bool
    private(set) var file: URL?
    private(set) var name: FileMannShareFileNaming.ResolvedShareName?
    private(set) var signature: FileMannMediaRepresentation.FileSignature?
    private(set) var details: String?
    private(set) var capturedAt: Date?
    private(set) var pairingID: UUID?
    private var assetID: String?
    private var byteCount: Int?
    private var captureError: Error?

    private init(index: Int, batchID: UUID, suggestedName: String?, isLive: Bool) {
        selectionIndex = index
        self.batchID = batchID
        self.suggestedName = suggestedName
        isLiveStill = isLive
    }

    deinit { discard() }

    static func receive(
        _ provider: NSItemProvider, index: Int, batchID: UUID,
        inbox: URL, filenameHint: String?, isLive: Bool = false,
        source: LivePhotoArchive.Source? = nil
    ) async throws -> Outcome {
        let candidate = ShareStillReview(
            index: index, batchID: batchID,
            suggestedName: filenameHint ?? provider.suggestedName, isLive: isLive
        )
        do {
            let original: URL
            if isLive {
                original = try await LivePhotoArchive.stage(
                    provider: provider, index: index, batchID: batchID, inbox: inbox, review: candidate,
                    source: source
                )
            } else {
                original = try await FileMannMediaRepresentation.stageProvider(
                    provider, selectionIndex: index, inbox: inbox,
                    batchID: batchID, originalFilenameHint: filenameHint, jpegReview: candidate
                )
            }
            candidate.discard()
            return .original(original)
        } catch {
            try Task.checkCancellation()
            let types = provider.registeredTypeIdentifiers
            if isLive {
                candidate.assetID = source?.assetID
                LivePhotoLog(batchID, index).note("未能成对读取，尝试保留静态图", error: error)
                // Even a sender with no separately advertised movie may have a
                // perfectly readable still. A plain JPEG here still needs consent.
                try await candidate.recoverStill(from: provider, types: types)
            } else if candidate.file == nil,
                      types.contains(where: FileMannMediaRepresentation.isHEICType) {
                try await candidate.recoverStill(from: provider, types: types.filter { $0 == UTType.jpeg.identifier })
            }
            try Task.checkCancellation()
            if candidate.file != nil { return .needsApproval(candidate) }
            throw candidate.captureError ?? error
        }
    }

    private func recoverStill(from provider: NSItemProvider, types: [String]) async throws {
        let families = [
            types.filter(FileMannMediaRepresentation.isHEICType),
            types.filter { $0 == UTType.jpeg.identifier },
            types.filter { $0 == UTType.image.identifier }
        ]
        for family in families where !family.isEmpty && file == nil {
            try Task.checkCancellation()
            _ = try? await FileMannMediaRepresentation.withProviderFile(
                provider, restrictedTo: family
            ) { url, type in
                try FileMannMediaRepresentation.coordinatedRead(at: url) { source in
                    self.capture(source, sourceName: url.lastPathComponent)
                    guard self.file != nil else {
                        throw FileMannMediaRepresentation.RepresentationError.missingMedia
                    }
                    if self.signature == .jpeg && FileMannMediaRepresentation.isHEICType(type) {
                        // Hold on to the JPEG during the in-place/copy retries.
                        throw FileMannMediaRepresentation.RepresentationError.convertedHEICToJPEG
                    }
                }
            }
        }
    }

    // All reads are serial. Prefer a later genuine HEIC over an earlier JPEG.
    func capture(_ source: URL, sourceName: String) {
        guard signature != .heic else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            let values = try source.resourceValues(forKeys: [
                .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey
            ])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size > 0 else { return }
            let kind = try FileMannMediaRepresentation.fileSignature(at: source)
            guard (kind == .jpeg && file == nil) || (kind == .heic && isLiveStill) else { return }
            try fm.copyItem(at: source, to: tmp)
            guard try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize == size,
                  let input = CGImageSourceCreateWithURL(tmp as CFURL, nil),
                  let type = CGImageSourceGetType(input) as String?,
                  kind == .jpeg ? type == UTType.jpeg.identifier : FileMannMediaRepresentation.isHEICType(type),
                  Self.thumbnail(input, maxPixels: 160) != nil else {
                throw FileMannMediaRepresentation.RepresentationError.missingMedia
            }
            let resolved = kind == .jpeg
                ? FileMannShareFileNaming.compatibilityJPEGName(
                    suggestedName: suggestedName, sourceName: sourceName
                )
                : FileMannShareFileNaming.resolveStagedName(
                    suggestedName: suggestedName, sourceFilename: sourceName,
                    typeIdentifier: type, signature: kind
                )
            discard()
            name = resolved
            byteCount = size
            file = tmp
            signature = kind
            details = imageDetails(input)
        } catch {
            try? fm.removeItem(at: tmp)
            captureError = error
        }
    }

    private func imageDetails(_ input: CGImageSource) -> String? {
        capturedAt = nil
        guard let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [String: Any] else { return nil }
        if isLiveStill { pairingID = Self.pairingIdentifier(properties) }
        var parts = [String]()
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
        if let date = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String,
           !date.isEmpty {
            parts.append(String(date.prefix(19)))
            if isLiveStill { capturedAt = Self.captureDate(exif) }
        }
        if let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
           let height = properties[kCGImagePropertyPixelHeight as String] as? Int {
            parts.append("\(width) × \(height)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func pairingIdentifier(_ properties: [String: Any]) -> UUID? {
        let maker = properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]
        guard let value = maker?["17"] as? String else { return nil }
        return UUID(uuidString: value)
    }

    static func pairingIdentifier(in source: CGImageSource?) -> UUID? {
        guard let source,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return nil }
        return pairingIdentifier(properties)
    }

    static func pairingIdentifier(at file: URL) -> UUID? {
        pairingIdentifier(in: CGImageSourceCreateWithURL(file as CFURL, nil))
    }

    private static func captureDate(_ exif: [String: Any]?) -> Date? {
        guard let date = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        let offset = exif?["OffsetTimeOriginal"] as? String ?? ""
        parser.dateFormat = offset.isEmpty ? "yyyy:MM:dd HH:mm:ss" : "yyyy:MM:dd HH:mm:ssXXXXX"
        return parser.date(from: String(date.prefix(19)) + offset)
    }

    /// For copies staged before 1.3.6. Read tags only during a requested match.
    static func captureDate(at file: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        else { return nil }
        return captureDate(properties[kCGImagePropertyExifDictionary as String] as? [String: Any])
    }

    static func preview(at file: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return thumbnail(source, maxPixels: maxPixels)
    }

    static func thumbnail(_ source: CGImageSource, maxPixels: Int) -> CGImage? {
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        let width = info?[kCGImagePropertyPixelWidth as String] as? Int ?? maxPixels
        let height = info?[kCGImagePropertyPixelHeight as String] as? Int ?? maxPixels
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixels, max(width, height)),
            kCGImageSourceShouldCache: false
        ]
        guard CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    /// Failed publications retain their private files for retry.
    func approve(in inbox: URL) async throws -> URL {
        try Task.checkCancellation()
        guard let file, let byteCount, let signature,
              try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == byteCount else {
            throw FileMannMediaRepresentation.RepresentationError.missingMedia
        }
        let staged = try FileMannShareFileNaming.publishApprovedStill(
            from: file, name: name, signature: signature, isLiveStill: isLiveStill,
            selectionIndex: selectionIndex, batchID: batchID,
            locator: isLiveStill ? LiveStillLocator(assetID: assetID, capturedAt: capturedAt,
                                                    pairingID: pairingID) : nil, in: inbox
        )
        discard()
        return staged
    }

    func discard() {
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
    }
}
