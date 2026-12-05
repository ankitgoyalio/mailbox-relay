import SQLite3

final class PrimaryIdentityIndex {
    private let database: OpaquePointer

    init(inventory: [GmailMessageMetadata]) throws {
        // An empty filename gives SQLite a private, temporary database.
        var handle: OpaquePointer?
        let result = sqlite3_open("", &handle)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw RelayFailure("Could not open the temporary Primary mailbox identity index.")
        }
        database = handle
        try check(sqlite3_exec(database, """
            CREATE TABLE primary_identities (
                message_id TEXT NOT NULL,
                gmail_id TEXT NOT NULL,
                PRIMARY KEY (message_id, gmail_id)
            ) WITHOUT ROWID;
            BEGIN;
            """, nil, nil, nil))

        try withStatement("INSERT INTO primary_identities (message_id, gmail_id) VALUES (?, ?)") { statement in
            for message in inventory {
                guard case .valid(let identity) = message.identityHeader else { continue }
                try bind(identity.value, at: 1, to: statement)
                try bind(message.id, at: 2, to: statement)
                try check(sqlite3_step(statement), expecting: SQLITE_DONE)
                try check(sqlite3_reset(statement))
            }
        }
        try check(sqlite3_exec(database, "COMMIT", nil, nil, nil))
    }

    deinit { sqlite3_close(database) }

    func gmailIDs(for identity: MessageIdentity) throws -> [String] {
        try withStatement("SELECT gmail_id FROM primary_identities WHERE message_id = ? ORDER BY gmail_id") { statement in
            try bind(identity.value, at: 1, to: statement)
            var ids: [String] = []
            var result = sqlite3_step(statement)
            while result == SQLITE_ROW {
                ids.append(String(cString: sqlite3_column_text(statement, 0)))
                result = sqlite3_step(statement)
            }
            try check(result, expecting: SQLITE_DONE)
            return ids
        }
    }

    private func withStatement<Result>(_ sql: String, perform: (OpaquePointer) throws -> Result) throws -> Result {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &statement, nil))
        guard let statement else { throw RelayFailure("Could not prepare a Primary mailbox identity query.") }
        defer { sqlite3_finalize(statement) }
        return try perform(statement)
    }

    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try check(sqlite3_bind_text(statement, index, value, -1, transient))
    }

    private func check(_ result: Int32, expecting expected: Int32 = SQLITE_OK) throws {
        guard result == expected else {
            throw RelayFailure("Could not use the temporary Primary mailbox identity index (SQLite \(result)).")
        }
    }
}
