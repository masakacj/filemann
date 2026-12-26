import Foundation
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

    private func stage(_ index: Int, name: String, data: Data) throws -> URL {
        let file = root.appendingPathComponent("shared-media.mov")
        try data.write(to: file)
        return try FileMannShareFileNaming.stageForQueue(
            sourceURL: file, suggestedName: name,
            typeIdentifier: UTType.quickTimeMovie.identifier,
            selectionIndex: index, in: inbox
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

    func testEmptySourceMustNotCountAsStaged() throws {
        XCTAssertThrowsError(try stage(5, name: "IMG_005.MOV", data: Data()))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }

    func testLongOriginalNameFitsEvenWithPrivatePrefixAndSidecar() throws {
        let name = String(repeating: "a", count: 215) + ".MOV"
        let url = try stage(8, name: name, data: Data([8]))
        XCTAssertEqual(FileMannShareFileNaming.readMetadata(for: url)?.selectionIndex, 8)
    }
}
