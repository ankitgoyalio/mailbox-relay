// RelayState.swift

import Darwin
import Foundation

struct StateBinding {
    let primaryEmail: String
    let secondaryEmail: String
    let service: String
    let fixtureApprovalFingerprint: String?

    init(configuration: RelayConfiguration) {
        primaryEmail = configuration.primaryEmail.lowercased()
        secondaryEmail = configuration.secondaryEmail.lowercased()
        service = RelayBuild.environment + ":" + (configuration.fixture.map {
            "fixture:\($0.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
        } ?? "live:login")
        // Grant rotation invalidates fixture evidence, while the SQLite binding stays with the mailbox pair.
        if let fixture = configuration.fixture {
            let fields = [primaryEmail, secondaryEmail, service, fixture.primary?.accessToken ?? "", fixture.secondary?.accessToken ?? ""]
            fixtureApprovalFingerprint = sha256(Data(fields.joined(separator: "\0").utf8))
        } else {
            fixtureApprovalFingerprint = nil
        }
    }
}

struct RelayProgress {
    let checkpoint: String?
    let lastSuccessfulRun: String?
    let historyGap: String?

    static let empty = Self(checkpoint: nil, lastSuccessfulRun: nil, historyGap: nil)
}

struct RelayBusy: LocalizedError {
    var errorDescription: String? { "Relay busy. Check \(RelayBuild.command) status and try again later." }
}

enum IndexingStage: String {
    case verify, scan

    func event(_ detail: String) -> String { rawValue + ":" + detail }
}

struct PendingUpdate {
    let primaryID: String
    let isUnread: Bool
    let queuedAt: String
    let waitingForCopy: Bool
    var lookupStartedAt: String?

    func lookupDeadline() throws -> Date {
        guard let lookupStartedAt else { throw RelayFailure("Pending update lookup has not started.") }
        return try Date(lookupStartedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)).addingTimeInterval(3600)
    }
}

enum ApplyOutcome: String {
    case skipped
    case unmatched
}

struct RelayStatus {
    let progress: RelayProgress
    let pending: [PendingUpdate]
    var skipReasons: [String: Int] = [:]
    var unmatched = 0
    var activation: String? = nil
    var pause: String? = nil
    var rejectedGrant: MailboxRole? = nil
    var scheduledFailure: String? = nil
    var awaitingApproval = false
    var reconnectEvidence: String?
    var indexingID: String?
    var validationPassed = false
    var indexingProgress: [MailboxRole: IndexingProgress] = [:]
    enum Connection {
        case connected, interrupted, removing, disconnected, reconnecting(MailboxRole)
    }
    var connection = Connection.connected
    var blocksSync: Bool {
        if case .connected = connection { return false }
        return true
    }

    var syncDescription: String {
        if blocksSync || progress.historyGap != nil || rejectedGrant != nil || awaitingApproval { return "Sync: paused" }
        if indexingID != nil { return "Sync: paused during initial indexing" }
        if activation == nil, !indexingProgress.isEmpty {
            return validationPassed ? "Sync: paused pending approval" : "Sync: paused pending validation and approval"
        }
        return activation != nil && pause == nil ? "Sync: active" : "Sync: paused"
    }

    func printReport(showAge: Bool = false) {
        let health: String
        switch connection {
            case .interrupted: health = "Paused"

            case .removing: health = "Disconnecting"

            case .disconnected: health = "Disconnected"

            case .reconnecting: health = "Reconnecting"

            case .connected:
                health = if progress.historyGap != nil { "History gap" }
                else if rejectedGrant != nil { "Paused" }
                else if scheduledFailure != nil { "Failed" }
                else if indexingID != nil { "Indexing" }
                else if pause != nil || !indexingProgress.isEmpty { "Paused" }
                else if progress.checkpoint != nil { "Ready" }
                else { "Awaiting first poll" }
        }
        print("Environment: \(RelayBuild.environment)")
        print("Health: \(health)")
        print("Activation: \(blocksSync || awaitingApproval || activation == nil || pause != nil ? "inactive" : "active")")
        print(syncDescription)
        if !blocksSync {
            for role in MailboxRole.allCases {
                if let scan = indexingProgress[role] {
                    print(scan.report(for: role))
                } else if indexingID != nil {
                    print("\(role.rawValue.capitalized): waiting to scan")
                }
            }
        }
        if let pause { print("Pause: \(pause)") }
        if let rejectedGrant { print("Pause: \(RejectedGrant(role: rejectedGrant).localizedDescription)") }
        if let scheduledFailure { print("Scheduled sync failure: \(scheduledFailure)") }
        print("Checkpoint: \(progress.checkpoint ?? "none")")
        var lastRun = progress.lastSuccessfulRun ?? "none"
        if showAge, let timestamp = progress.lastSuccessfulRun,
           let date = try? Date(timestamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)), date <= Date() {
            lastRun += " (\(date.formatted(.relative(presentation: .numeric))))"
        }
        print("Last successful run: \(lastRun)")
        if let historyGap = progress.historyGap {
            print("History gap detected: \(historyGap)")
            print(GapRecovery.guidance)
        }
        print("\nCurrent queue")
        print("Pending updates: \(pending.count)")
        print("  Waiting for a Secondary copy: \(pending.filter(\.waitingForCopy).count)")
        for update in pending {
            var detail = "Queued for sync"
            if update.waitingForCopy, let deadline = try? update.lookupDeadline() {
                detail = "Waiting for a Secondary copy. Retry until \(deadline.ISO8601Format())"
            }
            print("\(update.primaryID)\t\(update.isUnread ? "unread" : "read")\t\(detail)")
        }

