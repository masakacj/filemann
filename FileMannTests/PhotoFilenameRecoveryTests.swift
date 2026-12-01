import CryptoKit
import Foundation
import XCTest
@testable import FileMann

final class PhotoFilenameRecoveryTests: XCTestCase {
    func testExactBytesAndLengthRecoverTheOriginalName() {
        let bytes = Data("A-real-Photos-original".utf8)
        let digest = Data(SHA256.hash(data: bytes))
        let candidates = [
            PhotoFilenameRecoveryCandidate(
                originalFilename: "IMG_5511.HEIC",
                byteCount: Int64(bytes.count),
                sha256: digest
            ),
            PhotoFilenameRecoveryCandidate(
                originalFilename: "IMG_5512.HEIC",
                byteCount: Int64(bytes.count + 1),
                sha256: digest
            )
        ]
        XCTAssertEqual(PhotoFilenameRecoveryPolicy.uniquelyMatchingName(
            byteCount: Int64(bytes.count),
            sha256: digest,
            candidates: candidates
        ), "IMG_5511.HEIC")
        XCTAssertNil(PhotoFilenameRecoveryPolicy.uniquelyMatchingName(
            byteCount: Int64(bytes.count) + 1,
            sha256: digest,
            candidates: [candidates[0]]
        ))
    }

    func testDifferentContentOrAmbiguousNamesNeverAutoRename() {
        let digest = Data(SHA256.hash(data: Data("A".utf8)))
        let different = Data(SHA256.hash(data: Data("B".utf8)))
        let selected = [
            PhotoFilenameRecoveryCandidate(
                originalFilename: "IMG_0001.MOV",
                byteCount: 1,
                sha256: digest
            ),
            PhotoFilenameRecoveryCandidate(
                originalFilename: "IMG_0002.MOV",
                byteCount: 1,
                sha256: digest
            )
        ]
        XCTAssertNil(PhotoFilenameRecoveryPolicy.uniquelyMatchingName(
            byteCount: 1, sha256: digest, candidates: selected
        ), "Two different Photos filenames for identical bytes are ambiguous")
        XCTAssertNil(PhotoFilenameRecoveryPolicy.uniquelyMatchingName(
            byteCount: 1, sha256: different, candidates: selected
        ))
    }

    func testTwoPendingFilesWithSameBytesAreNotAutoAssignedOneName() {
        let digest = Data(SHA256.hash(data: Data("identical".utf8)))
        let candidates = [
            (taskID: UUID(), name: "IMG_1111.HEIC", sha256: digest),
            (taskID: UUID(), name: "IMG_1111.HEIC", sha256: digest)
        ]
        XCTAssertTrue(
            PhotoFilenameRecoveryPolicy.uniquePendingMatches(
                candidates
            ).isEmpty
        )
    }

    func testGeneratedPhotosPlaceholdersNotAcceptedAsOriginal() {
        let digest = Data(SHA256.hash(data: Data("X".utf8)))
        XCTAssertNil(PhotoFilenameRecoveryPolicy.uniquelyMatchingName(
            byteCount: 1,
            sha256: digest,
            candidates: [PhotoFilenameRecoveryCandidate(
                originalFilename: "shared-media.mov",
                byteCount: 1,
                sha256: digest
            )]
        ))
    }
}
