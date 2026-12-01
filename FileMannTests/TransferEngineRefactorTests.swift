import XCTest
@testable import FileMann

final class TransferEngineRefactorTests: XCTestCase {
    private func makeTask(_ name: String) -> ArchiveTask {
        ArchiveTask(bookmark: Data(), displayName: name,
                    remoteFileName: name, fileSize: 1024, sourceModifiedAt: nil)
    }

    func testSQLiteMigrationAndReopenPreserveEveryRowAndOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.sqlite3")
        let tasks = (0..<223).map { makeTask("IMG_\($0).HEIC") }
        do {
            let db = try TransferQueueDatabase(url: url)
            XCTAssertFalse(try db.isMigrated)
            try db.save(tasks, migrating: true)
            XCTAssertTrue(try db.isMigrated)
        }
        let db = try TransferQueueDatabase(url: url)
        XCTAssertEqual(try db.load(), tasks)
        var changed = tasks
        changed[149].state = .paused
        changed[149].uploadAttemptID = UUID()
        changed[149].retryCount = 2
        try db.save(changed)
        XCTAssertEqual(try db.load(), changed)
        XCTAssertThrowsError(try db.save([changed[0], changed[0]]))
        XCTAssertEqual(try db.load(), changed)
        try db.save([])
        XCTAssertTrue(try db.isMigrated)
        XCTAssertEqual(try TransferQueueDatabase(url: url).load(), [])
    }

    func testLateReceiptCannotFinishNewAttempt() {
        var task = makeTask("original.HEIC")
        task.remoteEndpointURL = "http://nas:5005"
        task.attemptedRemotePath = "archive/original.HEIC"
        let oldAttempt = UUID()
        task.uploadAttemptID = UUID()
        let old = WebDAVBackgroundReceipt.verified(taskID: task.id,
            endpoint: task.remoteEndpointURL!, path: task.attemptedRemotePath!,
            size: task.fileSize, attemptID: oldAttempt)
        XCTAssertFalse(old.matchesCurrentAttempt(task))
        XCTAssertFalse(old.matchesVerifiedUpload(task))
        let current = WebDAVBackgroundReceipt.verified(taskID: task.id,
            endpoint: task.remoteEndpointURL!, path: task.attemptedRemotePath!,
            size: task.fileSize, attemptID: task.uploadAttemptID)
        XCTAssertTrue(current.matchesVerifiedUpload(task))
    }

    func testLaneAndRetryPolicy() {
        XCTAssertEqual(TransferExecutionPolicy.lane(isForeground: true, fileSize: 1024), .foreground)
        XCTAssertEqual(TransferExecutionPolicy.lane(isForeground: false, fileSize: 1024), .background)
        XCTAssertEqual(TransferExecutionPolicy.lane(isForeground: true,
            fileSize: WebDAVUploadSchedulingPolicy.largeFileThresholdBytes + 1), .background)
        XCTAssertEqual(TransferExecutionPolicy.slotLimit(isForeground: true, localLAN: true), 4)
        XCTAssertEqual(TransferExecutionPolicy.slotLimit(isForeground: true, localLAN: false), 2)
        XCTAssertEqual((1...5).compactMap(TransferExecutionPolicy.retryDelay(afterFailures:)), [5, 10, 20, 40, 80])
        XCTAssertNil(TransferExecutionPolicy.retryDelay(afterFailures: 6))
        XCTAssertTrue(TransferExecutionPolicy.isRetryableHTTP(503))
        XCTAssertFalse(TransferExecutionPolicy.isRetryableHTTP(401))
        XCTAssertTrue(TransferExecutionPolicy.isRetryableNetwork(URLError(.networkConnectionLost)))
    }

    @MainActor
    func testOrchestratorCoalescesConcurrentWakeups() {
        let pump = TransferOrchestrator()
        XCTAssertTrue(pump.begin())
        XCTAssertFalse(pump.begin())
        XCTAssertFalse(pump.begin())
        XCTAssertTrue(pump.finish())
        XCTAssertTrue(pump.begin())
        XCTAssertFalse(pump.finish())
    }
}
