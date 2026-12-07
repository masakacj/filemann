import Foundation

/// One durable, non-sensitive accounting record for the most recent share
/// attempt. iOS may deliver fewer NSItemProviders than the person selected;
/// receivedCount deliberately describes what the extension *actually got*,
/// not an invented Photos selection count.
struct FileMannShareImportAudit: Codable, Equatable {
    let batchID: UUID
    let receivedCount: Int
    var processedCount: Int
    var stagedCount: Int
    var unsupportedCount: Int
    var failedCount: Int
    var awaitingNamesCount: Int
    var finished: Bool
    var updatedAt: Date

    init(receivedCount: Int, batchID: UUID = UUID()) {
        self.batchID = batchID
        self.receivedCount = receivedCount
        self.processedCount = 0
        self.stagedCount = 0
        self.unsupportedCount = 0
        self.failedCount = 0
        self.awaitingNamesCount = 0
        self.finished = false
        self.updatedAt = Date()
    }

    var unprocessedCount: Int {
        max(0, receivedCount - processedCount)
    }

    var accountsForEveryProvider: Bool {
        receivedCount >= 0 &&
            receivedCount == stagedCount + unsupportedCount +
                failedCount + unprocessedCount
    }

    static func fileURL(in inbox: URL) -> URL {
        inbox.appendingPathComponent(
            ".filemann-last-share-audit.json"
        )
    }

    static func save(
        _ audit: FileMannShareImportAudit, in inbox: URL
    ) throws {
        let data = try JSONEncoder().encode(audit)
        try data.write(to: fileURL(in: inbox), options: .atomic)
    }

    static func load(in inbox: URL) -> FileMannShareImportAudit? {
        guard let data = try? Data(
            contentsOf: fileURL(in: inbox)
        ) else { return nil }
        return try? JSONDecoder().decode(
            FileMannShareImportAudit.self, from: data
        )
    }
}
