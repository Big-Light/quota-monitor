import Foundation
import SQLite3

enum Value {
    case number(Int64), string(String), null

    static func int<T: BinaryInteger>(_ value: T?) -> Value {
        value.map { .number(Int64($0)) } ?? .null
    }
    static func text(_ value: String?) -> Value { value.map { .string($0) } ?? .null }
}

struct SQLRow {
    let stmt: OpaquePointer

    func int(_ index: Int32) -> Int64 { sqlite3_column_int64(stmt, index) }
    func optionalInt(_ index: Int32) -> Int64? {
        sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : int(index)
    }
    func text(_ index: Int32) -> String? {
        guard let pointer = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: pointer)
    }
}

/// Connection-confined. All dynamic values go through bindings. Errors never include data or SQL.
final class Database {
    private let handle: OpaquePointer

    init(url: URL) throws {
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &connection, flags, nil) == SQLITE_OK, let db = connection else {
            sqlite3_close_v2(connection)
            throw MonitorError.storage
        }
        handle = db
        sqlite3_busy_timeout(db, 5000)
        guard let version = try rows("PRAGMA user_version", read: { $0.int(0) }).first else {
            throw MonitorError.storage
        }
        guard version <= 2 else { throw MonitorError.newerDatabase }
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
        if version == 0 { try createSchema() }
        if version == 1 {
            // Early builds marked one-second server jitter as a schedule adjustment.
            // Repair only the derived flag of open cycles. Raw samples and closed history are immutable.
            try transaction {
                try execute("""
                    UPDATE cycles SET quality=quality & ~4
                    WHERE end_hi IS NULL AND (quality & 4)!=0 AND original_reset IS NOT NULL
                    AND NOT EXISTS (
                        SELECT 1 FROM samples WHERE cycle=cycles.id AND abs(next_reset-original_reset)>60
                    )
                    """)
                try execute("PRAGMA user_version=2")
            }
        }
    }

    deinit { sqlite3_close_v2(handle) }

    private func createSchema() throws {
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS accounts (
                    scope TEXT PRIMARY KEY, synced INTEGER NOT NULL, plan TEXT NOT NULL,
                    credits INTEGER, allowed INTEGER, present INTEGER NOT NULL
                ) WITHOUT ROWID
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS cycles (
                    id INTEGER PRIMARY KEY, scope TEXT NOT NULL REFERENCES accounts(scope),
                    minutes INTEGER NOT NULL CHECK(minutes IN (300,10080)),
                    start_lo INTEGER, first_at INTEGER NOT NULL, original_reset INTEGER,
                    last_at INTEGER NOT NULL, next_reset INTEGER,
                    used INTEGER NOT NULL CHECK(used BETWEEN 0 AND 100),
                    peak INTEGER NOT NULL CHECK(peak BETWEEN used AND 100),
                    samples INTEGER NOT NULL CHECK(samples>0), plan TEXT NOT NULL, credits INTEGER,
                    cadence INTEGER NOT NULL, quality INTEGER NOT NULL,
                    end_hi INTEGER, reason TEXT CHECK(reason IN ('early','normal','unknown')),
                    evidence TEXT, pending TEXT,
                    CHECK(first_at<=last_at AND (start_lo IS NULL OR start_lo<=first_at)),
                    CHECK((end_hi IS NULL AND reason IS NULL AND evidence IS NULL) OR
                          (end_hi>last_at AND reason IS NOT NULL AND evidence IS NOT NULL)),
                    UNIQUE(scope,minutes,first_at)
                )
                """)
            try execute("""
                CREATE UNIQUE INDEX IF NOT EXISTS active_window ON cycles(scope,minutes) WHERE end_hi IS NULL
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS samples (
                    cycle INTEGER NOT NULL REFERENCES cycles(id), at INTEGER NOT NULL,
                    used INTEGER NOT NULL CHECK(used BETWEEN 0 AND 100), next_reset INTEGER,
                    cadence INTEGER NOT NULL, PRIMARY KEY(cycle, at)
                ) WITHOUT ROWID
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS alerts (key TEXT PRIMARY KEY, sent INTEGER NOT NULL) WITHOUT ROWID
                """)
            try execute("PRAGMA user_version=2")
        }
    }

    var insertedID: Int64 { sqlite3_last_insert_rowid(handle) }
    var changes: Int { Int(sqlite3_changes(handle)) }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func execute(_ sql: String, _ values: [Value] = []) throws {
        try each(sql, values) { _ in }
    }

    func rows<T>(_ sql: String, _ values: [Value] = [], read: (SQLRow) throws -> T) throws -> [T] {
        var results: [T] = []
        try each(sql, values) { results.append(try read($0)) }
        return results
    }

    func each(_ sql: String, _ values: [Value], read: (SQLRow) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            throw MonitorError.storage
        }
        defer { sqlite3_finalize(stmt) }
        guard values.count == sqlite3_bind_parameter_count(stmt) else { throw MonitorError.storage }
        for (i, value) in values.enumerated() {
            let index = Int32(i + 1)
            let status: Int32
            switch value {
            case let .number(n): status = sqlite3_bind_int64(stmt, index, n)
            case let .string(s):
                status = sqlite3_bind_text(stmt, index, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .null: status = sqlite3_bind_null(stmt, index)
            }
            guard status == SQLITE_OK else { throw MonitorError.storage }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try read(SQLRow(stmt: stmt))
            case SQLITE_DONE: return
            default: throw MonitorError.storage
            }
        }
    }
}