        print("\nCumulative outcomes")
        print("Skipped updates: \(skipReasons.values.reduce(0, +))")
        for reason in skipReasons.keys.sorted() {
            print("  \(reason): \(skipReasons[reason, default: 0])")
        }
        print("Unmatched updates: \(unmatched) (no confirmed match within one hour)")
    }
}

struct RelayState {
    private let database: SQLiteDatabase
    let primaryIndex: PrimaryIdentityIndex

    private init(database: SQLiteDatabase) {
        self.database = database
        primaryIndex = PrimaryIdentityIndex(database: database)
    }

    static func withExclusiveAccess<Value>(
        configuration: RelayConfiguration, configPath: String,
        operation: (Self) async throws -> Value
    ) async throws -> Value {
        try await withStateLock(configuration: configuration, configPath: configPath) { state, createState in
            if try state?.status().blocksSync == true {
                throw RelayFailure("Finish disconnect or reconnect before resuming.")
            }
            return try await operation(state ?? createState())
        }
    }

    static func withStateLock<Value>(
        configuration: RelayConfiguration, configPath: String,
        operation: (_ existingState: Self?, _ createState: () throws -> Self) async throws -> Value
    ) async throws -> Value {
        let file = try stateURL(configuration: configuration, configPath: configPath)
        let lock = try openPrivateFile(file.path + ".lock")
        defer { close(lock) }
        try acquireLock(lock)
        if configuration.fixture == nil {
            guard let data = try? LoginDeployment.readPrivateFile(configPath),
                  sha256(data) == configuration.sourceFingerprint else {
                throw RelayFailure("The relay configuration was removed or changed while waiting.")
            }
        }

        // Keep the lock across HTTP requests and independent SQLite transactions.
        func openDatabase() throws -> Self {
            try openState(at: file, binding: StateBinding(configuration: configuration))
        }
        let state = FileManager.default.fileExists(atPath: file.path) ? try openDatabase() : nil
        return try await operation(state, openDatabase)
    }

    static func withIdleRelay(configuration: RelayConfiguration, configPath: String, operation: () throws -> Void) throws {
        let file = try stateURL(configuration: configuration, configPath: configPath)
        let lock = try openPrivateFile(file.path + ".lock")
        defer { close(lock) }
        try acquireLock(lock, wait: false)
        try operation()
    }

    static func acquireLock(_ lock: Int32, wait: Bool = true) throws {
        while flock(lock, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            if !wait, errno == EWOULDBLOCK {
                throw RelayBusy()
            }
            guard errno == EINTR else { throw RelayFailure("Could not lock relay state.") }
        }

        // Uninstall unlinks the lock before releasing it. Waiters must not reopen deleted state.
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_nlink == 1, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG else { throw RelayFailure("Relay lock removed or unsafe.") }
    }

    private static func openState(at file: URL, binding: StateBinding) throws -> Self {
        close(try openPrivateFile(file.path))
        let state = try Self(database: SQLiteDatabase(path: file.path))
        try state.database.execute("PRAGMA foreign_keys = ON")
        try state.database.transaction {
            if try state.schemaVersion() == "0" {
                try state.createSchema(binding: binding)
            }
            try state.checkBinding(binding)
            if try state.schemaVersion() == "1" {
                try state.database.execute("""
                    ALTER TABLE pending_updates ADD COLUMN counterpart_missing INTEGER NOT NULL DEFAULT 0
                        CHECK (counterpart_missing IN (0, 1));
                    PRAGMA user_version = 2;
                    """)
            }
            if try state.schemaVersion() == "2" {
                try state.database.execute("""
                    ALTER TABLE relay_state ADD COLUMN initial_checkpoint TEXT;
                    PRAGMA user_version = 3;
                    """)
            }
            if try state.schemaVersion() == "3" {
                try state.database.execute("""
                    ALTER TABLE relay_state ADD COLUMN reviewed_gap TEXT;
                    PRAGMA user_version = 4;
                    """)
            }
            if try state.schemaVersion() == "4" {
                try state.database.execute("""
                    ALTER TABLE pending_updates ADD COLUMN lookup_started_at TEXT;
                    UPDATE pending_updates SET lookup_started_at = queued_at WHERE counterpart_missing = 1;
                    PRAGMA user_version = 5;
                    """)
            }
        }
        return state
    }

