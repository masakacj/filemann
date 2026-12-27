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
        if ci {
            let documents = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
            try Data().write(to: documents.appendingPathComponent(".live-test-ready"))
            let signal = documents.appendingPathComponent(".live-test-granted")
            for _ in 0..<180 {
                if fm.fileExists(atPath: signal.path) { break }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            guard fm.fileExists(atPath: signal.path) else {
                return XCTFail("Missing simulator Photos setup signal")
            }
        }
        try await LivePhotoRestore.restore(
            photo: entry(still.remoteFileName, size: still.fileSize),
            movie: entry(motion.remoteFileName, size: motion.fileSize),
            download: { name in
                let tmp = self.root.appendingPathComponent(UUID().uuidString)
                try self.fm.copyItem(at: XCTUnwrap(staged[name]), to: tmp)
                return tmp
            }, save: { still, clip in
                guard ci else { return }
                for _ in 0..<20 {
                    if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized { break }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                let read = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                let add = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                print("Simulator Photos host=\(Bundle.main.bundleIdentifier ?? "-") readWrite=\(read.rawValue) addOnly=\(add.rawValue)")
                guard read == .authorized, add == .authorized else {
                    return XCTFail("CI simulator Photos readWrite=\(read.rawValue) addOnly=\(add.rawValue)")
                }
                try await LivePhotoRestore.addToLibrary(photo: still, movie: clip)
                let assets = PHAsset.fetchAssets(with: .image, options: nil)
                var restored = false
                assets.enumerateObjects { asset, _, stop in
                    if asset.mediaSubtypes.contains(.photoLive),
                       PHAssetResource.assetResources(for: asset).contains(where: {
                           $0.originalFilename == still.lastPathComponent && $0.type == .photo
                       }) {
                        restored = true
                        stop.pointee = true
                    }
                }
                XCTAssertTrue(restored)
                if restored { print("FileMann live pair round trip verified") }
            }
        )
    }
    #endif
}
