import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The App Group staging name is private. The NAS name must be the exact
/// filename provided by Photos / Files, except a collision suffix.
/// Never synthesize a name, transliterate Unicode, replace punctuation,
/// truncate the stem, or change an extension's spelling/case.
enum FileMannShareFileNaming {
    enum NameError: LocalizedError {
        case originalFilenameUnavailable
        case invalidOriginalFilename

        var errorDescription: String? {
            switch self {
            case .originalFilenameUnavailable:
                return "分享来源未提供可靠的原文件名，已停止导入。不会改成 shared-media、VID 或随机名称；请从“文件”App 选择保留原名的文件，或换一种提供原名的分享方式。"
            case .invalidOriginalFilename:
                return "分享来源文件名无法原样用于存储（包含路径分隔符或无效字符），已停止导入，不会擅自改名。"
            }
        }
    }

    /// typeIdentifier is intentionally not used to append a guessed
    /// extension. If only an extensionless name is available, the original
    /// full filename is unknown.
    static func preferredName(
        suggestedName: String?,
        sourceFilename: String?,
        typeIdentifier: String
    ) throws -> String {
        let suggested = try validatedOriginal(suggestedName)
        let source = try validatedOriginal(sourceFilename)

        if let suggested {
            if (suggested as NSString).pathExtension.isEmpty {
                if let source,
                   (source as NSString).deletingPathExtension == suggested,
                   !(source as NSString).pathExtension.isEmpty {
                    return source
                }
                throw NameError.originalFilenameUnavailable
            }
            return suggested
        }
        if let source, !(source as NSString).pathExtension.isEmpty {
            return source
        }
        throw NameError.originalFilenameUnavailable
    }

    /// An NSExtensionItem title refers to a file only when the sender
    /// supplied a single attachment and the title resembles a complete
    /// media filename. Captions such as "3 Photos" are never treated as
    /// original filenames.
    static func filenameHintFromShareTitle(_ title: String?) -> String? {
        guard let title,
              title.count <= 255,
              !title.contains("\n"),
              let value = try? validatedOriginal(title) else { return nil }
        let ext = (value as NSString).pathExtension.lowercased()
        return [
            "heic", "heif", "jpg", "jpeg",
            "png", "mov", "mp4", "m4v"
        ].contains(ext) ? value : nil
    }

    /// Disallow synthetic fallback names produced by older releases.
    /// Existing completed uploads remain untouched; pending shares without
    /// a known original must be renamed by the user or reimported.
    static func isReliableOriginalFilename(_ value: String) -> Bool {
        (try? validatedOriginal(value)) != nil &&
            !(value as NSString).pathExtension.isEmpty
    }

    private static func validatedOriginal(_ value: String?) throws -> String? {
        guard let value else { return nil }
        if value.isEmpty ||
            value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            value == "." || value == ".." {
            return nil
        }
        guard !value.contains("/"), !value.contains("\\"),
              !value.contains("\0") else {
            throw NameError.invalidOriginalFilename
        }

        let stem = (value as NSString).deletingPathExtension.lowercased()
        let generic: Set<String> = [
            "shared-media", "shared_media", "sharedmedia",
            "image", "video", "movie", "file", "media",
            "fullsizeoutput", "fullsizerender", "tmp", "temporary",
            "temporary-file", "temp", "untitled"
        ]
        if generic.contains(stem) || UUID(uuidString: stem) != nil {
            return nil
        }
        // Earlier FileMann versions generated names without having obtained
        // an original filename. Do not regard these as original names.
        if stem.range(
            of: #"^(vid|img)_[0-9]{8}_[0-9]{6}_[0-9a-f]{8}$"#,
            options: .regularExpression
        ) != nil {
            return nil
        }
        return value
    }

    /// Preserve the source filename byte-for-byte except an explicit numeric
    /// suffix before the original extension. Used only when names collide,
    /// and never for otherwise unique media files.
    static func addingDuplicateSuffix(
        to original: String,
        number: Int
    ) -> String {
        precondition(number >= 2)
        let extensionName = (original as NSString).pathExtension
        guard !extensionName.isEmpty else {
            return original + " (\(number))"
        }
        let stem = (original as NSString).deletingPathExtension
        return stem + " (\(number))." + extensionName
    }