    static func readStatus(configuration: RelayConfiguration, configPath: String) throws -> RelayStatus {
        let file = try stateURL(configuration: configuration, configPath: configPath)
        let empty = RelayStatus(progress: .empty, pending: [])
        guard FileManager.default.fileExists(atPath: file.path) else { return empty }
        close(try openPrivateFile(file.path, readOnly: true))
        let state = try Self(database: SQLiteDatabase(path: file.path, readOnly: true))
        return try state.database.transaction {
            guard try state.schemaVersion() != "0" else { return empty }
            try state.checkBinding(StateBinding(configuration: configuration))
            return try state.status()
        }
    }

    func progress() throws -> RelayProgress {
        let rows = try database.query(
            "SELECT checkpoint, last_successful_run, history_gap FROM relay_state WHERE singleton = 1"
        ) { row in
            RelayProgress(checkpoint: row.text(0), lastSuccessfulRun: row.text(1), historyGap: row.text(2))
        }
        guard let progress = rows.first else { throw RelayFailure("Relay state is missing its checkpoint record.") }
        return progress
    }

    func pendingUpdates() throws -> [PendingUpdate] {
        // Read-only status can inspect older versions before the first writable migration.
        let version = try schemaVersion()
        let missing = version == "1" ? "0" : "counterpart_missing"
        let started = version == "5" ? "lookup_started_at" : "queued_at"
        return try database.query("SELECT primary_id, unread, queued_at, \(missing), \(started) FROM pending_updates ORDER BY primary_id") { row in
            guard let primaryID = row.text(0), let unread = row.text(1), let queuedAt = row.text(2) else {
                throw RelayFailure("Relay state contains an invalid Pending update.")
            }
            return PendingUpdate(primaryID: primaryID, isUnread: unread == "1", queuedAt: queuedAt, waitingForCopy: row.text(3) == "1", lookupStartedAt: row.text(4))
        }
    }

    func beginLookup(_ update: inout PendingUpdate, at date: Date) throws {
        guard update.lookupStartedAt == nil else { return }
        let started = Self.timestamp(date)
        try database.run("UPDATE pending_updates SET lookup_started_at = ? WHERE primary_id = ?", [started, update.primaryID])
        update.lookupStartedAt = started
    }

    func setCounterpartMissing(_ missing: Bool, for update: PendingUpdate) throws {
        try database.run("UPDATE pending_updates SET counterpart_missing = ? WHERE primary_id = ?", [missing ? "1" : "0", update.primaryID])
    }

    func complete(_ update: PendingUpdate, outcome: ApplyOutcome? = nil, reason: String? = nil) throws {
        try database.transaction {
            if let outcome {
                try database.execute("""
                    CREATE TABLE IF NOT EXISTS apply_outcomes (
                        primary_id TEXT NOT NULL,
                        queued_at TEXT NOT NULL,
                        outcome TEXT NOT NULL CHECK (outcome IN ('skipped', 'unmatched')),
                        reason TEXT
                    )
                    """)
                try database.run(
                    "INSERT INTO apply_outcomes (primary_id, queued_at, outcome, reason) VALUES (?, ?, ?, ?)",
                    [update.primaryID, update.queuedAt, outcome.rawValue, reason]
                )
            }
            try database.run("DELETE FROM pending_updates WHERE primary_id = ?", [update.primaryID])
        }
    }

