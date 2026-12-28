import Photos
import UIKit

/// Transient, coarse colour samples for ranking suggestions only. A thumbnail
/// can be recompressed, scaled or shared by several different Live Photos.
struct LivePreview {
    private let samples: [UInt8]
    private let aspect: CGFloat

    init?(_ image: UIImage) {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let side = 10
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                    CGBitmapInfo.byteOrder32Big.rawValue
              ), let data = context.data else { return nil }
        context.interpolationQuality = .high
        // UIKit normalizes the orientation of both the handoff and PhotoKit images.
        UIGraphicsPushContext(context)
        image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        UIGraphicsPopContext()
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var rgb = [UInt8]()
        rgb.reserveCapacity(side * side * 3)
        for i in stride(from: 0, to: side * side * 4, by: 4) {
            rgb.append(pixels[i])
            rgb.append(pixels[i + 1])
            rgb.append(pixels[i + 2])
        }
        samples = rgb
        aspect = image.size.width / image.size.height
    }

    /// Cap the mean difference per sRGB channel. Do not recommend the
    /// nearest unrelated photo just because it is the only one available.
    func distance(to other: Self) -> Int? {
        guard abs(aspect - other.aspect) <= 0.10 * max(aspect, other.aspect) else { return nil }
        var total = 0
        for i in samples.indices {
            total += abs(Int(samples[i]) - Int(other.samples[i]))
            if total > 20 * samples.count { return nil }
        }
        return total
    }
}

/// One pass per user-initiated batch, retaining only four candidates per
/// request. Neither the local photo library nor the samples are indexed on disk.
enum LivePreviewSearch {
    struct Reference {
        let request: LiveRecoveryRequest
        let preview: LivePreview?
        let stem: String?

        init?(_ request: LiveRecoveryRequest, still: URL?) {
            self.request = request
            let thumb = request.preview.flatMap { UIImage(data: $0) } ??
                still.flatMap { ShareStillReview.preview(at: $0, maxPixels: 200) }.map { UIImage(cgImage: $0) }
            preview = thumb.flatMap { LivePreview($0) }
            stem = request.name.flatMap(Self.filenameStem)
            request.log.note("补全线索", ["可读预览": preview == nil ? 0 : 1, "可用名称": stem == nil ? 0 : 1])
            guard preview != nil || stem != nil else { return nil }
        }

        static func filenameStem(_ name: String) -> String? {
            guard FileMannShareFileNaming.isReliableOriginalFilename(name),
                  !FileMannShareFileNaming.isGeneratedPlaceholderName(name) else { return nil }
            return (name as NSString).deletingPathExtension.lowercased()
        }
    }

    private struct Hit {
        let asset: PHAsset
        let distance: Int
    }

    // Nonisolated async work runs off the main actor. A synchronous PhotoKit
    // request has a single callback, bounded memory and no network fallback.
    static func search(
        _ references: [Reference], progress: @MainActor (Int, Int) -> Bool
    ) async -> [String: LivePhotoRecovery.Match] {
        guard !references.isEmpty, PhotoAssetFilenameResolver.isAuthorized else { return [:] }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoLive.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        let log = LivePhotoLog()
        log.note("本机实况查找开始", ["待匹配": references.count, "可访问实况": assets.count])
        let imageOptions = PHImageRequestOptions()
        imageOptions.isSynchronous = true
        imageOptions.isNetworkAccessAllowed = false
        imageOptions.resizeMode = .fast
        let manager = PHImageManager.default()
        let needPreview = references.contains { $0.preview != nil }
        let nameOnly = references.contains { $0.preview == nil }
        let hasNames = references.contains { $0.stem != nil }
        var hits = [[Hit]](repeating: [], count: references.count)
        var missing = 0
        var stopped = false
        var checked = 0
        for index in 0..<assets.count {
            if index.isMultiple(of: 20) {
                let keepGoing = await progress(index, assets.count)
                if !keepGoing || Task.isCancelled { stopped = true; break }
            }
            autoreleasepool {
                let asset = assets.object(at: index)
                var preview: LivePreview?
                if needPreview {
                    manager.requestImage(for: asset, targetSize: CGSize(width: 128, height: 128),
                                         contentMode: .aspectFit, options: imageOptions) { image, _ in
                        if let image { preview = LivePreview(image) }
                    }
                    if preview == nil { missing += 1 }
                }
                // Names are a last resort when one side has no local image.
                // A matching name must never override conflicting pixels.
                var stems = Set<String>()
                if nameOnly || (preview == nil && hasNames) {
                    for file in PHAssetResource.assetResources(for: asset)
                        where file.type == .photo || file.type == .fullSizePhoto {
                        if let stem = Reference.filenameStem(file.originalFilename) { stems.insert(stem) }
                    }
                }
                for (i, reference) in references.enumerated() {
                    let score: Int
                    if let source = reference.preview, let preview {
                        guard let distance = source.distance(to: preview) else { continue }
                        score = distance
                    } else if let stem = reference.stem, stems.contains(stem) {
                        score = Int.max
                    } else { continue }
                    let position = hits[i].firstIndex { $0.distance > score } ?? hits[i].count
                    guard position < 4 else { continue }
                    hits[i].insert(Hit(asset: asset, distance: score), at: position)
                    if hits[i].count > 4 { hits[i].removeLast() }
                }
            }
            checked += 1
        }
        log.note("本机实况查找结束", ["已检查": checked, "本机缩略图缺失": missing, "提前停止": stopped ? 1 : 0])
        var results: [String: LivePhotoRecovery.Match] = [:]
        for (i, reference) in references.enumerated() {
            let request = reference.request
            let visual = hits[i].filter { $0.distance != Int.max }
            let matches = visual.isEmpty ? hits[i] : visual
            request.log.note("本机实况候选", ["画面相似": visual.count, "仅同名": matches.count - visual.count])
            let reason: String
            if !visual.isEmpty {
                reason = "画面相似，请点开核对后确认。"
            } else if !matches.isEmpty {
                reason = "仅文件名相同，可能是不同照片。请点开核对。"
            } else if stopped {
                reason = "已停止查找，可重新匹配。"
            } else if assets.count == 0 {
                reason = "当前授权范围内没有实况照片。请检查相册或手动指定。"
            } else if missing > 0 && reference.preview != nil {
                reason = "未找到相近画面，有 \(missing) 张本机缩略图不可读。请手动指定。"
            } else {
                reason = "未找到匹配的实况，请手动指定。"
            }
            results[request.id] = .suggestions(matches.map(\.asset), reason: reason)
        }
        return results
    }
}