    /// Local-only metadata for Photos shares, never sent to the NAS.
    /// Position refers to the original selection order, so an unresolved
    /// item can be identified even when iOS supplies "shared-media.mp4".
    struct StagedMetadata: Codable, Equatable {
        let selectionIndex: Int
        let needsFilenameDecision: Bool
        // Optional to keep sidecars from earlier versions readable.
        let inferredExtension: Bool?
        var batchID: UUID? = nil
        var byteCount: Int64? = nil
        var originalName: String? = nil
        var isCompatibilityJPEG: Bool? = nil
        var isLiveStillOnly: Bool? = nil
        var liveLocator: LiveStillLocator? = nil
        var livePart: LivePhotoPart? = nil
    }

    /// iOS Photos sometimes passes `IMG_0123` with no extension despite
    /// retaining the complete name in PHAssetResource. An exact basename
    /// plus a positively known media representation can restore a usable
    /// name without guessing the item identity or converting its contents.
    struct ResolvedShareName: Equatable {
        let value: String
        let inferredExtension: Bool
    }

    private static func inferredExtension(
        typeIdentifier: String,
        signature: FileMannMediaRepresentation.FileSignature
    ) -> String? {
        switch signature {
        case .heic: return "HEIC"
        case .jpeg: return "JPG"
        case .png: return "PNG"
        case .other:
            switch typeIdentifier {
            case UTType.quickTimeMovie.identifier:
                return "MOV"
            case UTType.mpeg4Movie.identifier:
                return "MP4"
            default:
                // Generic public.movie does not tell MOV from MP4.
                return nil
            }
        }
    }