    func status() throws -> RelayStatus {
        var report = try RelayStatus(
            progress: progress(), pending: pendingUpdates(), activation: activation(),
            rejectedGrant: rejectedGrant(), scheduledFailure: scheduledFailure()
        )
        if report.activation == nil, try indexingScheduled() {
            report.indexingID = try database.query("SELECT id FROM relay_indexing") { $0.text(0) }.first ?? nil
        }
        if report.activation == nil, try !database.query("SELECT 1 FROM sqlite_schema WHERE name = 'indexing_progress'", decode: { _ in true }).isEmpty {
            let scans = try database.query("SELECT role, snapshot, validated FROM indexing_progress") {
                ($0.text(0), $0.text(1), $0.text(2) == "1")
            }
            report.validationPassed = !scans.isEmpty && scans.allSatisfy { $0.2 }
            for (role, json, _) in scans {
                if let role, let mailbox = MailboxRole(rawValue: role), let json {
                    report.indexingProgress[mailbox] = try? JSONDecoder().decode(IndexingProgress.self, from: Data(json.utf8))
                }
            }
        }
        if try !database.query("SELECT 1 FROM sqlite_schema WHERE name = 'relay_reconnect'", decode: { _ in true }).isEmpty {
            report.awaitingApproval = true
            report.reconnectEvidence = try database.query("SELECT evidence FROM relay_reconnect") { $0.text(0) }.first ?? nil
            report.pause = report.reconnectEvidence == nil
                ? "Waiting for scheduled authentication of both mailboxes."
                : "Review fresh mailbox validation and renew activation approval."
        }
        if try enrollmentInterrupted() {
            report.connection = .interrupted
            report.pause = "Credential change interrupted. Run \(RelayBuild.command) reconnect for both mailboxes or disconnect."
        } else if try hasDisconnectProgress() {
            let missing = try MailboxRole.allCases.filter { try disconnectProgress($0).removed }
            report.scheduledFailure = nil
            if missing.count == MailboxRole.allCases.count {
                report.connection = .disconnected
                report.pause = "Run \(RelayBuild.command) reconnect to restore both mailboxes."
            } else if report.awaitingApproval, let role = missing.first {
                report.connection = .reconnecting(role)
                report.pause = "Run \(RelayBuild.command) reconnect \(role.rawValue) to restore the \(role.name)."
            } else {
                report.connection = .removing
                report.pause = "Run \(RelayBuild.command) disconnect to finish removing credentials."
            }
        }
        guard try !database.query(
            "SELECT 1 FROM sqlite_schema WHERE name = 'apply_outcomes'", decode: { _ in true }
        ).isEmpty else { return report }
        let counts = try database.query("SELECT outcome, COUNT(*), reason FROM apply_outcomes GROUP BY outcome, reason") {
            ($0.text(0), Int($0.text(1) ?? "") ?? 0, $0.text(2))
        }
        for (outcome, count, reason) in counts {
            switch outcome {
                case ApplyOutcome.skipped.rawValue:
                    let label = Self.skipLabel(reason)
                    report.skipReasons[label, default: 0] += count

                case ApplyOutcome.unmatched.rawValue: report.unmatched += count

                default: break
            }
        }
        return report
    }

    private static func skipLabel(_ reason: String?) -> String {
        if reason == "Primary message is no longer available" { return "Primary message unavailable" }
        switch reason.flatMap(PairingException.init(rawValue:)) {
            case .ambiguousPrimary: return "Ambiguous Primary match"

            case .ambiguousSecondary: return "Ambiguous Secondary match"

            case .excludedPrimary: return "Primary in Spam or Trash"

            case .excludedSecondary: return "Secondary in Spam or Trash"

            case .missingHeader: return "Missing Message-ID"

            case .unusableHeader: return "Unusable Message-ID"

            case .missingSecondary, nil: return "Other"
        }
    }

    private func rejectedGrant() throws -> MailboxRole? {
        guard try !database.query(
            "SELECT 1 FROM sqlite_schema WHERE name = 'rejected_grant'", decode: { _ in true }
        ).isEmpty else { return nil }
        return try database.query("SELECT role FROM rejected_grant") {
            MailboxRole(rawValue: $0.text(0) ?? "")
        }.first ?? nil
    }

    func clearRejectedGrant() throws {
        if try rejectedGrant() != nil { try database.execute("DELETE FROM rejected_grant; DROP TABLE IF EXISTS reconnect_notices") }
    }

    // A Primary failure can mask an earlier Secondary rejection. Keep the
    // unresolved mailbox visible without sending its notification twice.
    private func resolveRejectedGrants(_ replacing: [MailboxRole]) throws {
        guard let rejected = try rejectedGrant() else { return }
        if try !database.query("SELECT 1 FROM sqlite_schema WHERE name = 'reconnect_notices'", decode: { _ in true }).isEmpty {
            for role in replacing {
                try database.run("DELETE FROM reconnect_notices WHERE role = ?", [role.rawValue])
            }
            if let remaining = try database.query("SELECT role FROM reconnect_notices", decode: { $0.text(0) }).first {
                try database.run("UPDATE rejected_grant SET role = ?", [remaining])
                return
            }
        }
        if replacing.contains(rejected) { try clearRejectedGrant() }
    }

    // Claim delivery before invoking macOS so a denied or interrupted request cannot repeat on every run.
    func recordScheduledFailure(_ message: String, rejected: MailboxRole?) throws -> MailboxRole? {
        try database.transaction {
            try database.execute("""
                CREATE TABLE IF NOT EXISTS scheduled_sync_failure (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    message TEXT NOT NULL
                )
                """)
            if let rejected {
                try database.execute("CREATE TABLE IF NOT EXISTS rejected_grant (singleton INTEGER PRIMARY KEY, role TEXT NOT NULL)")
                try database.run("INSERT OR REPLACE INTO rejected_grant VALUES (1, ?)", [rejected.rawValue])
                try database.execute("DELETE FROM scheduled_sync_failure")
                try database.execute("CREATE TABLE IF NOT EXISTS reconnect_notices (role TEXT PRIMARY KEY)")
                // Scheduled verification refreshes Primary first. A rejected Secondary
                // therefore confirms Primary recovered, but the reverse is unknown.
                if rejected == .secondary {
                    try database.run("DELETE FROM reconnect_notices WHERE role = ?", [MailboxRole.primary.rawValue])
                }
                return try database.query(
                    "INSERT OR IGNORE INTO reconnect_notices VALUES (?) RETURNING role", [rejected.rawValue]
                ) { _ in rejected }.first
            }
            try database.run("""
                INSERT INTO scheduled_sync_failure (singleton, message) VALUES (1, ?)
                ON CONFLICT (singleton) DO UPDATE SET message = excluded.message
                """, [message])
            return nil
        }
    }

