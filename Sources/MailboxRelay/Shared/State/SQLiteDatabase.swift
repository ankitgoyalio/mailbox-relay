// SQLiteDatabase.swift

import SQLite3

final class SQLiteDatabase {
    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
    }

    private let handle: OpaquePointer

    init(path: String = "", readOnly: Bool = false) throws {
        var database: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let result = sqlite3_open_v2(path, &database, flags, nil)
        guard result == SQLITE_OK, let database else {
            sqlite3_close(database)
            throw RelayFailure("Could not open relay SQLite storage (SQLite \(result)).")
        }
        handle = database
        sqlite3_busy_timeout(handle, 5000)
    }

    deinit { sqlite3_close(handle) }

    func passesQuickCheck() throws -> Bool {
        do {
            return try query("PRAGMA quick_check(1)") { $0.text(0) } == ["ok"]
        } catch {
            switch sqlite3_errcode(handle) {
                case SQLITE_CORRUPT, SQLITE_NOTADB: return false

                default: throw error
            }
        }
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    func run(_ sql: String, _ bindings: [String?]) throws {
        try withStatement(sql, bindings) { statement in
            try check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
    }

    func query<Value>(
        _ sql: String, _ bindings: [String?] = [], decode: (Row) throws -> Value
    ) throws -> [Value] {
        try withStatement(sql, bindings) { statement in
            var values: [Value] = []
            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                values.append(try decode(Row(statement: statement)))
                result = sqlite3_step(statement)
            }
            try check(result, expecting: SQLITE_DONE)
            return values
        }
    }

    func transaction<Value>(_ work: () throws -> Value) throws -> Value {
        try execute("BEGIN")
        do {
            let value = try work()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func withStatement<Value>(
        _ sql: String, _ bindings: [String?], work: (OpaquePointer) throws -> Value
    ) throws -> Value {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        guard let statement else { throw RelayFailure("Could not prepare a relay SQLite statement.") }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            if let value {
                try check(sqlite3_bind_text(statement, index, value, -1, transient))
            } else {
                try check(sqlite3_bind_null(statement, index))
            }
        }
        return try work(statement)
    }

    private func check(_ result: Int32, expecting expected: Int32 = SQLITE_OK) throws {
        if result == SQLITE_BUSY || result == SQLITE_LOCKED { throw RelayBusy() }
        guard result == expected else {
            throw RelayFailure("Could not use relay SQLite storage (SQLite \(result)).")
        }
    }
}
