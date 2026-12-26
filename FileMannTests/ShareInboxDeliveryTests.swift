import Foundation
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import FileMann

final class ShareInboxDeliveryTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var inbox: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        inbox = root.appendingPathComponent("Incoming-Share", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func stage(_ index: Int, name: String, data: Data, batch: ShareBatch? = nil) throws -> URL {
        let file = root.appendingPathComponent("shared-media.mov")
        try data.write(to: file)
        return try FileMannShareFileNaming.stageForQueue(
            sourceURL: file, suggestedName: name,
            typeIdentifier: UTType.quickTimeMovie.identifier,
            selectionIndex: index, batchID: batch?.id, in: inbox
        )
    }

    func testTenSelectionsKeepDistinctBytesEvenWhenProviderReusesItsPath() throws {
        var staged: [URL] = []
        for i in 1...10 {
            staged.append(try stage(i, name: "IMG_001.MOV", data: Data([UInt8(i)])))
        }
        XCTAssertEqual(Set(staged).count, 10)
        for (offset, url) in staged.enumerated() {
            XCTAssertEqual(try Data(contentsOf: url), Data([UInt8(offset + 1)]))
        }
    }

    @MainActor
    func testTenJPEGProvidersReachQueueWithOriginalBytes() async throws {
        let batch = try ShareBatch.begin(received: 10, in: inbox)
        let source = root.appendingPathComponent("IMG_1234.JPG")
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        let renderer = UIGraphicsImageRenderer(size: rect.size)
        var originals = [Data]()
        for index in 1...10 {
            let bytes = renderer.jpegData(withCompressionQuality: 1) { context in
                UIColor(white: CGFloat(index) / 10, alpha: 1).setFill()
                context.fill(rect)
            }
            originals.append(bytes)
            try bytes.write(to: source)
            let provider = NSItemProvider()
            provider.suggestedName = source.lastPathComponent
            provider.registerFileRepresentation(
                forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [.openInPlace],
                visibility: .all
            ) { completion in
                completion(source, true, nil)
                return nil
            }
            _ = try await FileMannMediaRepresentation.stageProvider(
                provider, selectionIndex: index, inbox: inbox, batchID: batch.id
            )
        }
        try fm.removeItem(at: source)
        let result = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(result.received, 10)
        XCTAssertTrue(result.missing.isEmpty)
        XCTAssertEqual(result.added.compactMap(\.shareSelectionIndex), Array(1...10))
        XCTAssertEqual(Set(result.added.map(\.remoteFileName)).count, 10)
        let queued = try result.added.map { task in
            let relative = try XCTUnwrap(task.sourceRelativePath)
            return try Data(contentsOf: inbox.appendingPathComponent(relative))
        }
        XCTAssertEqual(queued, originals)
    }

    func testEmptySourceMustNotCountAsStaged() throws {
        XCTAssertThrowsError(try stage(5, name: "IMG_005.MOV", data: Data()))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }

    func testLongOriginalNameFitsEvenWithPrivatePrefixAndSidecar() throws {
        let name = String(repeating: "a", count: 215) + ".MOV"
        let url = try stage(8, name: name, data: Data([8]))
        XCTAssertEqual(FileMannShareFileNaming.readMetadata(for: url)?.selectionIndex, 8)
        let result = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(result.added.first?.displayName, name)
    }

    func testMixedTenReachQueueAcrossInterruptedScanAndRelaunch() throws {
        let batch = try ShareBatch.begin(received: 10, in: inbox)
        let queueFile = root.appendingPathComponent("queue.json")
        func persist(_ tasks: [ArchiveTask]) throws {
            try JSONEncoder().encode(tasks).write(to: queueFile, options: .atomic)
        }
        func reopen() throws -> [ArchiveTask] {
            try JSONDecoder().decode([ArchiveTask].self, from: Data(contentsOf: queueFile))
        }
        let scratch = inbox.appendingPathComponent(".unfinished.mov")
        try Data([0]).write(to: scratch)
        for index in [6, 2, 1, 4, 3, 5] {
            _ = try stage(index, name: "IMG__0123.MOV", data: Data([UInt8(index)]), batch: batch)
        }
        let first = try ShareInbox.ingest(from: inbox, existing: [], persist: persist)
        XCTAssertEqual(first.received, 10)
        XCTAssertEqual(first.added.compactMap(\.shareSelectionIndex), Array(1...6))
        XCTAssertEqual(first.missing, [7, 8, 9, 10])
        XCTAssertEqual(first.added[1].remoteFileName, "IMG__0123 (2).MOV")
        let image = root.appendingPathComponent("IMG_7.JPG")
        try Data([0xFF, 0xD8, 0xFF, 7]).write(to: image)
        _ = try FileMannShareFileNaming.stageForQueue(
            sourceURL: image, suggestedName: nil, typeIdentifier: UTType.jpeg.identifier,
            selectionIndex: 7, batchID: batch.id, in: inbox
        )
        for index in 8...10 {
            _ = try stage(index, name: "shared-media.mov", data: Data([UInt8(index)]), batch: batch)
        }
        let second = try ShareInbox.ingest(from: inbox, existing: reopen(), persist: persist)
        XCTAssertEqual(second.added.count, 4)
        XCTAssertTrue(second.missing.isEmpty)
        XCTAssertEqual(second.added.filter(\.needsShareFilenameDecision).count, 3)
        let all = try reopen()
        XCTAssertEqual(all.count, 10)
        XCTAssertEqual(Set(all.map(\.remoteFileName)).count, 10)
        XCTAssertEqual(Set(all.compactMap(\.sourceRelativePath)).count, 10)
        let third = try ShareInbox.ingest(from: inbox, existing: all) { _ in XCTFail("repeat write") }
        XCTAssertTrue(third.added.isEmpty)
        XCTAssertTrue(third.missing.isEmpty)
        XCTAssertEqual(try reopen(), all)
    }

    func testPartialFileAndQueueWriteErrorRemainRetryable() throws {
        let batch = try ShareBatch.begin(received: 2, in: inbox)
        let first = try stage(1, name: "A.MOV", data: Data([1]), batch: batch)
        let second = try stage(2, name: "B.MOV", data: Data([2, 2]), batch: batch)
        try Data([2]).write(to: second)
        let partial = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(partial.added.count, 1)
        XCTAssertEqual(partial.unreadable, 1)
        XCTAssertEqual(partial.missing, [2])
        XCTAssertThrowsError(try ShareInbox.ingest(from: inbox, existing: []) { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertEqual(try Data(contentsOf: first), Data([1]))
        try Data([2, 2]).write(to: second)
        let retry = try ShareInbox.ingest(from: inbox, existing: partial.added) { _ in }
        XCTAssertEqual(retry.added.compactMap(\.shareSelectionIndex), [2])
        XCTAssertTrue(retry.missing.isEmpty)
    }

    func testSamePositionInSeparateBatchesIsNotADuplicate() throws {
        let old = try ShareBatch.begin(received: 1, in: inbox)
        _ = try stage(1, name: "IMG.MOV", data: Data([1]), batch: old)
        let latest = try ShareBatch.begin(received: 2, in: inbox)
        _ = try stage(1, name: "IMG.MOV", data: Data([1]), batch: latest)
        let result = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(result.added.count, 2)
        XCTAssertEqual(result.missing, [2])
    }

    func testEarlierVersionsWithoutSidecarsCanStillImport() throws {
        let media = inbox.appendingPathComponent("legacy__IMG_9.MOV")
        try Data([9]).write(to: media)
        let result = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(result.added.first?.displayName, "IMG_9.MOV")
        XCTAssertNil(result.added.first?.shareBatchID)
    }
}
