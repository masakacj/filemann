import Foundation
import XCTest
@testable import FileMann

final class TransferIntegrityTests: XCTestCase {
    func testMediaFolderReports156SourceEntriesBut150VisibleMedia() {
        let report = MediaLibraryScanSummary(
            sourceEntries: 156,
            supportedEntries: 150,
            duplicatePaths: 0
        )
        XCTAssertEqual(report.omittedEntries, 6)
        let duplicatePaths = MediaLibraryScanSummary(
            sourceEntries: 156,
            supportedEntries: 156,
            duplicatePaths: 6
        )
        XCTAssertEqual(duplicatePaths.omittedEntries, 6)
    }

    func testStaleScanCannotOverwriteNewerDirectorySnapshot() {
        var gate = LatestLoadToken()
        let previous150 = gate.begin()
        let newer156 = gate.begin()
        XCTAssertFalse(gate.isCurrent(previous150))
        XCTAssertTrue(gate.isCurrent(newer156))
        let refreshedAgain = gate.begin()
        XCTAssertFalse(gate.isCurrent(newer156))
        XCTAssertTrue(gate.isCurrent(refreshedAgain))
    }

    func test156ItemsNeverBecome150InTheQueueAccounting() {
        var tasks = (0..<156).map { index in
            ArchiveTask(
                bookmark: Data(),
                displayName: "IMG_\(index).HEIC",
                remoteFileName: "IMG_\(index).HEIC",
                fileSize: 2048,
                sourceModifiedAt: nil
            )
        }
        for index in 0..<140 {
            tasks[index].state = .completed
            tasks[index].verifiedAt = Date()
        }
        for index in 140..<150 {
            tasks[index].state = .uploading
        }
        for index in 150..<156 {
            tasks[index].state = .failed
        }
        let report = TransferIntegritySnapshot(
            tasks: tasks, visibleCount: 150
        )
        XCTAssertEqual(report.total, 156)
        XCTAssertEqual(report.visible, 150)
        XCTAssertEqual(report.hiddenByFilter, 6)
        XCTAssertEqual(report.verified, 140)
        XCTAssertEqual(report.uploading, 10)
        XCTAssertEqual(report.failed, 6)
        XCTAssertTrue(report.accounted)
        XCTAssertEqual(report.duplicateIDs, 0)
    }

    func testIncompleteShareBatchExplainsMissingSixBeforeImport() {
        var report = FileMannShareImportAudit(receivedCount: 156)
        report.processedCount = 150
        report.stagedCount = 150
        XCTAssertEqual(report.unprocessedCount, 6)
        XCTAssertTrue(report.accountsForEveryProvider)
        XCTAssertFalse(report.finished)

        report.processedCount = 156
        report.failedCount = 6
        report.finished = true
        XCTAssertEqual(report.unprocessedCount, 0)
        XCTAssertTrue(report.accountsForEveryProvider)
    }

    func testShareAuditSurvivesAppExtensionRelaunch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        var report = FileMannShareImportAudit(receivedCount: 156)
        report.processedCount = 156
        report.stagedCount = 150
        report.failedCount = 6
        report.finished = true
        try FileMannShareImportAudit.save(report, in: root)
        XCTAssertEqual(FileMannShareImportAudit.load(in: root), report)
    }

    func testInboxScanAccountsForAllFiles() {
        var report = ShareInboxScanReport()
        report.observedFiles = 156
        report.imported = 150
        report.alreadyInQueue = 2
        report.unsupported = 1
        report.emptyOrUnreadable = 1
        report.failedToImport = 2
        XCTAssertTrue(report.accounted)
    }

    func testDetachedUploadBecomesPausedNeverCompleted() {
        var lost = makeTask("LOST")
        lost.state = .uploading
        lost.remoteEndpointURL = "https://nas.example.com/webdav"
        lost.attemptedRemotePath = "Photos/LOST.HEIC"

        var active = makeTask("ACTIVE")
        active.state = .paused
        var verified = makeTask("VERIFIED")
        verified.state = .completed
        verified.verifiedAt = Date()
        var tasks = [lost, active, verified]

        let count = BackgroundTransferReconciliation.reconcile(
            tasks: &tasks,
            activeIDs: [active.id],
            shouldResume: true
        )
        XCTAssertEqual(count, 1)
        XCTAssertEqual(tasks[0].state, .paused)
        XCTAssertNil(tasks[0].verifiedAt)
        XCTAssertEqual(tasks[0].remoteEndpointURL, lost.remoteEndpointURL)
        XCTAssertEqual(tasks[0].attemptedRemotePath, lost.attemptedRemotePath)
        XCTAssertEqual(tasks[1].state, .uploading)
        XCTAssertEqual(tasks[2].state, .completed)
    }

    func testPauseIntentPreventsBackgroundResumption() {
        var active = makeTask("PAUSED")
        active.state = .uploading
        var tasks = [active]
        XCTAssertEqual(
            BackgroundTransferReconciliation.reconcile(
                tasks: &tasks, activeIDs: [active.id],
                shouldResume: false
            ),
            0
        )
        XCTAssertEqual(tasks[0].state, .paused)
    }

    func testDuplicateTaskIDsAreDetectedByAccounting() {
        let task = makeTask("DUPLICATE")
        let report = TransferIntegritySnapshot(tasks: [task, task])
        XCTAssertEqual(report.duplicateIDs, 1)
    }

    private func makeTask(_ name: String) -> ArchiveTask {
        ArchiveTask(
            bookmark: Data(),
            displayName: name + ".HEIC",
            remoteFileName: name + ".HEIC",
            fileSize: 2048,
            sourceModifiedAt: nil
        )
    }
}