    func finishScheduledRun(at date: Date? = nil) throws {
        try database.transaction {
            try clearRejectedGrant()
            if let date { try markSuccessfulRun(at: date) }
            if try scheduledFailure() != nil {
                try database.execute("DELETE FROM scheduled_sync_failure")
            }
        }
    }

    private func scheduledFailure() throws -> String? {
        guard try !database.query(
            "SELECT 1 FROM sqlite_schema WHERE name = 'scheduled_sync_failure'", decode: { _ in true }
        ).isEmpty else { return nil }
        return try database.query("SELECT message FROM scheduled_sync_failure WHERE singleton = 1") {
            $0.text(0)
        }.first ?? nil
    }

    // Keep setup and disconnect from replacing or deleting each other's credentials.
    static func withEnrollment(
        configuration: RelayConfiguration, configPath: String, roles: [MailboxRole]? = nil,
        setupCheckpoint: String? = nil, save: () async throws -> Void
    ) async throws {
        try await withStateLock(configuration: configuration, configPath: configPath) { existing, createState in
            let hasProgress = try existing?.hasDisconnectProgress() == true
            let interrupted = try existing?.enrollmentInterrupted() == true
            guard roles != nil || hasProgress || interrupted else {
                try await save()
                if let setupCheckpoint { try (existing ?? createState()).scheduleIndexing(at: setupCheckpoint) }
                return
            }
            let state = try existing ?? createState()
            let replacing = roles ?? MailboxRole.allCases
            if replacing.count == 1 {
                let connection = try state.status().connection
                switch connection {
                    case .removing, .interrupted:
                        throw RelayFailure("Finish disconnect or reconnect both mailboxes after an interrupted credential change.")

                    case .connected, .reconnecting, .disconnected: break
                }
            }
            // Commit a separate marker before crossing the credential-store boundary.
            // A crash leaves sync blocked without destroying prior removal or approval evidence.
            try state.database.execute("CREATE TABLE IF NOT EXISTS relay_enrolling (marker INTEGER)")
            do {
                try await save()
            } catch {
                if !interrupted { try state.database.execute("DROP TABLE relay_enrolling") }
                throw error
            }
            try state.database.transaction {
                try state.database.execute("""
                    DROP TABLE relay_enrolling;
                    CREATE TABLE IF NOT EXISTS relay_reconnect (evidence TEXT);
                    DELETE FROM relay_reconnect;
                    INSERT INTO relay_reconnect VALUES (NULL);
                    """)
                if let setupCheckpoint { try state.scheduleIndexing(at: setupCheckpoint) }
                try state.resolveRejectedGrants(replacing)
                if hasProgress {
                    for role in replacing { try state.recordDisconnect(role, removed: false, revoked: false) }
                    if try MailboxRole.allCases.allSatisfy({ try !state.disconnectProgress($0).removed }) {
                        try state.database.execute("DROP TABLE relay_disconnect")
                    }
                }
            }
        }
    }

    func recordReconnectEvidence(_ evidence: String) throws {
        try database.run("UPDATE relay_reconnect SET evidence = ?", [evidence])
    }

    func finishReconnect() throws {
        try database.execute("DROP TABLE IF EXISTS relay_reconnect")
    }

    private func enrollmentInterrupted() throws -> Bool {
        try !database.query("SELECT 1 FROM sqlite_schema WHERE name = 'relay_enrolling'") { _ in true }.isEmpty
    }

    func requireRenewedApproval() throws {
        guard try !status().awaitingApproval else {
            throw RelayFailure("Renew activation approval after reconnecting before resuming.")
        }
    }

    private func hasDisconnectProgress() throws -> Bool {
        try !database.query("SELECT 1 FROM sqlite_schema WHERE name = 'relay_disconnect'") { _ in true }.isEmpty
    }

    private func prepareDisconnect() throws {
        try database.execute("""
            CREATE TABLE IF NOT EXISTS relay_disconnect (
                role TEXT PRIMARY KEY, removed INTEGER NOT NULL DEFAULT 0, revoked INTEGER NOT NULL DEFAULT 0
            );
            INSERT OR IGNORE INTO relay_disconnect(role) VALUES ('primary'), ('secondary');
            """)
        try finishReconnect()
    }

    func beginDisconnect() throws {
        try database.transaction {
            try prepareDisconnect()
            try finishIndexing()
            try database.execute("DROP TABLE IF EXISTS indexing_progress")
            if try enrollmentInterrupted() {
                try database.execute("UPDATE relay_disconnect SET removed = 0, revoked = 0; DROP TABLE relay_enrolling")
            }
            try clearRejectedGrant()
            // A renewed approval must reuse the existing index and checkpoint.
            if try activation() != nil { try setApproval("disconnected") }
        }
    }

