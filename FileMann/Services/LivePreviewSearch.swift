import Photos
import UIKit
import ImageIO

/// Transient, coarse colour samples for ranking suggestions only. A thumbnail
/// can be recompressed, scaled or shared by several different Live Photos.
struct LivePreview {
    private let samples: [UInt8]
    private let aspect: CGFloat
    private let brightness: Int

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
        brightness = rgb.reduce(0) { $0 + Int($1) } / rgb.count
        aspect = image.size.width / image.size.height
    }

    static let closeLimit = 20 * 300

    /// Compare corresponding areas if one thumbnail was centre cropped.
    /// Correct a modest exposure change without erasing colour differences.
    func distance(to other: Self, includeWeak: Bool = false) -> Int? {
        let delta = min(32, max(-32, brightness - other.brightness))
        func difference(_ first: Int, _ second: Int) -> Int {
            var sum = 0
            for channel in 0..<3 {
                sum += abs(Int(samples[3 * first + channel]) - Int(other.samples[3 * second + channel]) - delta)
            }
            return sum
        }
        let penalty = abs(delta) * 75
        var score = penalty
        if abs(aspect - other.aspect) <= 0.10 * max(aspect, other.aspect) {
            for i in 0..<100 { score += difference(i, i) }
        } else if abs(aspect * other.aspect - 1) < 0.10 {
            // JPEGs stripped of EXIF orientation may be a quarter turn off.
            var alternate = penalty
            for i in 0..<100 {
                let rotated = (i % 10) * 10 + (9 - i / 10)
                score += difference(i, rotated)
                alternate += difference(i, 99 - rotated)
            }
            score = min(score, alternate)
        } else {
            let ratio = min(aspect, other.aspect) / max(aspect, other.aspect)
            var alternate = penalty
            for i in 0..<100 {
                let x = i % 10, y = i / 10
                let cx = Int((CGFloat(x) - 4.5) * ratio + 5)
                let cy = Int((CGFloat(y) - 4.5) * ratio + 5)
                score += aspect > other.aspect ? difference(y * 10 + cx, i) : difference(i, y * 10 + cx)
                alternate += aspect > other.aspect ? difference(i, cy * 10 + x) : difference(cy * 10 + x, i)
            }
            score = min(score, alternate)
        }
        return includeWeak || score <= Self.closeLimit ? score : nil
    }
}

/// One pass per user-initiated batch, retaining only four candidates per
/// request. Neither the local photo library nor the samples are indexed on disk.
enum LivePreviewSearch {
    struct Reference {
        let request: LiveRecoveryRequest
        let preview: LivePreview?
        let stem: String?
        let pairingID: UUID?
        let dimensions: String?

        init?(_ request: LiveRecoveryRequest, still: URL?) {
            self.request = request
            let thumb = request.preview.flatMap { UIImage(data: $0) } ??
                still.flatMap { ShareStillReview.preview(at: $0, maxPixels: 200) }.map { UIImage(cgImage: $0) }
            preview = thumb.flatMap { LivePreview($0) }
            stem = request.name.flatMap(Self.filenameStem)
            pairingID = request.pairingID ?? still.flatMap { ShareStillReview.pairingIdentifier(at: $0) }
            // Earlier handoffs kept the dimensions as the last display field.
            dimensions = request.details?.components(separatedBy: " · ").last
            request.log.note("补全线索", ["可读预览": preview == nil ? 0 : 1,
                                     "可用名称": stem == nil ? 0 : 1, "含配对标识": pairingID == nil ? 0 : 1])
            guard preview != nil || stem != nil || pairingID != nil else { return nil }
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
        let sameName: Bool

        var rank: Int {
            if sameName && distance <= LivePreview.closeLimit { return 0 }
            if sameName { return 1 }
            return distance <= LivePreview.closeLimit ? 2 : 3
        }
    }

    /// Read only shortlisted, locally available stills. Never request
    /// downloads while searching, and never persist a library-wide index.
    private static func pairingID(_ asset: PHAsset) -> UUID? {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.isNetworkAccessAllowed = false
        options.version = .original
        var result: UUID?
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
            if let data {
                result = ShareStillReview.pairingIdentifier(in: CGImageSourceCreateWithData(data as CFData, nil))
            }
        }
        return result
    }

