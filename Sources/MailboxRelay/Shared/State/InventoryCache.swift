// InventoryCache.swift

import Darwin
import Foundation

struct InventoryCache: Sendable {
    let log: OperationalLog
    private let path: String
    private let binding: String
    private let state: StateBinding
    private let deployment: DeploymentStamp?
    private let credentials: String?

    init(configuration: RelayConfiguration, configPath: String, credentials: String?) throws {
        log = OperationalLog(configuration: configuration, configPath: configPath)
        path = try RelayState.stateURL(configuration: configuration, configPath: configPath).path
        state = StateBinding(configuration: configuration)
        var deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        #if DEBUG && !MBRELAY_CONFIGURED
        if let fixture = configuration.fixture { deployment = fixture.inventoryDeployment }
        #endif
        self.credentials = credentials
        self.deployment = deployment
        binding = try Self.key(state, credentials, deployment?.identity)
    }

    private static func key(_ state: StateBinding, _ credentials: String?, _ deployment: DeploymentStamp.Identity?) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let fields = [state.primaryEmail, state.secondaryEmail, state.service, state.fixtureApprovalFingerprint ?? "",
                      credentials ?? "", try sha256(encoder.encode(deployment))]
        return sha256(Data(fields.joined(separator: "\0").utf8))
    }

    // A cached ID is a hint for a live metadata check, never proof of current uniqueness.
    func primarySampleID(for identity: MessageIdentity, previousAuth: String?) throws -> String {
        let sampleBinding = try previousAuth.map {
            try previousBinding(Self.previousAuthentication($0, fixture: state.fixtureApprovalFingerprint != nil))
        } ?? binding
        return try readInventory(.primary) { db in
            let ids = try db.query("""
                SELECT id FROM messages WHERE identity = ?
                AND EXISTS (SELECT 1 FROM scan WHERE binding = ? AND token IS NULL) LIMIT 2
                """, [identity.value, sampleBinding + MailboxRole.primary.rawValue]) { $0.text(0) }
            guard ids.count == 1, let id = ids[0], !id.isEmpty else {
                throw RelayFailure("Expected one forwarded sample in the bound Primary inventory.")
            }
            return id
        }
    }

    // Only suppress a repeat miss. A hit still needs a live uniqueness check.
    func secondaryStillMissing(_ identity: MessageIdentity, history: String) -> Bool {
        guard UInt64(history) != nil else { return false }
        return (try? readInventory(.secondary) { db in
            try db.query("""
                SELECT 1 FROM scan WHERE binding = ? AND history = ? AND token IS NULL
                AND NOT EXISTS (SELECT 1 FROM messages WHERE identity = ?)
                """, [binding + MailboxRole.secondary.rawValue, history, identity.value]) { _ in true }.first == true
        }) ?? false
    }

    private func readInventory<T>(_ role: MailboxRole, read: (SQLiteDatabase) throws -> T) throws -> T {
        let file = path + "." + role.rawValue + ".inventory"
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
        return try read(db)
    }

    func load(
        client: GmailClient, matching identity: MessageIdentity? = nil,
        progress: InventoryProgress? = nil
    ) async throws -> [GmailMessageMetadata] {
        let file = path + "." + client.role.rawValue + ".inventory"
        let lock = try RelayState.openPrivateFile(file + ".lock")
        defer { close(lock) }
        do {
            try RelayState.acquireLock(lock, wait: false)
        } catch is RelayBusy where identity != nil {
            // Sync must still prove uniqueness while validation owns the shared cache.
            return try await load(client, db: SQLiteDatabase(path: ":memory:"), matching: identity, progress: progress)
        }
        let descriptor = try RelayState.openPrivateFile(file)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw RelayFailure("Mailbox inventory requires private storage.")
        }
        // Only discard confirmed corruption under this mailbox's lock. A busy
        // database or an I/O error must leave completed pages intact.
        if info.st_size > 0, try !SQLiteDatabase(path: file).passesQuickCheck() {
            guard ftruncate(descriptor, 0) == 0 else {
                throw RelayFailure("Could not reset the damaged mailbox inventory.")
            }
        }
        let db = try SQLiteDatabase(path: file)
        do {
            return try await load(client, db: db, matching: identity, progress: progress)
        } catch is DamagedMetadata {
            try db.execute("DELETE FROM scan")
            return try await load(client, db: db, matching: identity, progress: progress)
        }
    }

    private struct DamagedMetadata: Error {}

    private func decode(_ json: String?, id: String?) throws -> GmailMessageMetadata {
        guard let json, let message = try? JSONDecoder().decode(GmailMessageMetadata.self, from: Data(json.utf8)),
              message.id == id else { throw DamagedMetadata() }
        return message
    }

    private func load(
        _ client: GmailClient, db: SQLiteDatabase, matching identity: MessageIdentity?, progress: InventoryProgress?
    ) async throws -> [GmailMessageMetadata] {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS scan (binding TEXT NOT NULL, history TEXT NOT NULL, token TEXT);
            CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, metadata TEXT NOT NULL, identity TEXT);
            CREATE INDEX IF NOT EXISTS by_identity ON messages(identity);
            CREATE TABLE IF NOT EXISTS tokens (token TEXT PRIMARY KEY);
            """)
        let key = binding + client.role.rawValue
        // A final page is resumable but cannot serve lookups until reconciliation succeeds.
        let pendingKey = key + ".pending"
        // A final validation refresh already measures the entire nested load.
        let phaseLog = client.indexingAttempts == nil ? log : nil
        var metrics = IndexingMetrics()
        var client = client
        if phaseLog != nil { client.indexingAttempts = metrics.attempts }
        defer { metrics.write(to: phaseLog, role: client.role) }
        var profile = try await currentProfile(client)
        var history = profile.historyId
        let saved = try db.query("SELECT history, token, binding FROM scan WHERE binding IN (?, ?)", [key, pendingKey]) {
            ($0.text(0), $0.text(1), $0.text(2))
        }.first
        var token = saved?.1
        if let anchor = saved?.0 {
            history = anchor
        } else {
            try db.execute("DELETE FROM scan; DELETE FROM messages; DELETE FROM tokens")
        }
        let reused = try count(db)
        metrics.resumed = token != nil
        metrics.reused = reused
        metrics.indexed = reused
        let needsScan = token != nil || saved == nil
        if needsScan {
            // A resumed listing must also be disjoint from every page saved by earlier workers.
            var listed = Set(try db.query("SELECT id FROM messages") { $0.text(0) ?? "" })
            await progress?(reused, reused, .scanning)
            repeat {
                let page: (messages: [GmailMessageMetadata], nextPageToken: String?)
                do {
                    page = try await client.inventoryPage(pageToken: token)
                } catch var error as GmailHTTPError where token != nil && [400, 404, 410].contains(error.statusCode) {
                    try db.execute("DELETE FROM scan")
                    error.willRebuildInventory = true
                    throw error
                }
                for message in page.messages {
                    guard !message.id.isEmpty, listed.insert(message.id).inserted else {
                        try db.execute("DELETE FROM scan")
                        throw RelayFailure("Invalid or repeated Gmail inventory ID for the \(client.role.name). Retry the scan.")
                    }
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
                    try save(page.messages, to: db)
                    try db.execute("DELETE FROM scan")
                    try db.run("INSERT INTO scan VALUES (?, ?, ?)", [pendingKey, history, token])
                }
                metrics.indexed = try count(db)
                if token != nil { await progress?(metrics.indexed, reused, .scanning) }
            } while token != nil
        }
        await progress?(metrics.indexed, reused, .refresh)
        metrics.completed = true
        metrics.write(to: phaseLog, role: client.role)
        metrics = IndexingMetrics(phase: "refresh")
        if phaseLog != nil { client.indexingAttempts = metrics.attempts }
        if needsScan {
            profile = try await currentProfile(client)
        }
        try await refresh(client, db: db, anchor: history, observed: profile.historyId)
        if needsScan || saved?.2 == pendingKey {
            if history != profile.historyId { profile = try await currentProfile(client) }
            guard try db.query("SELECT history FROM scan", decode: { $0.text(0) }) == [profile.historyId] else {
                throw RelayFailure("Gmail changed during inventory reconciliation. Retry later.")
            }
            if profile.messagesTotal != nil {
                try await verifyTotals(client, profile: profile, db: db, schema: "main", initialScan: true)
            }
            try db.run("UPDATE scan SET binding = ?", [key])
        }
        let sql = "SELECT metadata, id FROM messages" + (identity == nil ? "" : " WHERE identity = ?")
        let messages = try db.query(sql, identity.map { [$0.value] } ?? []) { row in
            try decode(row.text(0), id: row.text(1))
        }
        await progress?(messages.count, reused, .complete)
        metrics.completed = true
        return messages
    }

    private func currentProfile(_ client: GmailClient) async throws -> GmailProfile {
        let profile: GmailProfile = try await client.get("profile")
        let email = client.role == .primary ? state.primaryEmail : state.secondaryEmail
        guard profile.emailAddress.lowercased() == email, UInt64(profile.historyId) != nil else {
            throw RelayFailure("Could not verify the \(client.role.name) inventory profile.")
        }
        return profile
    }

    private func save(_ messages: [GmailMessageMetadata], to db: SQLiteDatabase, schema: String = "main") throws {
        let encoder = JSONEncoder()
        for message in messages {
            let identity: String? = if case .valid(let value) = message.identityHeader { value.value } else { nil }
            try db.run("INSERT OR REPLACE INTO \(schema).messages VALUES (?, ?, ?)", [
                message.id, String(decoding: try encoder.encode(message), as: UTF8.self), identity
            ])
        }
    }

    private func refresh(
        _ client: GmailClient, db: SQLiteDatabase, anchor: String, observed: String,
        schema: String = "main", carrying: Bool = false
    ) async throws {
        var current = observed
        var history = anchor
        // The scan anchor predates the first page, even when a different process
        // completed it. Re-read changed metadata, including non-UNREAD labels.
        var attempts = 0
        while current != history {
            guard attempts < 5 else {
                throw RelayFailure("The \(client.role.name) inventory kept changing. Retry later.")
            }
            attempts += 1
            let changes: (history: String, refresh: [String], deleted: Set<String>)
            do {
                changes = try await client.inventoryChanges(after: history)
            } catch is GmailHistoryExpired {
                if carrying { throw RelayFailure("Expired \(client.role.name) history. Cannot carry this inventory.") }
                try db.execute("DELETE FROM scan")
                throw ExpiredHistorySource(
                    role: client.role, checkpoint: history,
                    errorDescription: "Expired \(client.role.name) inventory history. Retry to rebuild the inventory."
                )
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
                let cached = try db.query("SELECT id FROM \(schema).messages") { $0.text(0) ?? "" }
                let expected = Set(cached).subtracting(removed).union(updated.map(\.id))
                let profile = try await currentProfile(client)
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
                      let total = profile.messagesTotal, total > 0, total <= listed.count else {
                    throw RelayFailure("Incomplete Gmail inventory listing for the \(client.role.name).")
                }
                let additions = try await mapGmailReads(Array(listed.subtracting(expected))) { id in
                    guard let message = try await client.messageMetadata(id: id) else {
                        throw RelayFailure("Incomplete metadata for the \(client.role.name) inventory.")
                    }
                    return message
                }
                updated.append(contentsOf: additions)
                try await verifyTotals(client, profile: profile, db: db, schema: schema, removing: removed, replacing: updated)
            } else {
                current = try await currentProfile(client).historyId
            }
            func publish() throws {
                for id in removed { try db.run("DELETE FROM \(schema).messages WHERE id = ?", [id]) }
                try save(updated, to: db, schema: schema)
                try db.run("UPDATE \(schema).scan SET history = ?", [changes.history])
            }
            if carrying { try publish() } else { try db.transaction(publish) }
            history = changes.history
        }
    }

    private func verifyTotals(
        _ client: GmailClient, profile: GmailProfile, db: SQLiteDatabase, schema: String,
        removing removed: Set<String> = [], replacing updated: [GmailMessageMetadata] = [], initialScan: Bool = false
    ) async throws {
        let failure = RelayFailure("Could not confirm a complete \(client.role.name) inventory. Retry later.")
        guard let total = profile.messagesTotal, total > 0 || (initialScan && total == 0) else { throw failure }
        let replaced = removed.union(updated.map(\.id))
        let cached = try db.query("SELECT id, metadata FROM \(schema).messages") { row -> GmailMessageMetadata? in
            guard let id = row.text(0), !id.isEmpty, let json = row.text(1) else { throw failure }
            if replaced.contains(id) { return nil }
            return try decode(json, id: id)
        }
        let messages = cached.compactMap { $0 } + updated
        // A profile may omit Spam and Trash. Even an exact count can mask
        // an omitted duplicate, so corroborate both label sets independently.
        var excluded = Set<String>()
        var labelsMatch = true
        for label in ["SPAM", "TRASH"] {
            let expected = Set(messages.filter { $0.labelIds?.contains(label) == true }.map(\.id))
            if try await client.currentInventoryIDs(label: label) != expected { labelsMatch = false }
            excluded.formUnion(expected)
        }
        let after = try await currentProfile(client)
        guard after.historyId == profile.historyId, after.messagesTotal == total else { throw failure }
        guard labelsMatch, total == messages.count || total == messages.count - excluded.count else {
            if initialScan { try db.execute("DELETE FROM scan") }
            throw failure
        }
    }

    private func count(_ db: SQLiteDatabase) throws -> Int {
        try db.query("SELECT count(*) FROM messages") { Int($0.text(0) ?? "") ?? 0 }.first ?? 0
    }
}

extension InventoryCache {
    static func carry(configuration: RelayConfiguration, configPath: String, evidencePath: String) async throws {
        let auth = try previousAuthentication(evidencePath, fixture: configuration.fixture != nil)
        _ = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        let verified = try await GmailAccess.verify(configuration: configuration, inventoryConfigPath: configPath)
        guard let cache = verified.primary.inventoryCache else { throw RelayFailure("Missing mailbox inventories.") }
        let prior = try cache.previousBinding(auth)
        try await cache.carry(verified, from: prior)
        print("Updated both development inventories. Full validation and fresh approval are still required.")
    }

    private static func previousAuthentication(_ evidencePath: String, fixture: Bool) throws -> LiveDeployment.Evidence {
        let invalid = RelayFailure("Expected private scheduled authentication evidence from the previous development binary.")
        guard RelayBuild.environment == "development",
              let data = try? LoginDeployment.readOwnedFile(evidencePath, forbiddenMode: 0o077),
              let auth = try? evidenceDecoder().decode(LiveDeployment.Evidence.self, from: data),
              auth.schemaVersion == 2, auth.environment == (fixture ? "fixture" : "live"),
              auth.processID > 1, auth.serviceUID == auth.deployment.loginUID, !auth.consoleAtLoginWindow,
              auth.profilesVerified, auth.verifiedScopes == LiveDeployment.scopes,
              UUID(uuidString: auth.deployment.bootSession) != nil,
              auth.deployment.executableSHA256.utf8.count == 64,
              auth.deployment.executableSHA256.allSatisfy(\.isHexDigit) else { throw invalid }
        return auth
    }

    private func previousBinding(_ auth: LiveDeployment.Evidence) throws -> String {
        let invalid = RelayFailure("Previous authentication does not match this development deployment and its grants.")
        guard var previous = deployment?.identity,
              previous.environment == "development", previous.executableSHA256 != auth.deployment.executableSHA256,
              auth.credentialFingerprint == (credentials ?? "") else { throw invalid }
        previous.executableSHA256 = auth.deployment.executableSHA256
        guard previous == auth.deployment.identity else { throw invalid }
        return try Self.key(state, credentials, previous)
    }

    private func carry(_ verified: VerifiedMailboxes, from prior: String) async throws {
        let files = [(verified.primary, "main"), (verified.secondary, "secondary")]
        var locks: [Int32] = []
        defer { for lock in locks { close(lock) } }
        for (client, _) in files {
            let file = path + "." + client.role.rawValue + ".inventory"
            let lock = try RelayState.openPrivateFile(file + ".lock", readOnly: true)
            locks.append(lock)
            try RelayState.acquireLock(lock, wait: false)
            let descriptor = try RelayState.openPrivateFile(file, readOnly: true)
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                throw RelayFailure("Mailbox inventory requires private storage.")
            }
        }

        // Both rollback journals participate in one commit, including history replay.
        let db = try SQLiteDatabase(path: path + ".primary.inventory")
        try db.run("ATTACH DATABASE ? AS secondary", [path + ".secondary.inventory"])
        try db.execute("BEGIN IMMEDIATE")
        do {
            var anchors: [String] = []
            for (client, schema) in files {
                let rows = try db.query("SELECT binding, history, token FROM \(schema).scan") { ($0.text(0), $0.text(1), $0.text(2)) }
                guard rows.count == 1, rows[0].0 == prior + client.role.rawValue, rows[0].2 == nil,
                      let anchor = rows[0].1, let id = UInt64(anchor), id > 0,
                      try !db.query("SELECT 1 FROM \(schema).messages LIMIT 1", decode: { _ in true }).isEmpty,
                      try db.query("PRAGMA \(schema).journal_mode", decode: { $0.text(0) }) == ["delete"] else {
                    throw RelayFailure("Expected a completed, matching \(client.role.name) inventory.")
                }
                anchors.append(anchor)
            }
            for ((client, schema), anchor) in zip(files, anchors) {
                let profile = try await currentProfile(client)
                try await refresh(client, db: db, anchor: anchor, observed: profile.historyId, schema: schema, carrying: true)
                let final = try await currentProfile(client)
                guard try db.query("SELECT history FROM \(schema).scan", decode: { $0.text(0) }) == [final.historyId] else {
                    throw RelayFailure("Gmail changed during inventory reconciliation. Retry later.")
                }
                try await verifyTotals(client, profile: final, db: db, schema: schema)
                try db.run("UPDATE \(schema).scan SET binding = ?", [binding + client.role.rawValue])
            }
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }
}