    func disconnectProgress(_ role: MailboxRole) throws -> (removed: Bool, revoked: Bool) {
        let rows = try database.query("SELECT removed, revoked FROM relay_disconnect WHERE role = ?", [role.rawValue]) {
            ($0.text(0) == "1", $0.text(1) == "1")
        }
        guard let progress = rows.first else { throw RelayFailure("Missing disconnect progress.") }
        return progress
    }

    func recordDisconnect(_ role: MailboxRole, removed: Bool, revoked: Bool) throws {
        try database.run("UPDATE relay_disconnect SET removed = ?, revoked = ? WHERE role = ?",
                         [removed ? "1" : "0", revoked ? "1" : "0", role.rawValue])
    }

    func activation() throws -> String? {
        guard try !database.query(
            "SELECT 1 FROM sqlite_schema WHERE name = 'relay_activation'", decode: { _ in true }
        ).isEmpty else { return nil }
        return try database.query("SELECT approval FROM relay_activation WHERE singleton = 1") { $0.text(0) }.first ?? nil
    }

    private func setApproval(_ fingerprint: String) throws {
        try database.run("UPDATE relay_activation SET approval = ? WHERE singleton = 1", [fingerprint])
    }

    func renewApproval(_ fingerprint: String, inventory: [GmailMessageMetadata]) throws {
        // Preserve the checkpoint and queue so history accumulated during the pause is replayed.
        try database.transaction {
            // Pending updates reference these rows. Replay deletions from history after renewal.
            for message in inventory { try primaryIndex.upsert(message) }
            try setApproval(fingerprint)
        }
    }

    // Inventory refreshes and diagnostic polls must never move the start of setup replay.
    func beginInitialIndexing(at historyID: String) throws {
        guard UInt64(historyID) != nil else { throw RelayFailure("Gmail returned an invalid Primary mailbox history ID.") }
        guard try activation() == nil else { return }
        try database.run("UPDATE relay_state SET initial_checkpoint = ? WHERE initial_checkpoint IS NULL", [historyID])
    }

    func scheduleIndexing(at historyID: String) throws {
        guard try activation() == nil else { return }
        try beginInitialIndexing(at: historyID)
        if try !indexingScheduled() { try database.execute("DROP TABLE IF EXISTS indexing_progress") }
        try database.execute("CREATE TABLE IF NOT EXISTS relay_indexing (id TEXT NOT NULL)")
        try database.run("INSERT INTO relay_indexing SELECT ? WHERE NOT EXISTS (SELECT 1 FROM relay_indexing)", [UUID().uuidString])
    }

    private func indexingScheduled() throws -> Bool {
        try !database.query("SELECT 1 FROM sqlite_schema WHERE name = 'relay_indexing'") { _ in true }.isEmpty
    }

    func recordProgress(_ progress: IndexingProgress, role: MailboxRole, id: String) throws {
        let current = try status()
        guard current.indexingID == id else { return }
        var progress = progress
        // History refresh can add or delete messages without scanning another page.
        if progress.phase == .complete, let scan = current.indexingProgress[role], scan.phase == .refresh {
            progress.rate = scan.rate
        }
        try database.execute("""
            CREATE TABLE IF NOT EXISTS indexing_progress (
                role TEXT PRIMARY KEY, snapshot TEXT NOT NULL, validated INTEGER NOT NULL DEFAULT 0
            )
            """)
        let json = try JSONEncoder().encode(progress)
        try database.run("INSERT OR REPLACE INTO indexing_progress(role, snapshot) VALUES (?, ?)", [role.rawValue, String(decoding: json, as: UTF8.self)])
    }

    // This flag is only for status. Activation still verifies the supplied evidence.
    func recordValidationForStatus(passed: Bool) throws {
        if try !status().indexingProgress.isEmpty {
            try database.run("UPDATE indexing_progress SET validated = ?", [passed ? "1" : "0"])
        }
    }

    func claimIndexingNotice(_ event: String) throws -> Bool {
        try database.execute("CREATE TABLE IF NOT EXISTS indexing_notices (event TEXT PRIMARY KEY)")
        return try !database.query("INSERT OR IGNORE INTO indexing_notices VALUES (?) RETURNING event", [event]) { _ in true }.isEmpty
    }

    // Successful authentication resolves access failures, but a scan may still be blocked.
    func clearVerificationNotices() throws {
        guard try !database.query("SELECT 1 FROM sqlite_schema WHERE name = 'indexing_notices'", decode: { _ in true }).isEmpty else { return }
        try database.run("DELETE FROM indexing_notices WHERE event LIKE ?", [IndexingStage.verify.event("%")])
    }

