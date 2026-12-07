import Foundation

enum TaskStore {
    private static let tasksKey = "filemann.archive.tasks.v1"
    private static let settingsKey = "filemann.smb.settings.v1"
    private static let locationsKey = "filemann.source.locations.v1"
    private static let duplicatesKey = "filemann.duplicate.candidates.v1"
    private static let verificationKey = "filemann.last.verification.v1"
    private static let autoResumeKey = "filemann.background.resume.intent.v1"

    private static let queueLock = NSLock()

    private static func queueDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true
        )
        let folder = support.appendingPathComponent(
            "FileMann/TransferQueue", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true
        )
        return folder
    }

    private static func openDatabase() throws -> TransferQueueDatabase {
        let folder = try queueDirectory()
        let database = try TransferQueueDatabase(
            url: folder.appendingPathComponent("queue-v2.sqlite3")
        )
        if !(try database.isMigrated) {
            // Read legacy data only during the first migration. Preserve
            // both old sources; never revive old rows after an empty
            // committed v2 queue, or silently migrate corrupt data.
            let old = folder.appendingPathComponent("tasks.json")
            let defaults = UserDefaults.standard.data(forKey: tasksKey)
            var legacy: [ArchiveTask]
            if FileManager.default.fileExists(atPath: old.path) {
                do {
                    legacy = try JSONDecoder().decode(
                        [ArchiveTask].self, from: Data(contentsOf: old)
                    )
                } catch {
                    guard let defaults else { throw error }
                    legacy = try JSONDecoder().decode([ArchiveTask].self, from: defaults)
                }
            } else if let defaults {
                legacy = try JSONDecoder().decode([ArchiveTask].self, from: defaults)
            } else {
                legacy = []
            }
            try database.save(legacy, migrating: true)
        }
        return database
    }

    static func loadTasksChecked() throws -> [ArchiveTask] {
        queueLock.lock()
        defer { queueLock.unlock() }
        return try openDatabase().load()
    }

    static func loadTasks() -> [ArchiveTask] {
        do { return try loadTasksChecked() }
        catch {
            NSLog("FileMann queue read failed: %@", error.localizedDescription)
            return []
        }
    }

    static func saveTasksChecked(_ tasks: [ArchiveTask]) throws {
        queueLock.lock()
        defer { queueLock.unlock() }
        try openDatabase().save(tasks)
    }

    @discardableResult
    static func saveTasks(_ tasks: [ArchiveTask]) -> Bool {
        do {
            try saveTasksChecked(tasks)
            return true
        } catch {
            NSLog("FileMann queue write failed: %@", error.localizedDescription)
            return false
        }
    }

    /// A user-started batch remains eligible to resume when the user
    /// reopens FileMann after iOS stops the process. User Pause/Clear sets
    /// this false; it is not a background execution entitlement.
    static func shouldResumeArchive() -> Bool {
        UserDefaults.standard.bool(forKey: autoResumeKey)
    }

    static func setShouldResumeArchive(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: autoResumeKey)
    }

    static func loadSettings() -> SMBSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let value = try? JSONDecoder().decode(SMBSettings.self, from: data) else {
            return SMBSettings()
        }
        return value
    }

    static func saveSettings(_ settings: SMBSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: settingsKey)
    }

    static func loadLocations() -> [SourceLocation] {
        guard let data = UserDefaults.standard.data(forKey: locationsKey),
              let value = try? JSONDecoder().decode([SourceLocation].self, from: data) else {
            return []
        }
        return value
    }

    static func saveLocations(_ locations: [SourceLocation]) {
        guard let data = try? JSONEncoder().encode(locations) else { return }
        UserDefaults.standard.set(data, forKey: locationsKey)
    }

    static func loadDuplicates() -> [DuplicateCandidate] {
        guard let data = UserDefaults.standard.data(forKey: duplicatesKey),
              let value = try? JSONDecoder().decode([DuplicateCandidate].self, from: data) else {
            return []
        }
        return value
    }

    static func saveDuplicates(_ duplicates: [DuplicateCandidate]) {
        guard let data = try? JSONEncoder().encode(duplicates) else { return }
        UserDefaults.standard.set(data, forKey: duplicatesKey)
    }

    static func loadVerification() -> BatchVerification? {
        guard let data = UserDefaults.standard.data(forKey: verificationKey) else { return nil }
        return try? JSONDecoder().decode(BatchVerification.self, from: data)
    }

    static func saveVerification(_ verification: BatchVerification?) {
        guard let verification else {
            UserDefaults.standard.removeObject(forKey: verificationKey)
            return
        }
        guard let data = try? JSONEncoder().encode(verification) else { return }
        UserDefaults.standard.set(data, forKey: verificationKey)
    }
}