    // Nonisolated async work runs off the main actor. A synchronous PhotoKit
    // request has a single callback, bounded memory and no network fallback.
    static func search(
        _ references: [Reference], includeHidden: Bool, progress: @MainActor (Int, Int) -> Bool
    ) async -> [String: LivePhotoRecovery.Match] {
        guard !references.isEmpty, PhotoAssetFilenameResolver.isAuthorized else { return [:] }
        let options = PHFetchOptions()
        options.includeHiddenAssets = includeHidden
        var filters = [NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoLive.rawValue)]
        // Restrict the extra resource check to sizes actually handed off.
        // Never admit a plain image just because its size matches.
        let dimensions = Set(references.compactMap(\.dimensions))
        for value in dimensions.sorted().prefix(64) {
            let parts = value.components(separatedBy: " × ")
            guard parts.count == 2, let w = Int32(parts[0]), let h = Int32(parts[1]),
                  w > 0, h > 0 else { continue }
            filters.append(NSPredicate(format: "pixelWidth == %d AND pixelHeight == %d", w, h))
        }
        options.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: filters)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        let log = LivePhotoLog()
        log.note("本机实况查找开始", ["待匹配": references.count, "待检查照片": assets.count, "尺寸数": filters.count - 1])
        let imageOptions = PHImageRequestOptions()
        imageOptions.isSynchronous = true
        imageOptions.isNetworkAccessAllowed = false
        imageOptions.resizeMode = .fast
        let manager = PHImageManager.default()
        let needPreview = references.contains { $0.preview != nil }
        let hasNames = references.contains { $0.stem != nil }
        var hits = [[Hit]](repeating: [], count: references.count)
        var missing = 0
        var stopped = false
        var checked = 0
        var eligible = 0
        var unflagged = 0
        for index in 0..<assets.count {
            if index.isMultiple(of: 20) {
                let keepGoing = await progress(index, assets.count)
                if !keepGoing || Task.isCancelled { stopped = true; break }
            }
            autoreleasepool {
                let asset = assets.object(at: index)
                let flagged = asset.mediaSubtypes.contains(.photoLive)
                let resources = !flagged || hasNames ? PHAssetResource.assetResources(for: asset) : []
                if !flagged {
                    guard LivePhotoArchive.version(for: resources.map(\.type)) != nil else { return }
                    unflagged += 1
                }
                eligible += 1
                var preview: LivePreview?
                if needPreview {
                    let scale = 160 / CGFloat(max(1, max(asset.pixelWidth, asset.pixelHeight)))
                    let size = CGSize(width: max(1, CGFloat(asset.pixelWidth) * scale),
                                      height: max(1, CGFloat(asset.pixelHeight) * scale))
                    manager.requestImage(for: asset, targetSize: size,
                                         contentMode: .aspectFit, options: imageOptions) { image, _ in
                        if let image { preview = LivePreview(image) }
                    }
                    if preview == nil { missing += 1 }
                }
                // A name can surface a candidate but cannot authorize a write.
                var stems = Set<String>()
                if hasNames {
                    for file in resources where file.type == .photo || file.type == .fullSizePhoto ||
                        file.type == .pairedVideo || file.type == .fullSizePairedVideo {
                        if let stem = Reference.filenameStem(file.originalFilename) { stems.insert(stem) }
                    }
                }
                for (i, reference) in references.enumerated() {
                    let sameName = reference.stem.map { stems.contains($0) } ?? false
                    let score = preview.flatMap { reference.preview?.distance(to: $0, includeWeak: true) }
                    guard score != nil || sameName else { continue }
                    let hit = Hit(asset: asset, distance: score ?? Int.max, sameName: sameName)
                    let position = hits[i].firstIndex { ($0.rank, $0.distance) > (hit.rank, hit.distance) } ?? hits[i].count
                    guard position < 4 else { continue }
                    hits[i].insert(hit, at: position)
                    if hits[i].count > 4 { hits[i].removeLast() }
                }
            }
            checked += 1
        }
        log.note("本机实况查找结束", ["已检查": checked, "可访问实况": eligible, "无标记有配对": unflagged,
                                  "本机缩略图缺失": missing, "提前停止": stopped ? 1 : 0])
        var results: [String: LivePhotoRecovery.Match] = [:]
        var identifiers = [String: UUID]()
        var inspected = Set<String>()
        for (i, reference) in references.enumerated() {
            let request = reference.request
            var verified = [Hit]()
            var possible = [Hit]()
            var conflicts = 0
            var strongConflict = false
            for hit in hits[i] where !stopped {
                let key = hit.asset.localIdentifier
                if let expected = reference.pairingID {
                    if inspected.insert(key).inserted {
                        identifiers[key] = autoreleasepool { pairingID(hit.asset) }
                    }
                    if let actual = identifiers[key] {
                        if actual == expected {
                            verified.append(hit)
                        } else {
                            conflicts += 1
                            if hit.rank < 3 { strongConflict = true }
                        }
                        continue
                    }
                }
                possible.append(hit)
            }
            let strong = possible.filter { $0.rank < 3 }
            let matches = !verified.isEmpty ? verified : (strong.isEmpty ? possible : strong)
            let named = matches.filter(\.sameName).count
            let visual = matches.filter { $0.distance <= LivePreview.closeLimit }.count
            request.log.note("本机实况候选", ["配对标识匹配": verified.count, "排除冲突": conflicts,
                                          "画面相似": visual, "同名": named, "可核对": matches.count])
            let reason: String
            if !verified.isEmpty {
                reason = "配对标识一致，请核对后确认。"
            } else if named > 0 {
                reason = "找到同名候选，文件名可能重复，请核对画面后确认。"
            } else if visual > 0 {
                reason = "画面相似，请点开核对后确认。"
            } else if !matches.isEmpty {
                reason = "未找到可靠匹配。以下是画面最接近的实况，仅供比对。不同请从全部照片指定。"
            } else if stopped {
                reason = "已停止查找，可重新匹配。"
            } else if strongConflict {
                reason = "同名或画面相近的候选与分享图配对标识不同，请手动指定原件。"
            } else if eligible == 0 {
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