    func finishIndexing() throws {
        try database.execute("DROP TABLE IF EXISTS relay_indexing; DROP TABLE IF EXISTS indexing_notices")
    }

    func initialCheckpoint() throws -> String {
        guard let checkpoint = try database.query("SELECT initial_checkpoint FROM relay_state", decode: { $0.text(0) }).first ?? nil else {
            throw RelayFailure("Missing initial checkpoint. Repeat mailbox validation before activation.")
        }
        return checkpoint
    }

    func activate(from fresh: FreshCheckpoint, approval: String) throws {
        try database.transaction {
            guard try activation() == nil else { throw RelayFailure("Sync is already active. Renew approval instead.") }
            try database.execute("""
                CREATE TABLE IF NOT EXISTS relay_activation (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    approval TEXT NOT NULL
                );
                DELETE FROM pending_updates;
                UPDATE relay_state SET last_successful_run = NULL WHERE singleton = 1;
                """)
            try installFreshCheckpoint(fresh, at: nil)
            try database.run("""
                INSERT INTO relay_activation (singleton, approval) VALUES (1, ?)
                """, [approval])
        }
    }

    func initialize(from fresh: FreshCheckpoint, at date: Date, markRunSuccessful: Bool) throws {
        try database.transaction {
            try installFreshCheckpoint(fresh, at: markRunSuccessful ? Self.timestamp(date) : nil)
        }
    }

    func recordRecoveryPreview(_ progress: RelayProgress) throws {
        try database.run("""
            UPDATE relay_state SET reviewed_gap = history_gap
            WHERE history_gap = ? AND checkpoint = ?
            """, [progress.historyGap, progress.checkpoint])
    }

    func requireInitialRecoveryPreview() throws {
        guard try activation() == nil else { return }
        if try !database.query("""
            SELECT 1 FROM relay_state WHERE initial_checkpoint IS NOT NULL AND reviewed_gap IS NOT history_gap
            """, decode: { _ in true }).isEmpty {
            throw RelayFailure("Run recovery-report to review this History gap before approving a fresh checkpoint.")
        }
    }

    func recover(from fresh: FreshCheckpoint, gap: String, expiredCheckpoint: String) throws -> Int {
        try database.transaction {
            let retirementTime = Self.timestamp()
            let count = try retirePendingUpdates(
                gap: gap, expiredCheckpoint: expiredCheckpoint, freshCheckpoint: fresh.historyID, at: retirementTime
            )
            try installFreshCheckpoint(fresh, at: retirementTime)
            if try activation() == nil {
                try database.run("UPDATE relay_state SET initial_checkpoint = ?", [fresh.historyID])
            }
            return count
        }
    }

    private func retirePendingUpdates(
        gap: String, expiredCheckpoint: String, freshCheckpoint: String, at timestamp: String
    ) throws -> Int {
        // Add the audit table on first use, including when recovering a pre-existing database.
        try database.execute("""
            CREATE TABLE IF NOT EXISTS retired_pending_updates (
                primary_id TEXT NOT NULL,
                unread INTEGER NOT NULL CHECK (unread IN (0, 1)),
                queued_at TEXT NOT NULL,
                history_gap TEXT NOT NULL,
                expired_checkpoint TEXT NOT NULL,
                fresh_checkpoint TEXT NOT NULL,
                retired_at TEXT NOT NULL
            );
            """)
        try database.run("""
            INSERT INTO retired_pending_updates (
                primary_id, unread, queued_at, history_gap, expired_checkpoint, fresh_checkpoint, retired_at
            )
            SELECT primary_id, unread, queued_at, ?, ?, ?, ? FROM pending_updates
            """, [gap, expiredCheckpoint, freshCheckpoint, timestamp])
        let count = try database.query("SELECT changes()") { $0.text(0).flatMap(Int.init) }.first ?? nil
        guard let count else { throw RelayFailure("Could not count retired Pending updates.") }
        try database.execute("DELETE FROM pending_updates")
        return count
    }

    private func installFreshCheckpoint(_ fresh: FreshCheckpoint, at timestamp: String?) throws {
        try primaryIndex.replace(with: fresh.inventory)
        try recordIntake(checkpoint: fresh.historyID, successfulAt: timestamp)
        try database.execute("UPDATE relay_state SET history_gap = NULL, reviewed_gap = NULL WHERE singleton = 1")
    }

    func commit(
        _ batch: PrimaryHistoryBatch, deliveries: [String: GmailMessageMetadata], at date: Date, markRunSuccessful: Bool
    ) throws {
        let timestamp = Self.timestamp(date)
        try database.transaction {
            for change in batch.changes {
                switch change {
                    case .delivered(let id):
                        if let message = deliveries[id] {
                            try primaryIndex.upsert(message)
                        } else {
                            try removePrimaryMessage(id)
                        }

                    case .deleted(let id):
                        try removePrimaryMessage(id)

                    case .readStatus(let id, let isUnread):
                        guard try primaryIndex.contains(gmailID: id) else { continue }
                        try database.run("""
                            INSERT INTO pending_updates (primary_id, unread, queued_at) VALUES (?, ?, ?)
                            ON CONFLICT (primary_id) DO UPDATE SET unread = excluded.unread, queued_at = excluded.queued_at,
                                counterpart_missing = 0, lookup_started_at = NULL
                            """, [id, isUnread ? "1" : "0", timestamp])
                }
            }
            try recordIntake(checkpoint: batch.checkpoint, successfulAt: markRunSuccessful ? timestamp : nil)
        }
    }

