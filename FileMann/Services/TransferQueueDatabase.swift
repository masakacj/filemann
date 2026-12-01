import Foundation
import SQLite3

/// A single transactional queue. JSON remains the per-row serialization
/// format to retain compatibility with old ArchiveTask fields and bookmarks.
final class TransferQueueDatabase {
    enum StoreError: LocalizedError {
        case sqlite(String)
        case duplicateID
        case missingMigration
        var errorDescription: String? {
            switch self {
            case .sqlite(let message): return "任务数据库错误：" + message
            case .duplicateID: return "任务队列包含重复 ID，已停止写入"
            case .missingMigration: return "任务数据库尚未完成迁移"
            }
        }
    }

    private var db: OpaquePointer!
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(
            url.path, &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard code == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw StoreError.sqlite("无法打开数据库（\(code)）")
        }
        db = handle
        do {
            sqlite3_busy_timeout(db, 5000)
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            try execute("""
                CREATE TABLE IF NOT EXISTS archive_tasks (
                    id TEXT PRIMARY KEY NOT NULL,
                    position INTEGER NOT NULL,
                    payload BLOB NOT NULL
                )
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS queue_metadata (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                )
                """)
        } catch {
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    deinit { if let db { sqlite3_close(db) } }

    private func failure() -> StoreError {
        StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw failure()
        }
    }

    private func statement(_ sql: String) throws -> OpaquePointer {
        var result: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK,
              let result else { throw failure() }
        return result
    }

    var isMigrated: Bool {
        get throws {
            let query = try statement(
                "SELECT value FROM queue_metadata WHERE key='migration-v2'"
            )
            defer { sqlite3_finalize(query) }
            switch sqlite3_step(query) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure()
            }
        }
    }

    func load() throws -> [ArchiveTask] {
        guard try isMigrated else { throw StoreError.missingMigration }
        let query = try statement(
            "SELECT payload FROM archive_tasks ORDER BY position, id"
        )
        defer { sqlite3_finalize(query) }
        var tasks: [ArchiveTask] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return tasks }
            guard step == SQLITE_ROW,
                  let bytes = sqlite3_column_blob(query, 0) else {
                throw failure()
            }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
            tasks.append(try JSONDecoder().decode(ArchiveTask.self, from: data))
        }
    }

    /// Atomic migration or incremental snapshot. An interrupted write leaves
    /// the prior committed rows intact. No UserDefaults mirror is written.
    func save(_ tasks: [ArchiveTask], migrating: Bool = false) throws {
        guard Set(tasks.map(\.id)).count == tasks.count else {
            throw StoreError.duplicateID
        }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            let previous = try isMigrated ? load() : []
            let old = Dictionary(uniqueKeysWithValues: previous.enumerated().map {
                ($0.element.id, ($0.offset, $0.element))
            })
            let ids = Set(tasks.map(\.id))
            let remove = try statement("DELETE FROM archive_tasks WHERE id=?")
            defer { sqlite3_finalize(remove) }
            for row in previous where !ids.contains(row.id) {
                sqlite3_reset(remove)
                sqlite3_clear_bindings(remove)
                guard sqlite3_bind_text(remove, 1, row.id.uuidString, -1, transient) == SQLITE_OK,
                      sqlite3_step(remove) == SQLITE_DONE else { throw failure() }
            }
            let upsert = try statement("""
                INSERT INTO archive_tasks(id, position, payload) VALUES(?,?,?)
                ON CONFLICT(id) DO UPDATE SET position=excluded.position,
                    payload=excluded.payload
                """)
            defer { sqlite3_finalize(upsert) }
            for (position, task) in tasks.enumerated() {
                if let existing = old[task.id],
                   existing.0 == position && existing.1 == task { continue }
                let payload = try JSONEncoder().encode(task)
                sqlite3_reset(upsert)
                sqlite3_clear_bindings(upsert)
                guard sqlite3_bind_text(upsert, 1, task.id.uuidString, -1, transient) == SQLITE_OK,
                      sqlite3_bind_int64(upsert, 2, Int64(position)) == SQLITE_OK else {
                    throw failure()
                }
                let binding = payload.withUnsafeBytes {
                    sqlite3_bind_blob(upsert, 3, $0.baseAddress, Int32($0.count), transient)
                }
                guard binding == SQLITE_OK,
                      sqlite3_step(upsert) == SQLITE_DONE else { throw failure() }
            }
            if migrating {
                try execute("INSERT OR REPLACE INTO queue_metadata VALUES('migration-v2','1')")
            } else if !(try isMigrated) {
                throw StoreError.missingMigration
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