    private static func hasMatchingFormat(
        _ name: String,
        typeIdentifier: String,
        signature: FileMannMediaRepresentation.FileSignature
    ) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        switch signature {
        case .heic: return ext == "heic" || ext == "heif"
        case .jpeg: return ext == "jpg" || ext == "jpeg"
        case .png: return ext == "png"
        case .other:
            guard let type = UTType(typeIdentifier),
                  type.conforms(to: .movie) ||
                    type.conforms(to: .video) else {
                return false
            }
            let expected = inferredExtension(
                typeIdentifier: typeIdentifier,
                signature: signature
            )?.lowercased()
            if let expected { return ext == expected }
            // Generic public.movie identifies a video but not a
            // container extension. Trust an already supplied complete
            // MOV/MP4/M4V filename; just do not infer a missing suffix.
            return ["mov", "mp4", "m4v"].contains(ext)
        }
    }

    /// Accept a *file* name from ImageIO only when a file itself has
    /// embedded it. EXIF capture dates and image captions are not names.
    private static func embeddedDocumentFilename(
        at url: URL,
        signature: FileMannMediaRepresentation.FileSignature
    ) -> String? {
        guard signature != .other,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(
                  source, 0, nil
              ) as? [String: Any],
              let tiff = properties[
                  kCGImagePropertyTIFFDictionary as String
              ] as? [String: Any] else {
            return nil
        }
        return tiff[kCGImagePropertyTIFFDocumentName as String] as? String
    }

    static func resolveStagedName(
        suggestedName: String?,
        sourceFilename: String?,
        typeIdentifier: String,
        signature: FileMannMediaRepresentation.FileSignature,
        embeddedFilename: String? = nil
    ) -> ResolvedShareName? {
        // A true file URL with the same format is the strongest evidence
        // when the suggested display name denotes a converted variant.
        let source = try? validatedOriginal(sourceFilename)
        let suggested = try? validatedOriginal(suggestedName)
        let embedded = try? validatedOriginal(embeddedFilename)

        if let source,
           hasMatchingFormat(
               source, typeIdentifier: typeIdentifier, signature: signature
           ),
           // A real source filename wins only when the provider name has
           // a different format. Otherwise Photos' suggested name is
           // typically closer to the original displayed filename.
           suggested == nil || (suggested != nil &&
               !hasMatchingFormat(
                   suggested!, typeIdentifier: typeIdentifier,
                   signature: signature
               )) {
            return ResolvedShareName(
                value: source, inferredExtension: false
            )
        }

        for candidate in [suggested, source, embedded] {
            if let candidate,
               hasMatchingFormat(
                   candidate, typeIdentifier: typeIdentifier,
                   signature: signature
               ) {
                return ResolvedShareName(
                    value: candidate, inferredExtension: false
                )
            }
        }

        guard let ext = inferredExtension(
            typeIdentifier: typeIdentifier, signature: signature
        ) else { return nil }

        // A credible extensionless basename can be recovered even if the
        // URLSession source was renamed to a UUID-like temporary filename.
        // If a provider suggested a JPG for actual HEIC bytes, retain
        // only its non-generic stem, not the wrong extension.
        for candidate in [suggested, embedded, source] {
            guard let candidate else { continue }
            let suffix = (candidate as NSString).pathExtension
            // Only use a known original basename, not an unrelated file
            // type or a title that happens to contain a dot.
            guard suffix.isEmpty || [
                "heic", "heif", "jpg", "jpeg", "png",
                "mov", "mp4", "m4v"
            ].contains(suffix.lowercased()) else { continue }
            let stem = suffix.isEmpty
                ? candidate : (candidate as NSString).deletingPathExtension
            guard let validStem = try? validatedOriginal(stem),
                  !validStem.isEmpty else { continue }
            return ResolvedShareName(
                value: validStem + "." + ext,
                inferredExtension: true
            )
        }
        return nil
    }


    static func metadataURL(for stagedFile: URL) -> URL {
        stagedFile.appendingPathExtension("filemann-share.json")
    }

    static func readMetadata(for stagedFile: URL) -> StagedMetadata? {
        guard let data = try? Data(
            contentsOf: metadataURL(for: stagedFile)
        ) else { return nil }
        return try? JSONDecoder().decode(StagedMetadata.self, from: data)
    }

    static func isGeneratedPlaceholderName(_ name: String) -> Bool {
        name.range(
            of: #"^FileMann-待命名-[0-9a-f]{12}\.[a-z0-9]+$"#,
            options: [.caseInsensitive, .regularExpression]
        ) != nil
    }

    /// Stage every readable image/video, including ones with no trustworthy
    /// original filename. Its unique name is a *temporary local label*;
    /// the main app requires an explicit rename or placeholder approval
    /// before scheduling a NAS upload.
    static func stageForQueue(
        sourceURL: URL,
        suggestedName: String?,
        typeIdentifier: String,
        selectionIndex: Int,
        batchID: UUID? = nil,
        jpegReview: ShareStillReview? = nil,
        livePart: LivePhotoPart? = nil,
        in inbox: URL
    ) throws -> URL {
        return try FileMannMediaRepresentation.coordinatedRead(at: sourceURL) { coordinated in
            // Signature detection, metadata inspection and staging share
            // the provider's single coordinated read window.
            let signature: FileMannMediaRepresentation.FileSignature
            do {
                signature = try FileMannMediaRepresentation.verifyOriginalRepresentation(
                    at: coordinated, typeIdentifier: typeIdentifier,
                    suggestedName: suggestedName ?? sourceURL.lastPathComponent
                )
            } catch FileMannMediaRepresentation.RepresentationError.convertedHEICToJPEG {
                // The provider can revoke this URL as soon as its callback returns.
                // Retain a private preview candidate, then continue original retries.
                jpegReview?.capture(coordinated, sourceName: sourceURL.lastPathComponent)
                throw FileMannMediaRepresentation.RepresentationError.convertedHEICToJPEG
            }
            let resolved = resolveStagedName(
                suggestedName: suggestedName,
                sourceFilename: sourceURL.lastPathComponent,
                typeIdentifier: typeIdentifier,
                signature: signature,
                embeddedFilename: embeddedDocumentFilename(at: coordinated, signature: signature)
            )
            let filename = resolved?.value ?? temporaryPlaceholder(
                for: typeIdentifier, actualFormat: signature
            )
            return try copyCoordinatedFile(
                sourceURL: coordinated, filename: filename, in: inbox,
                metadata: StagedMetadata(
                    selectionIndex: selectionIndex,
                    needsFilenameDecision: resolved == nil,
                    inferredExtension: resolved?.inferredExtension,
                    batchID: batchID, livePart: livePart
                )
            )
        }
    }

    /// A JPEG representation can be returned under an unrelated temporary
    /// .jpeg name, or with ".jpeg" appended to the original ".HEIC" name.
    /// Prefer the sender's reliable HEIC stem for the explicit copy.
    static func compatibilityJPEGName(
        suggestedName: String?, sourceName: String
    ) -> ResolvedShareName? {
        if let original = try? validatedOriginal(suggestedName),
           ["heic", "heif"].contains((original as NSString).pathExtension.lowercased()) {
            let stem = (original as NSString).deletingPathExtension
            return ResolvedShareName(value: stem + ".JPG", inferredExtension: true)
        }
        return resolveStagedName(
            suggestedName: suggestedName, sourceFilename: sourceName,
            typeIdentifier: UTType.jpeg.identifier, signature: .jpeg
        )
    }

    static func publishApprovedStill(
        from source: URL, name: ResolvedShareName?,
        signature: FileMannMediaRepresentation.FileSignature, isLiveStill: Bool,
        selectionIndex: Int, batchID: UUID, locator: LiveStillLocator? = nil, in inbox: URL
    ) throws -> URL {
        guard signature == .jpeg || (isLiveStill && signature == .heic),
              try FileMannMediaRepresentation.fileSignature(at: source) == signature else {
            throw FileMannMediaRepresentation.RepresentationError.missingMedia
        }
        let type = signature == .heic ? UTType.heic.identifier : UTType.jpeg.identifier
        let filename = name?.value ?? temporaryPlaceholder(for: type, actualFormat: signature)
        guard hasMatchingFormat(filename, typeIdentifier: type, signature: signature) else {
            throw NameError.invalidOriginalFilename
        }
        return try copyCoordinatedFile(
            sourceURL: source, filename: filename, in: inbox,
            metadata: StagedMetadata(
                selectionIndex: selectionIndex, needsFilenameDecision: name == nil,
                inferredExtension: name?.inferredExtension, batchID: batchID,
                isCompatibilityJPEG: signature == .jpeg ? true : nil,
                isLiveStillOnly: isLiveStill ? true : nil,
                liveLocator: isLiveStill ? locator : nil
            )
        )
    }

    /// Generated only for local staging. Never silently accepted as the
    /// original filename; collision handling for the approved final name
    /// remains in ArchiveViewModel.
    private static func temporaryPlaceholder(
        for typeIdentifier: String,
        actualFormat: FileMannMediaRepresentation.FileSignature = .other
    ) -> String {
        let type = UTType(typeIdentifier)
        let fileExtension: String
        switch actualFormat {
        case .heic: fileExtension = "heic"
        case .jpeg: fileExtension = "jpg"
        case .png: fileExtension = "png"
        case .other:
            fileExtension = type?.preferredFilenameExtension ??
                (type?.conforms(to: .movie) == true ? "mov" : "jpg")
        }
        let marker = String(
            UUID().uuidString.replacingOccurrences(
                of: "-", with: ""
            ).prefix(12)
        )
        return "FileMann-待命名-\(marker).\(fileExtension)"
    }

    static func discardStagedFile(_ url: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
        let metadata = metadataURL(for: url)
        if manager.fileExists(atPath: metadata.path) {
            try manager.removeItem(at: metadata)
        }
    }

    /// The UUID prefix is used only inside the staging inbox to allow two
    /// photos with the same filename to coexist. It is removed at import.
    static func stage(
        sourceURL: URL,
        suggestedName: String?,
        typeIdentifier: String,
        in inbox: URL
    ) throws -> URL {
        let filename = try preferredName(
            suggestedName: suggestedName,
            sourceFilename: sourceURL.lastPathComponent,
            typeIdentifier: typeIdentifier
        )
        return try FileMannMediaRepresentation.coordinatedRead(at: sourceURL) { coordinated in
            try copyCoordinatedFile(sourceURL: coordinated, filename: filename, in: inbox)
        }
    }

    /// Publish the visible media file last. A scan racing with a copy can
    /// never bookmark a partial file or see a new file without its sidecar.
    private static func copyCoordinatedFile(
        sourceURL: URL, filename: String, in inbox: URL,
        metadata: StagedMetadata? = nil
    ) throws -> URL {
        let info = try sourceURL.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey
        ])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size > 0 else {
            throw FileMannMediaRepresentation.RepresentationError.missingMedia
        }
        let id = UUID().uuidString.lowercased()
        let pending = inbox.appendingPathComponent("." + id + ".partial")
        var destination = inbox.appendingPathComponent(id + "__" + filename)
        var sidecar = metadata
        if sidecar != nil, metadataURL(for: destination).lastPathComponent.utf8.count > 255 {
            // Only the private staging path may be shortened.
            sidecar?.originalName = filename
            destination = inbox.appendingPathComponent(id + "__media")
                .appendingPathExtension((filename as NSString).pathExtension)
        }
        let files = FileManager.default
        do {
            // A provider may rewrite its temporary file for the next item.
            // A hard link would change every earlier selection as well.
            try files.copyItem(at: sourceURL, to: pending)
            guard try pending.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
                throw FileMannMediaRepresentation.RepresentationError.missingMedia
            }
            if var sidecar {
                sidecar.byteCount = Int64(size)
                try JSONEncoder().encode(sidecar).write(
                    to: metadataURL(for: destination), options: .atomic
                )
            }
            try files.moveItem(at: pending, to: destination)
            return destination
        } catch {
            try? files.removeItem(at: pending)
            try? files.removeItem(at: metadataURL(for: destination))
            throw error
        }
    }
}
