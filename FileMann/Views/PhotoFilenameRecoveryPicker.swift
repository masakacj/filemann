import Photos
import PhotosUI
import SwiftUI
import UIKit

/// The user reselects the existing Photos originals solely to recover names.
/// No duplicate files are imported into the archive queue and no Photos
/// original is deleted. PhotoKit requires the user's read authorization.
struct PhotoFilenameRecoveryPicker: UIViewControllerRepresentable {
    let onProgress: (Int, Int) -> Void
    let onFinish: ([PhotoFilenameRecoveryCandidate], Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onProgress: onProgress, onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(
            photoLibrary: PHPhotoLibrary.shared()
        )
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = 0
        config.selection = .ordered
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ controller: PHPickerViewController,
        context: Context
    ) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onProgress: (Int, Int) -> Void
        let onFinish: ([PhotoFilenameRecoveryCandidate], Int) -> Void

        init(
            onProgress: @escaping (Int, Int) -> Void,
            onFinish: @escaping ([PhotoFilenameRecoveryCandidate], Int) -> Void
        ) {
            self.onProgress = onProgress
            self.onFinish = onFinish
        }

        func picker(
            _ picker: PHPickerViewController,
            didFinishPicking results: [PHPickerResult]
        ) {
            picker.dismiss(animated: true)
            Task { @MainActor in
                var matches: [PhotoFilenameRecoveryCandidate] = []
                var unavailable = 0

                for (i, result) in results.enumerated() {
                    onProgress(i + 1, results.count)
                    guard let filename = PhotoAssetFilenameResolver
                        .originalFilename(
                            assetIdentifier: result.assetIdentifier,
                            provider: result.itemProvider
                        ),
                        let identifier = FileMannMediaRepresentation
                            .preferredTypeIdentifier(
                                from: result.itemProvider
                                    .registeredTypeIdentifiers
                            ) else {
                        unavailable += 1
                        continue
                    }
                    do {
                        let fingerprint = try await fingerprint(
                            provider: result.itemProvider,
                            identifier: identifier,
                            originalName: filename
                        )
                        matches.append(PhotoFilenameRecoveryCandidate(
                            originalFilename: filename,
                            byteCount: fingerprint.bytes,
                            sha256: fingerprint.sha256
                        ))
                    } catch {
                        unavailable += 1
                    }
                }
                onFinish(matches, unavailable)
            }
        }

        private struct Fingerprint {
            let bytes: Int64
            let sha256: Data
        }

        private func fingerprint(
            provider: NSItemProvider,
            identifier: String,
            originalName: String
        ) async throws -> Fingerprint {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Fingerprint, Error>) in

                func processFile(_ url: URL) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        _ = try FileMannMediaRepresentation
                            .verifyOriginalRepresentation(
                                at: url,
                                typeIdentifier: identifier,
                                suggestedName: originalName
                            )
                        let info = try url.resourceValues(
                            forKeys: [.fileSizeKey]
                        )
                        guard let size = info.fileSize, size > 0 else {
                            throw WebDAVArchiveError.sourceUnavailable
                        }
                        let hash = try ArchiveSourceFingerprint.sha256(
                            of: url, expectedBytes: Int64(size)
                        )
                        continuation.resume(returning: Fingerprint(
                            bytes: Int64(size), sha256: hash
                        ))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }

                provider.loadInPlaceFileRepresentation(
                    forTypeIdentifier: identifier
                ) { url, _, _ in
                    if let url {
                        processFile(url)
                    } else {
                        provider.loadFileRepresentation(
                            forTypeIdentifier: identifier
                        ) { url, error in
                            guard let url else {
                                continuation.resume(throwing:
                                    error ?? WebDAVArchiveError.sourceUnavailable)
                                return
                            }
                            processFile(url)
                        }
                    }
                }
            }
        }
    }
}
