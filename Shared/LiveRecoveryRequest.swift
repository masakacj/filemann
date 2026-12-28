import Foundation

/// Private queue data. Never include the values in diagnostic exports.
struct LiveStillLocator: Codable, Equatable {
    let assetID: String?
    let capturedAt: Date?
    var pairingID: UUID? = nil
}

/// Only a locator and a small reference image cross the process boundary.
/// A provider URL is valid only in the share extension's callback.
struct LiveRecoveryRequest: Codable, Identifiable {
    let batchID: UUID
    let index: Int
    let assetID: String?
    let name: String?
    let details: String?
    let preview: Data?
    let created: Date
    var capturedAt: Date? = nil
    // Embedded still/MOV content identifier, never a PHAsset.localIdentifier.
    var pairingID: UUID? = nil
    var id: String { Self.key(batchID, index) }

    static func key(_ batch: UUID, _ index: Int) -> String {
        "\(batch.uuidString)-\(index)"
    }

    private static let prefix = ".filemann-live-"
    private static func url(_ batch: UUID, in inbox: URL) -> URL {
        inbox.appendingPathComponent(prefix + batch.uuidString + ".plist")
    }

    /// A single atomic write makes the entire set visible or none of it.
    static func save(_ items: [Self], in inbox: URL) throws {
        guard let batch = items.first?.batchID,
              items.count <= 1024, Set(items.map(\.index)).count == items.count,
              items.allSatisfy({ $0.batchID == batch && (1...1024).contains($0.index) }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(items).write(to: url(batch, in: inbox), options: .atomic)
    }

    static func read(in inbox: URL) throws -> [Self] {
        let files = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        var result: [Self] = []
        for file in files where file.lastPathComponent.hasPrefix(prefix) && file.pathExtension == "plist" {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let items = try PropertyListDecoder().decode([Self].self, from: Data(contentsOf: file))
            guard let batch = items.first?.batchID, url(batch, in: inbox).lastPathComponent == file.lastPathComponent,
                  items.count <= 1024, Set(items.map(\.id)).count == items.count,
                  items.allSatisfy({ $0.batchID == batch && (1...1024).contains($0.index) })
            else { throw CocoaError(.fileReadCorruptFile) }
            result += items
        }
        return result.sorted { $0.created == $1.created ? $0.index < $1.index : $0.created > $1.created }
    }

    /// The main app is the sole consumer. Call only after queue persistence,
    /// or on an explicit user dismissal. Unrelated batches are untouched.
    static func remove(_ ids: Set<String>, in inbox: URL) throws {
        guard !ids.isEmpty else { return }
        for (batch, items) in Dictionary(grouping: try read(in: inbox), by: \.batchID) {
            let remaining = items.filter { !ids.contains($0.id) }
            guard remaining.count < items.count else { continue }
            if remaining.isEmpty {
                try FileManager.default.removeItem(at: url(batch, in: inbox))
            } else {
                try save(remaining, in: inbox)
            }
        }
    }
}
