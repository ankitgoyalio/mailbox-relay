// PrimaryIdentityIndex.swift

struct PrimaryIdentityIndex {
    private let database: SQLiteDatabase

    init(database: SQLiteDatabase) {
        self.database = database
    }

    init(inventory: [GmailMessageMetadata]) throws {
        self.init(database: try SQLiteDatabase())
        try database.transaction {
            try create()
            try replace(with: inventory)
        }
    }

    func create() throws {
        try database.execute("""
            CREATE TABLE primary_identities (
                gmail_id TEXT PRIMARY KEY,
                message_id TEXT
            ) WITHOUT ROWID;
            CREATE INDEX primary_message_id ON primary_identities (message_id);
            """)
    }

    func replace(with inventory: [GmailMessageMetadata]) throws {
        try database.execute("DELETE FROM primary_identities")
        for message in inventory {
            try upsert(message)
        }
    }

    func upsert(_ message: GmailMessageMetadata) throws {
        let identity: String? = if case .valid(let parsed) = message.identityHeader { parsed.value } else { nil }
        try database.run("""
            INSERT INTO primary_identities (gmail_id, message_id) VALUES (?, ?)
            ON CONFLICT (gmail_id) DO UPDATE SET message_id = excluded.message_id
            """, [message.id, identity])
    }

    func remove(gmailID: String) throws {
        try database.run("DELETE FROM primary_identities WHERE gmail_id = ?", [gmailID])
    }

    func allGmailIDs() throws -> Set<String> {
        try Set(database.query("SELECT gmail_id FROM primary_identities") { $0.text(0) ?? "" })
    }

    func contains(gmailID: String) throws -> Bool {
        try !database.query("SELECT 1 FROM primary_identities WHERE gmail_id = ?", [gmailID]) { _ in true }.isEmpty
    }

    func gmailIDs(for identity: MessageIdentity) throws -> [String] {
        try database.query(
            "SELECT gmail_id FROM primary_identities WHERE message_id = ? ORDER BY gmail_id", [identity.value]
        ) { $0.text(0) }.compactMap { $0 }
    }
}
