import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Separate from the iOS Photos share-sheet extension. PHPicker's .current
/// preference asks Photos for the existing HEIC/HEIF representation instead
/// of automatically generating a compatibility JPEG. No full photo library
/// authorization is required to choose individual assets.
struct OriginalPhotosPicker: UIViewControllerRepresentable {
    let liveOnly: Bool
    let onProgress: (Int, Int) -> Void
    let onBatchStaged: () -> Void
    let onFinish: (Int, Int, [String]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            liveOnly: liveOnly,
            onProgress: onProgress,
            onBatchStaged: onBatchStaged,
            onFinish: onFinish
        )
    }

    func makeUIViewController(
        context: Context
    ) -> PHPickerViewController {
        var config = PHPickerConfiguration(
            photoLibrary: PHPhotoLibrary.shared()
        )
        config.filter = liveOnly ? .livePhotos : .any(of: [.images, .videos])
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
        let liveOnly: Bool
        let onProgress: (Int, Int) -> Void
        let onBatchStaged: () -> Void
        let onFinish: (Int, Int, [String]) -> Void

        init(
            liveOnly: Bool,
            onProgress: @escaping (Int, Int) -> Void,
            onBatchStaged: @escaping () -> Void,
            onFinish: @escaping (Int, Int, [String]) -> Void
        ) {
            self.liveOnly = liveOnly
            self.onProgress = onProgress
            self.onBatchStaged = onBatchStaged
            self.onFinish = onFinish
        }

        private func originalFilenameIfAccessible(
            for result: PHPickerResult
        ) -> String? {
            PhotoAssetFilenameResolver.originalFilename(
                assetIdentifier: result.assetIdentifier,
                provider: result.itemProvider
            )
        }

        func picker(
            _ picker: PHPickerViewController,
            didFinishPicking results: [PHPickerResult]
        ) {
            // The providers remain retained by this task after dismissing.
            // Never request a UIImage, which decodes/re-encodes HEIC as JPEG.
            picker.dismiss(animated: true)
            guard !results.isEmpty else { return }
            if liveOnly {
                LivePhotoLog().note("从相册导入实况原件", ["选择": results.count])
                LivePhotoLog().permission(PHPhotoLibrary.authorizationStatus(for: .readWrite))
            }

            Task { @MainActor in
                var imported = 0
                var failed = 0
                var failures: [String] = []
                do {
                    let inbox = try FileMannShareGroup.incomingDirectory()
                    for (index, result) in results.enumerated() {
                        onProgress(index + 1, results.count)
                        do {
                            let asset = PhotoAssetFilenameResolver.accessibleAsset(result.assetIdentifier)
                            if liveOnly || asset?.mediaSubtypes.contains(.photoLive) == true {
                                LivePhotoLog(nil, index + 1).note("相册选择器返回", [
                                    "标识": result.assetIdentifier == nil ? 0 : 1,
                                    "相册可读": asset == nil ? 0 : 1,
                                    "实况标记": asset?.mediaSubtypes.contains(.photoLive) == true ? 1 : 0
                                ])
                            }
                            if let asset, asset.mediaSubtypes.contains(.photoLive) {
                                _ = try await LivePhotoArchive.stage(
                                    resources: PHAssetResource.assetResources(for: asset),
                                    index: index + 1, batchID: nil, inbox: inbox
                                )
                            } else if liveOnly || LivePhotoArchive.isLive(result.itemProvider) {
                                _ = try await LivePhotoArchive.stage(
                                    provider: result.itemProvider, index: index + 1,
                                    batchID: nil, inbox: inbox
                                )
                            } else {
                                _ = try await FileMannMediaRepresentation.stageProvider(
                                    result.itemProvider, selectionIndex: index + 1, inbox: inbox,
                                    originalFilenameHint: originalFilenameIfAccessible(for: result)
                                )
                            }
                            imported += 1
                            if imported % 20 == 0 {
                                onBatchStaged()
                            }
                        } catch {
                            LivePhotoLog(nil, index + 1).note("相册导入失败", error: error)
                            failed += 1
                            if failures.count < 3 {
                                failures.append(
                                    "第 \(index + 1) 项：" +
                                    error.localizedDescription
                                )
                            }
                        }
                    }
                } catch {
                    failed += max(1, results.count - imported)
                    failures.append(error.localizedDescription)
                }
                onBatchStaged()
                onFinish(imported, failed, failures)
            }
        }
    }
}
