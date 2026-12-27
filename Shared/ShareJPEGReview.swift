import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One selection, owned by the share extension. Only the decision to keep
/// a copy may publish its bytes to the App Group. Never retain a provider URL.
final class ShareJPEGReview {
    enum Outcome {
        case original(URL)
        case needsApproval(ShareJPEGReview)
    }

    let selectionIndex: Int
    let batchID: UUID
    let suggestedName: String?
    private(set) var file: URL?
    private(set) var name: FileMannShareFileNaming.ResolvedShareName?
    private var byteCount: Int?
    private var captureError: Error?

    private init(index: Int, batchID: UUID, suggestedName: String?) {
        self.selectionIndex = index
        self.batchID = batchID
        self.suggestedName = suggestedName
    }

    deinit { discard() }

    static func receive(
        _ provider: NSItemProvider, index: Int, batchID: UUID,
        inbox: URL, filenameHint: String?
    ) async throws -> Outcome {
        let candidate = ShareJPEGReview(
            index: index, batchID: batchID, suggestedName: filenameHint ?? provider.suggestedName
        )
        do {
            let original = try await FileMannMediaRepresentation.stageProvider(
                provider, selectionIndex: index, inbox: inbox,
                batchID: batchID, originalFilenameHint: filenameHint, jpegReview: candidate
            )
            candidate.discard()
            return .original(original)
        } catch {
            try Task.checkCancellation()
            // Some senders supply no readable HEIC URL but advertise an
            // independent JPEG. Only request it after all original attempts.
            let types = provider.registeredTypeIdentifiers
            if candidate.file == nil,
               types.contains(where: FileMannMediaRepresentation.isHEICType),
               types.contains(UTType.jpeg.identifier) {
                try? await FileMannMediaRepresentation.withProviderFile(
                    provider, restrictedTo: [UTType.jpeg.identifier]
                ) { url, _ in
                    try FileMannMediaRepresentation.coordinatedRead(at: url) { source in
                        candidate.capture(source, sourceName: url.lastPathComponent)
                        if candidate.file == nil {
                            throw FileMannMediaRepresentation.RepresentationError.missingMedia
                        }
                    }
                }
                try Task.checkCancellation()
            }
            if candidate.file != nil { return .needsApproval(candidate) }
            throw candidate.captureError ?? error
        }
    }

    // The provider retries run serially. Keep only the first decodable
    // JPEG and never copy the lower-resolution UI preview into the queue.
    func capture(_ source: URL, sourceName: String) {
        guard file == nil else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".jpg")
        do {
            let values = try source.resourceValues(forKeys: [
                .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey
            ])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size > 0,
                  try FileMannMediaRepresentation.fileSignature(at: source) == .jpeg else { return }
            try FileManager.default.copyItem(at: source, to: tmp)
            guard try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize == size,
                  Self.preview(at: tmp, maxPixels: 160) != nil else {
                throw FileMannMediaRepresentation.RepresentationError.missingMedia
            }
            name = FileMannShareFileNaming.compatibilityJPEGName(
                suggestedName: suggestedName, sourceName: sourceName
            )
            byteCount = size
            file = tmp
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            captureError = error
        }
    }

    static func preview(at file: URL, maxPixels: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    /// Called serially by the batch confirmation button. Failed publications
    /// retain their private files for retry, successes cannot be repeated.
    func approve(in inbox: URL) async throws -> URL {
        try Task.checkCancellation()
        guard let file, let byteCount,
              try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == byteCount else {
            throw FileMannMediaRepresentation.RepresentationError.missingMedia
        }
        let staged = try FileMannShareFileNaming.publishApprovedJPEG(
            from: file, name: name, selectionIndex: selectionIndex, batchID: batchID, in: inbox
        )
        discard()
        return staged
    }

    func discard() {
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
    }
}
