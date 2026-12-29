import AVFoundation
import ImageIO
import Photos
import UniformTypeIdentifiers
import UIKit
import XCTest
@testable import FileMann

final class LivePhotoTests: XCTestCase {
    let fm = FileManager.default
    private var root: URL!
    private var inbox: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        inbox = root.appendingPathComponent("Incoming-Share", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    func testResourcePriorityNeverMixesVersionsOrAmbiguousLibraryIDs() {
        XCTAssertEqual(LivePhotoArchive.version(for: [.fullSizePhoto, .fullSizePairedVideo, .pairedVideo, .photo]), .original)
        XCTAssertEqual(LivePhotoArchive.version(for: [.photo, .fullSizePairedVideo, .fullSizePhoto]), .edited)
        XCTAssertNil(LivePhotoArchive.version(for: [.photo, .fullSizePairedVideo]))
        XCTAssertNil(LivePhotoArchive.version(for: [.fullSizePhoto, .pairedVideo]))
        XCTAssertNil(LivePhotoArchive.version(for: [.photo, .video]))
        let source = LivePhotoArchive.Source()
        source.observe(["", "local-A", "local-A"])
        XCTAssertEqual(source.assetID, "local-A")
        source.observe(["local-B"])
        XCTAssertNil(source.assetID)
    }

    func testPreviewRecompressionRecommendsSimilarButRejectsOtherScenesAndAspectRatios() throws {
        func render(_ size: CGSize, mirrored: Bool = false) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                UIColor.blue.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.yellow.setFill()
                ctx.fill(CGRect(x: mirrored ? size.width / 2 : 0, y: 0, width: size.width / 2, height: size.height))
            }
        }
        let size = CGSize(width: 200, height: 150)
        let jpeg = try XCTUnwrap(render(size).jpegData(compressionQuality: 0.60))
        let reference = try XCTUnwrap(LivePreview(XCTUnwrap(UIImage(data: jpeg))))
        let local = try XCTUnwrap(LivePreview(render(CGSize(width: 128, height: 96))))
        let opposite = try XCTUnwrap(LivePreview(render(size, mirrored: true)))
        let portrait = try XCTUnwrap(LivePreview(render(CGSize(width: 150, height: 200))))
        XCTAssertNotNil(reference.distance(to: local))
        XCTAssertNil(reference.distance(to: opposite))
        XCTAssertNil(reference.distance(to: portrait))
        let rotated = UIImage(cgImage: try XCTUnwrap(render(size).cgImage), scale: 1, orientation: .right)
        XCTAssertNotNil(reference.distance(to: try XCTUnwrap(LivePreview(rotated))))
        let weak = try XCTUnwrap(reference.distance(to: opposite, includeWeak: true))
        XCTAssertGreaterThan(weak, LivePreview.closeLimit)
    }

    func testPreviewSearchRejectsPlaceholdersAndUnreadableThumbnails() throws {
        func reference(_ name: String?) -> LivePreviewSearch.Reference? {
            let request = LiveRecoveryRequest(
                batchID: UUID(), index: 1, assetID: nil, name: name,
                details: nil, preview: Data([1, 2, 3]), created: Date()
            )
            return LivePreviewSearch.Reference(request, still: nil)
        }
        XCTAssertNil(reference(nil))
        XCTAssertNil(reference("file.jpg"))
        XCTAssertNil(reference("FileMann-待命名-123456789abc.JPG"))
        XCTAssertNil(reference("../IMAGE_0042.JPG"))
        XCTAssertEqual(reference("IMG_0042.JPG")?.stem, "img_0042")
        XCTAssertEqual(reference("img_0042.heic")?.stem, "img_0042")
    }

    func testLivePackageCannotReadSiblingSymlinksOrAmbiguousMedia() throws {
        let package = root.appendingPathComponent("one.pvt", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        let outside = root.appendingPathComponent("outside.mov")
        try Data([1]).write(to: outside)
        let file = package.appendingPathComponent("inside.jpg")
        try Data([2]).write(to: file)
        XCTAssertThrowsError(try LivePhotoArchive.copyPackage(file, into: inbox))
        let video = package.appendingPathComponent("candidate.mov")
        try fm.createSymbolicLink(at: video, withDestinationURL: outside)
        XCTAssertThrowsError(try LivePhotoArchive.copyPackage(package, into: inbox))
        try fm.removeItem(at: video)
        try fm.copyItem(at: outside, to: video)
        try fm.copyItem(at: outside, to: package.appendingPathComponent("another.mov"))
        XCTAssertThrowsError(try LivePhotoArchive.copyPackage(package, into: inbox))
        XCTAssertFalse(fm.fileExists(atPath: inbox.appendingPathComponent("candidate.mov").path))
    }

    func testRecoveryQueueCommitMustPrecedeReceiptCleanupAndPreserveOtherBatches() throws {
        let batch = try ShareBatch.begin(received: 1, in: inbox)
        let current = LiveRecoveryRequest(batchID: batch.id, index: 1, assetID: nil,
                                          name: nil, details: nil, preview: nil, created: Date())
        let other = LiveRecoveryRequest(batchID: UUID(), index: 1, assetID: nil,
                                        name: nil, details: nil, preview: nil, created: Date())
        try LiveRecoveryRequest.save([current], in: inbox)
        try LiveRecoveryRequest.save([other], in: inbox)
        let photo = root.appendingPathComponent("IMG_2.JPG")
        let movie = root.appendingPathComponent("IMG_2.MOV")
        try Data([0xff, 0xd8, 0xff, 0xe0]).write(to: photo)
        try Data([1, 2, 3]).write(to: movie)
        _ = try LivePhotoArchive.publish(
            photo: photo, movie: movie, photoName: "IMG_2.JPG", movieName: "IMG_2.MOV",
            photoType: UTType.jpeg.identifier, index: 1, batchID: batch.id, inbox: inbox, edited: true
        )
        XCTAssertThrowsError(try ShareInbox.ingest(from: inbox, existing: []) { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertEqual(try LiveRecoveryRequest.read(in: inbox).count, 2)
        let committed = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(committed.livePhotos, 1)
        XCTAssertTrue(committed.added.allSatisfy { $0.livePart?.edited == true })
        XCTAssertEqual(committed.pendingLive.map(\.id), [other.id])
        // Recreate the gap after committing the queue and before removing the receipt.
        try LiveRecoveryRequest.save([current], in: inbox)
        let next = try ShareInbox.ingest(from: inbox, existing: committed.added) { _ in XCTFail("duplicate") }
        XCTAssertEqual(next.pendingLive.map(\.id), [other.id])
        XCTAssertEqual(try LiveRecoveryRequest.read(in: inbox).map(\.id), [other.id])
    }

    func testIncompletePairCannotEnterQueueOrCountAsTwoSelections() throws {
        let batch = try ShareBatch.begin(received: 1, in: inbox)
        let pair = UUID()
        let photo = root.appendingPathComponent("image.heic")
        let movie = root.appendingPathComponent("movie.mov")
        let heic = Data([0, 0, 0, 20] + Array("ftypheic".utf8) + [UInt8](repeating: 0, count: 8))
        try heic.write(to: photo)
        try Data([1, 2, 3]).write(to: movie)
        _ = try FileMannShareFileNaming.stageForQueue(
            sourceURL: photo, suggestedName: "IMG_1521.HEIC", typeIdentifier: UTType.heic.identifier,
            selectionIndex: 1, batchID: batch.id, livePart: .init(id: pair, role: .still), in: inbox
        )
        let midway = try ShareInbox.ingest(from: inbox, existing: []) { _ in XCTFail("half a pair") }
        XCTAssertEqual(midway.missing, [1])
        XCTAssertTrue(midway.added.isEmpty)
        _ = try FileMannShareFileNaming.stageForQueue(
            sourceURL: movie, suggestedName: "IMG_1521.MOV", typeIdentifier: UTType.quickTimeMovie.identifier,
            selectionIndex: 1, batchID: batch.id, livePart: .init(id: pair, role: .motion), in: inbox
        )
        var saved = Data()
        let full = try ShareInbox.ingest(from: inbox, existing: []) { saved = try JSONEncoder().encode($0) }
        XCTAssertEqual(full.livePhotos, 1)
        XCTAssertEqual(full.received, 1)
        XCTAssertEqual(full.added.count, 2)
        XCTAssertTrue(full.missing.isEmpty)
        XCTAssertEqual(Set(full.added.map(\.remoteFileName)), ["IMG_1521.HEIC", "IMG_1521.MOV"])
        let tasks = try JSONDecoder().decode([ArchiveTask].self, from: saved)
        XCTAssertTrue(tasks.allSatisfy { $0.livePart?.id == pair })
        let repeatScan = try ShareInbox.ingest(from: inbox, existing: tasks) { _ in XCTFail("duplicate") }
        XCTAssertTrue(repeatScan.added.isEmpty)
        XCTAssertEqual(repeatScan.livePhotos, 1)
        let still = try XCTUnwrap(tasks.first(where: { $0.livePart?.role == .still }))
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent(XCTUnwrap(still.sourceRelativePath))), heic)
    }

    func testMissingMotionRollsBackStillWithoutRemovingSource() throws {
        let photo = root.appendingPathComponent("IMG_0123.JPG")
        try Data([0xff, 0xd8, 0xff, 0xe0]).write(to: photo)
        XCTAssertThrowsError(try LivePhotoArchive.publish(
            photo: photo, movie: root.appendingPathComponent("absent.mov"),
            photoName: "IMG_0123.JPG", movieName: "IMG_0123.MOV",
            photoType: UTType.jpeg.identifier, index: 1, batchID: nil, inbox: inbox
        ))
        XCTAssertTrue(fm.fileExists(atPath: photo.path))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }

    private func entry(_ path: String, size: Int64 = 0) -> RemoteMediaEntry {
        RemoteMediaEntry(path: path, name: (path as NSString).lastPathComponent,
                         kind: path.lowercased().hasSuffix(".mov") ? .video : .image,
                         size: size, modifiedAt: nil)
    }

    func testRestoreSuggestsSameNameButRejectsOtherFoldersAndPartialDownloads() async throws {
        let image = entry("A/IMG_1.HEIC", size: 100)
        let videos = [entry("B/IMG_1.MOV"), entry("A/renamed.MOV"), entry("A/img_1.mov")]
        XCTAssertEqual(LivePhotoRestore.candidates(for: image, in: videos), [videos[2], videos[1]])
        let tmp = root.appendingPathComponent("partial")
        try Data([1, 2]).write(to: tmp)
        do {
            try await LivePhotoRestore.restore(
                photo: image, movie: videos[2], download: { _ in tmp },
                save: { _, _ in XCTFail("partial file must not reach Photos") }
            )
            XCTFail("expected incomplete download")
        } catch LivePhotoRestore.Failure.incomplete {}
        XCTAssertFalse(fm.fileExists(atPath: tmp.path))
    }

    #if targetEnvironment(simulator)
    /// Generate paired image and timed movie metadata without using a user's media.
    private func fixture(id: String) async throws -> (URL, URL) {
        let photo = root.appendingPathComponent("IMG_\(id).JPG")
        let movie = root.appendingPathComponent("IMG_\(id).MOV")
        let image = try XCTUnwrap(CGContext(
            data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 1280,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        image.setFillColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1)
        image.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        image.setFillColor(red: 1, green: 0.85, blue: 0.2, alpha: 1)
        image.fill(CGRect(x: 35, y: 10, width: 108, height: 170))
        image.setFillColor(red: 0.1, green: 0.15, blue: 0.25, alpha: 1)
        image.fill(CGRect(x: 195, y: 100, width: 110, height: 92))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(
            photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(dest, try XCTUnwrap(image.makeImage()), [
            kCGImagePropertyMakerAppleDictionary as String: ["17": id]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        let pairing = AVMutableMetadataItem()
        pairing.identifier = .quickTimeMetadataContentIdentifier
        pairing.value = id as NSString
        pairing.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = [pairing]
        let frames = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: frames, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240
            ]
        )
        writer.add(frames)
        let key = "com.apple.quicktime.still-image-time"
        let spec: [String: String] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/" + key,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: "com.apple.metadata.datatype.int8"
        ]
        var desc: CMFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc
        )
        XCTAssertEqual(status, noErr)
        let meta = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
        let metadata = AVAssetWriterInputMetadataAdaptor(assetWriterInput: meta)
        writer.add(meta)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let marker = AVMutableMetadataItem()
        marker.keySpace = .quickTimeMetadata
        marker.key = key as NSString
        marker.value = NSNumber(value: Int8(0))
        marker.dataType = "com.apple.metadata.datatype.int8"
        XCTAssertTrue(metadata.append(AVTimedMetadataGroup(
            items: [marker], timeRange: CMTimeRange(start: CMTime(value: 15, timescale: 30),
                                                  duration: CMTime(value: 1, timescale: 30))
        )))
        meta.markAsFinished()
        let pool = try XCTUnwrap(pixels.pixelBufferPool)
        let deadline = Date().addingTimeInterval(30)
        for i in 0..<36 {
            while !frames.isReadyForMoreMediaData {
                if Date() > deadline || writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            var pixel: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel)
            let buffer = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer)!, Int32(i * 6), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(pixels.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 30)))
        }
        frames.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        return (photo, movie)
    }

    @MainActor func testDownloadHandoffKeepsApplePairIdentifierWithoutLoggingIt() async throws {
        let id = UUID()
        let (photo, _) = try await fixture(id: id.uuidString)
        XCTAssertEqual(ShareStillReview.pairingIdentifier(at: photo), id)
        let sender = NSItemProvider()
        sender.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [.openInPlace], visibility: .all
        ) { completion in
            completion(photo, true, nil)
            return nil
        }
        sender.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) {
            $0(nil, CocoaError(.fileReadNoSuchFile))
            return nil
        }
        let item = NSExtensionItem()
        item.attachments = [sender]
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) { _ in }
        model.start()
        await model.work?.value
        model.handOffLivePhotos()
        await model.work?.value
        let entry = try XCTUnwrap(LiveRecoveryRequest.read(in: inbox).first)
        XCTAssertNil(entry.assetID)
        XCTAssertNil(entry.capturedAt)
        XCTAssertNotNil(entry.preview)
        XCTAssertEqual(entry.pairingID, id)
        let log = try LivePhotoLog.Store.shared.lines().joined(separator: "\n")
        XCTAssertFalse(log.lowercased().contains(id.uuidString.lowercased()))
    }

    func testLivePackageWithoutSeparateMovieStagesOriginalPair() async throws {
        try await checkLivePackage(stillName: "IMG_0123.JPG")
    }

    func testLivePackageUsesActualJPEGWhenOriginalIsNamedHEIC() async throws {
        try await checkLivePackage(stillName: "IMG_0123.HEIC")
    }

    func testLiveDeclarationCanDeliverPairAsGenericFilePackage() async throws {
        try await checkLivePackage(stillName: "IMG_0123.JPG", asItem: true)
    }

    private func checkLivePackage(stillName: String, asItem: Bool = false) async throws {
        let (photo, movie) = try await fixture(id: UUID().uuidString)
        let package = root.appendingPathComponent("IMG_0123.pvt", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        try fm.copyItem(at: photo, to: package.appendingPathComponent(stillName))
        try fm.copyItem(at: movie, to: package.appendingPathComponent("IMG_0123.MOV"))
        try Data().write(to: package.appendingPathComponent("metadata.plist"))
        let sender = NSItemProvider()
        sender.registerFileRepresentation(
            forTypeIdentifier: asItem ? UTType.item.identifier : LivePhotoArchive.bundleIdentifier,
            fileOptions: [.openInPlace], visibility: .all
        ) { complete in
            complete(package, true, nil)
            return nil
        }
        if asItem {
            sender.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) {
                $0(nil, CocoaError(.fileReadNoSuchFile))
                return nil
            }
        }
        sender.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [.openInPlace], visibility: .all
        ) { complete in
            complete(photo, true, nil)
            return nil
        }
        XCTAssertFalse(sender.registeredTypeIdentifiers.contains(UTType.quickTimeMovie.identifier))
        let batch = try ShareBatch.begin(received: 1, in: inbox)
        _ = try await ShareStillReview.receive(
            sender, index: 1, batchID: batch.id, inbox: inbox,
            filenameHint: nil, isLive: LivePhotoArchive.isLive(sender)
        )
        let result = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(result.livePhotos, 1, "MOV inside a Live Photo package must reach the queue")
        XCTAssertEqual(result.added.count, 2)
        XCTAssertEqual(Set(result.added.map(\.remoteFileName)), ["IMG_0123.JPG", "IMG_0123.MOV"])
        for task in result.added {
            let path = try XCTUnwrap(task.sourceRelativePath)
            let part = try XCTUnwrap(task.livePart)
            XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent(path)),
                           try Data(contentsOf: part.role == .still ? photo : movie))
        }
    }

    func testAlbumPairCorrectsHEICResourceTypeWithoutChangingJPEGBytes() async throws {
        let id = UUID()
        let (photo, movie) = try await fixture(id: id.uuidString)
        let temp = root.appendingPathComponent("image.heic")
        let untagged = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
            .image { context in context.fill(CGRect(x: 0, y: 0, width: 16, height: 16)) }
            .jpegData(compressionQuality: 0.9))
        try untagged.write(to: temp)
        var movieRequests = 0
        func stage() async throws {
            _ = try await LivePhotoArchive.stagePair(
                photo: temp, movie: movie, photoName: "download.JPG", movieName: "download.MOV",
                declaredHEIC: true, index: 1, batchID: nil, inbox: inbox, expectedID: id
            ) { movieRequests += 1 }
        }
        do {
            try await stage()
            XCTFail("accepted untagged JPEG under HEIC declaration")
        } catch LivePhotoArchive.Issue.incompatibleStill {}
        XCTAssertEqual(movieRequests, 0)
        try Data(contentsOf: photo).write(to: temp)
        try await stage()
        XCTAssertEqual(movieRequests, 1)
        let tasks = try ShareInbox.ingest(from: inbox, existing: []) { _ in }.added
        XCTAssertEqual(Set(tasks.map(\.remoteFileName)), ["download.JPG", "download.MOV"])
        XCTAssertEqual(tasks.count, 2)
        for task in tasks {
            let path = try XCTUnwrap(task.sourceRelativePath)
            let part = try XCTUnwrap(task.livePart)
            XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent(path)),
                           try Data(contentsOf: part.role == .still ? photo : movie))
        }
    }

    func testSplitLivePhotoUsesPairedJPEGOnlyWithMatchingSourceAndMovie() async throws {
        let id = UUID()
        let (photo, movie) = try await fixture(id: id.uuidString)
        let (_, other) = try await fixture(id: UUID().uuidString)
        let file = root.appendingPathComponent("IMG_0123.HEIC")
        try fm.copyItem(at: photo, to: file)
        func stage(_ clip: URL, expectedID: UUID) async throws {
            let sender = NSItemProvider()
            sender.suggestedName = file.lastPathComponent
            for (type, url) in [(UTType.heic, file), (UTType.quickTimeMovie, clip)] {
                sender.registerFileRepresentation(
                    forTypeIdentifier: type.identifier, fileOptions: [.openInPlace], visibility: .all
                ) { complete in
                    complete(url, true, nil)
                    return nil
                }
            }
            _ = try await LivePhotoArchive.stage(provider: sender, index: 1, batchID: nil,
                                                  inbox: inbox, expectedID: expectedID)
        }
        do {
            try await stage(movie, expectedID: UUID())
            XCTFail("accepted a different source")
        } catch LivePhotoArchive.Issue.differentSource {}
        do {
            try await stage(other, expectedID: id)
            XCTFail("accepted an unrelated movie")
        } catch LivePhotoArchive.Issue.invalidPair {}
        try await stage(movie, expectedID: id)
        let tasks = try ShareInbox.ingest(from: inbox, existing: []) { _ in }.added
        XCTAssertEqual(tasks.count, 2)
        let still = try XCTUnwrap(tasks.first { $0.livePart?.role == .still })
        XCTAssertEqual(still.remoteFileName, "IMG_0123.JPG")
        let path = try XCTUnwrap(still.sourceRelativePath)
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent(path)), try Data(contentsOf: photo))
    }

    func testPhotoKitRoundTripAndRejectMismatchedPair() async throws {
        let (photo, movie) = try await fixture(id: UUID().uuidString)
        let (_, other) = try await fixture(id: UUID().uuidString)
        do {
            _ = try await LivePhotoArchive.validate(photo: photo, movie: other)
            XCTFail("unrelated movie was accepted")
        } catch LivePhotoArchive.Issue.invalidPair {}
        let live = try await LivePhotoArchive.validate(photo: photo, movie: movie)
        let separate = NSItemProvider()
        for (type, file) in [(UTType.quickTimeMovie, movie), (UTType.jpeg, photo)] {
            separate.registerFileRepresentation(
                forTypeIdentifier: type.identifier, fileOptions: [.openInPlace], visibility: .all
            ) { completion in
                completion(file, true, nil)
                return nil
            }
        }
        let split = root.appendingPathComponent("split", isDirectory: true)
        try fm.createDirectory(at: split, withIntermediateDirectories: true)
        _ = try await LivePhotoArchive.stage(provider: separate, index: 1, batchID: nil, inbox: split)
        let separatelyOffered = try ShareInbox.ingest(from: split, existing: []) { _ in }
        XCTAssertEqual(separatelyOffered.added.count, 2)
        XCTAssertEqual(Set(separatelyOffered.added.compactMap { $0.livePart?.id }).count, 1)
        // A broken Live Photo object does not preclude a valid split pair.
        // Neither component should be offered for standalone approval here.
        separate.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) {
            $0(nil, CocoaError(.fileReadNoSuchFile))
            return nil
        }
        let review = root.appendingPathComponent("review", isDirectory: true)
        try fm.createDirectory(at: review, withIntermediateDirectories: true)
        let batch = try ShareBatch.begin(received: 1, in: review)
        let outcome = try await ShareStillReview.receive(
            separate, index: 1, batchID: batch.id, inbox: review, filenameHint: nil, isLive: true
        )
        guard case .original = outcome else { return XCTFail("A complete pair must take priority") }
        let pair = try ShareInbox.ingest(from: review, existing: []) { _ in }
        XCTAssertEqual(pair.livePhotos, 1)
        XCTAssertEqual(pair.added.count, 2)
        XCTAssertTrue(pair.added.allSatisfy { $0.livePart != nil && $0.isLiveStillOnly != true })
        let resources = PHAssetResource.assetResources(for: live)
        _ = try await LivePhotoArchive.stage(resources: resources, index: 1, batchID: nil, inbox: inbox)
        let tasks = try ShareInbox.ingest(from: inbox, existing: []) { _ in }.added
        XCTAssertEqual(tasks.count, 2)
        let staged = try Dictionary(uniqueKeysWithValues: tasks.map { task in
            (task.remoteFileName, inbox.appendingPathComponent(try XCTUnwrap(task.sourceRelativePath)))
        })
        let still = try XCTUnwrap(tasks.first(where: { $0.livePart?.role == .still }))
        let motion = try XCTUnwrap(tasks.first(where: { $0.livePart?.role == .motion }))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(staged[still.remoteFileName])), try Data(contentsOf: photo))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(staged[motion.remoteFileName])), try Data(contentsOf: movie))
        let ci = fm.fileExists(atPath: NSHomeDirectory() + "/Documents/.filemann-live-ci")
        try await LivePhotoRestore.restore(
            photo: entry(still.remoteFileName, size: still.fileSize),
            movie: entry(motion.remoteFileName, size: motion.fileSize),
            download: { name in
                let tmp = self.root.appendingPathComponent(UUID().uuidString)
                try self.fm.copyItem(at: XCTUnwrap(staged[name]), to: tmp)
                return tmp
            }, save: { still, clip in
                guard ci else { return }
                // Hand only these generated resources to the separate UI-test host.
                let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
                for file in [still, clip] {
                    let ext = file.pathExtension.lowercased() == "mov" ? "MOV" : "JPG"
                    try Data(contentsOf: file).write(to: dir.appendingPathComponent(".pair." + ext), options: .atomic)
                }
            }
        )
    }
    #endif
}