    func latchHistoryGap(expiredCheckpoint: String? = nil) throws {
        try database.run(
            "UPDATE relay_state SET history_gap = COALESCE(history_gap, ?), checkpoint = COALESCE(?, checkpoint) WHERE singleton = 1",
            [Self.timestamp(), expiredCheckpoint]
        )
    }

    private func removePrimaryMessage(_ id: String) throws {
        try database.run("DELETE FROM pending_updates WHERE primary_id = ?", [id])
        try primaryIndex.remove(gmailID: id)
    }

    func markSuccessfulRun(at date: Date) throws {
        try database.run("UPDATE relay_state SET last_successful_run = ? WHERE singleton = 1", [Self.timestamp(date)])
    }

    private func recordIntake(checkpoint: String, successfulAt timestamp: String?) throws {
        try database.run(
            "UPDATE relay_state SET checkpoint = ?, last_successful_run = COALESCE(?, last_successful_run) WHERE singleton = 1",
            [checkpoint, timestamp]
        )
    }

    private static func timestamp(_ date: Date = Date()) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func stateURL(configuration: RelayConfiguration, configPath: String) throws -> URL {
        if configuration.fixture == nil {
            try LoginDeployment.requireConfiguration(configuration, path: configPath)
            return URL(fileURLWithPath: configPath).appendingPathExtension("sqlite3")
        }
        let config = URL(fileURLWithPath: configPath).standardizedFileURL.resolvingSymlinksInPath()
        let file = if let path = configuration.statePath {
            URL(fileURLWithPath: path, relativeTo: config.deletingLastPathComponent()).absoluteURL
        } else {
            config.appendingPathExtension("sqlite3")
        }
        // Resolve the parent even when the database has not been created yet.
        let standardized = file.standardizedFileURL
        let resolved = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(standardized.lastPathComponent)
        guard !LoginDeployment.isInstalledPath(resolved) else {
            throw RelayFailure("Fixture state must be outside installed relay directories.")
        }
        return resolved
    }

    static func openPrivateFile(_ path: String, readOnly: Bool = false) throws -> Int32 {
        let access = readOnly ? O_RDONLY : O_RDWR | O_CREAT
        let descriptor = open(path, access | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw RelayFailure("Could not open relay state files. Check the state path and permissions.")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(descriptor)
            throw RelayFailure("Relay state requires regular files without hard links.")
        }
        return descriptor
    }

    private func schemaVersion() throws -> String? {
        try database.query("PRAGMA user_version") { $0.text(0) }.first ?? nil
    }

    private func createSchema(binding: StateBinding) throws {
        guard try database.query("SELECT name FROM sqlite_schema LIMIT 1", decode: { $0.text(0) }).isEmpty else {
            throw RelayFailure("The state path already contains an unrelated SQLite database.")
        }
        try primaryIndex.create()
        try database.execute("""
            CREATE TABLE relay_state (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                primary_email TEXT NOT NULL,
                secondary_email TEXT NOT NULL,
                service TEXT NOT NULL,
                checkpoint TEXT,
                last_successful_run TEXT,
                history_gap TEXT
            );
            CREATE TABLE pending_updates (
                primary_id TEXT PRIMARY KEY REFERENCES primary_identities(gmail_id),
                unread INTEGER NOT NULL CHECK (unread IN (0, 1)),
                queued_at TEXT NOT NULL,
                counterpart_missing INTEGER NOT NULL DEFAULT 0 CHECK (counterpart_missing IN (0, 1))
            ) WITHOUT ROWID;
            PRAGMA user_version = 2;
            """)
        try database.run("""
            INSERT INTO relay_state (singleton, primary_email, secondary_email, service) VALUES (1, ?, ?, ?)
            """, [binding.primaryEmail, binding.secondaryEmail, binding.service])
    }

    private func checkBinding(_ binding: StateBinding) throws {
        guard try ["1", "2", "3", "4", "5"].contains(schemaVersion()) else {
            throw RelayFailure("Unsupported relay SQLite schema version.")
        }
        let matching = try database.query("""
            SELECT 1 FROM relay_state WHERE singleton = 1 AND primary_email = ? AND secondary_email = ? AND service = ?
            """, [binding.primaryEmail, binding.secondaryEmail, binding.service]) { _ in true }
        guard !matching.isEmpty else {
            throw RelayFailure("Relay state belongs to a different mailbox pair or Gmail environment.")
        }
    }
}
