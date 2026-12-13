// InventoryCache.swift

import Darwin
import Foundation

struct InventoryCache: Sendable {
    private let path: String
    private let binding: String
    private let state: StateBinding

    init(configuration: RelayConfiguration, configPath: String, credentials: String?) throws {
        path = try RelayState.stateURL(configuration: configuration, configPath: configPath).path
        state = StateBinding(configuration: configuration)
        var deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        #if DEBUG && !MBRELAY_CONFIGURED
        if let fixture = configuration.fixture { deployment = fixture.inventoryDeployment }
        #endif
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let fields = [state.primaryEmail, state.secondaryEmail, state.service, state.fixtureApprovalFingerprint ?? "",
                      credentials ?? "", try sha256(encoder.encode(deployment?.identity))]
        binding = sha256(Data(fields.joined(separator: "\0").utf8))
    }

    // A cached ID is a hint for a live metadata check, never proof of current uniqueness.
    func primarySampleID(for identity: MessageIdentity) throws -> String {
        let file = path + "." + MailboxRole.primary.rawValue + ".inventory"
        let lock = try RelayState.openPrivateFile(file + ".lock", readOnly: true)
        defer { close(lock) }
        try RelayState.acquireLock(lock, wait: false)
        let descriptor = try RelayState.openPrivateFile(file, readOnly: true)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw RelayFailure("Mailbox inventory requires private storage.")
        }
        let db = try SQLiteDatabase(path: file, readOnly: true)
        let ids = try db.query("""
            SELECT id FROM messages WHERE identity = ?
            AND EXISTS (SELECT 1 FROM scan WHERE binding = ? AND token IS NULL) LIMIT 2
            """, [identity.value, binding + MailboxRole.primary.rawValue]) { $0.text(0) }
        guard ids.count == 1, let id = ids[0], !id.isEmpty else {
            throw RelayFailure("Expected one forwarded sample in the bound Primary inventory.")
        }
        return id
    }

    func load(
        client: GmailClient, matching identity: MessageIdentity? = nil,
        progress: InventoryProgress? = nil
    ) async throws -> [GmailMessageMetadata] {
        let file = path + "." + client.role.rawValue + ".inventory"
        let lock = try RelayState.openPrivateFile(file + ".lock")
        defer { close(lock) }
        try RelayState.acquireLock(lock, wait: false)
        let descriptor = try RelayState.openPrivateFile(file)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw RelayFailure("Mailbox inventory requires private storage.")
        }
        let db = try SQLiteDatabase(path: file)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS scan (binding TEXT NOT NULL, history TEXT NOT NULL, token TEXT);
            CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, metadata TEXT NOT NULL, identity TEXT);
            CREATE INDEX IF NOT EXISTS by_identity ON messages(identity);
            CREATE TABLE IF NOT EXISTS tokens (token TEXT PRIMARY KEY);
            """)
        let key = binding + client.role.rawValue
        func currentProfile() async throws -> GmailProfile {
            let profile: GmailProfile = try await client.get("profile")
            let email = client.role == .primary ? state.primaryEmail : state.secondaryEmail
            guard profile.emailAddress.lowercased() == email, UInt64(profile.historyId) != nil else {
                throw RelayFailure("Could not verify the \(client.role.name) inventory profile.")
            }
            return profile
        }
        func save(_ messages: [GmailMessageMetadata]) throws {
            let encoder = JSONEncoder()
            for message in messages {
                let identity: String? = if case .valid(let value) = message.identityHeader { value.value } else { nil }
                try db.run("INSERT OR REPLACE INTO messages VALUES (?, ?, ?)", [
                    message.id, String(decoding: try encoder.encode(message), as: UTF8.self), identity
                ])
            }
        }
        var current = try await currentProfile().historyId
        var history = current
        let saved = try db.query("SELECT history, token FROM scan WHERE binding = ?", [key]) { ($0.text(0), $0.text(1)) }.first
        var token = saved?.1
        if let anchor = saved?.0 {
            history = anchor
        } else {
            try db.execute("DELETE FROM scan; DELETE FROM messages; DELETE FROM tokens")
        }
        let reused = try count(db)
        await progress?(reused, reused)
        if token != nil || saved == nil {
            repeat {
                let page: (messages: [GmailMessageMetadata], nextPageToken: String?)
                do {
                    page = try await client.inventoryPage(pageToken: token)
                } catch let error as GmailHTTPError where token != nil && [400, 404, 410].contains(error.statusCode) {
                    try db.execute("DELETE FROM scan")
                    throw error
                }
                token = page.nextPageToken
                if let token, try token.isEmpty || (db.query("SELECT 1 FROM tokens WHERE token = ?", [token]) { _ in true }).first != nil {
                    try db.execute("DELETE FROM scan")
                    throw RelayFailure("Invalid Gmail inventory page token.")
                }
                try db.transaction {
                    if let token {
                        try db.run("INSERT INTO tokens VALUES (?)", [token])
                    }
                    try save(page.messages)
                    try db.execute("DELETE FROM scan")
                    try db.run("INSERT INTO scan VALUES (?, ?, ?)", [key, history, token])
                }
                await progress?(try count(db), reused)
            } while token != nil
            current = try await currentProfile().historyId
        }
        // The scan anchor predates the first page, even when a different process
        // completed it. Re-read changed metadata, including non-UNREAD labels.
        while current != history {
            let changes: (history: String, refresh: [String], deleted: Set<String>)
            do {
                changes = try await client.inventoryChanges(after: history)
            } catch is GmailHistoryExpired {
                try db.execute("DELETE FROM scan")
                throw RelayFailure("Expired \(client.role.name) inventory history. Retry to rebuild the inventory.")
            }
            guard let end = UInt64(changes.history), let observed = UInt64(current), end >= observed,
                  let start = UInt64(history), end > start else {
                throw RelayFailure("Incomplete history for the \(client.role.name) inventory.")
            }
            let fetched = try await mapGmailReads(changes.refresh) { try await client.messageMetadata(id: $0) }
            var updated = fetched.compactMap { $0 }
            var removed = changes.deleted
            if updated.count != changes.refresh.count {
                let missing = Set(changes.refresh).subtracting(updated.map(\.id))
                let listed = try await client.currentInventoryIDs()
                guard listed.isDisjoint(with: missing) else {
                    throw RelayFailure("Incomplete metadata for the \(client.role.name) inventory.")
                }
                removed.formUnion(missing)
                let cached = try db.query("SELECT id FROM messages") { $0.text(0) ?? "" }
                let expected = Set(cached).subtracting(removed).union(updated.map(\.id))
                let additions = try await mapGmailReads(Array(listed.subtracting(expected))) { id in
                    guard let message = try await client.messageMetadata(id: id) else {
                        throw RelayFailure("Incomplete metadata for the \(client.role.name) inventory.")
                    }
                    return message
                }
                let profile = try await currentProfile()
                // Pagination can straddle a delivery or deletion. Replay the original
                // anchor before publishing any part of a moving listing.
                current = profile.historyId
                if current != changes.history {
                    guard let next = UInt64(current), next > end else {
                        throw RelayFailure("Invalid history for the \(client.role.name) inventory.")
                    }
                    continue
                }
                guard expected.isSubset(of: listed), listed.isDisjoint(with: changes.deleted),
                      profile.messagesTotal == nil || profile.messagesTotal == listed.count else {
                    throw RelayFailure("Incomplete Gmail inventory listing for the \(client.role.name).")
                }
                updated.append(contentsOf: additions)
            } else {
                current = try await currentProfile().historyId
            }
            try db.transaction {
                for id in removed { try db.run("DELETE FROM messages WHERE id = ?", [id]) }
                try save(updated)
                try db.run("UPDATE scan SET history = ?", [changes.history])
            }
            history = changes.history
        }
        let sql = "SELECT metadata FROM messages" + (identity == nil ? "" : " WHERE identity = ?")
        return try db.query(sql, identity.map { [$0.value] } ?? []) { row in
            try JSONDecoder().decode(GmailMessageMetadata.self, from: Data((row.text(0) ?? "").utf8))
        }
    }

    private func count(_ db: SQLiteDatabase) throws -> Int {
        try db.query("SELECT count(*) FROM messages") { Int($0.text(0) ?? "") ?? 0 }.first ?? 0
    }
}
