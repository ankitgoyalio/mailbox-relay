import Foundation

enum FixtureApply {
    static func run(configuration: RelayConfiguration, configPath: String) async throws {
        guard let fixture = configuration.fixture else {
            throw RelayFailure("Apply requires a loopback Gmail fixture.")
        }
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            let status = try await SyncRun.run(state: state, at: fixture.now) {
                try await GmailAccess.verify(configuration: configuration)
            } setSecondaryUnread: { mailboxes, messageID, isUnread in
                try await mailboxes.secondary.setFixtureUnread(messageID: messageID, isUnread: isUnread)
            }
            status.printReport()
        }
    }
}

enum SyncRun {
    static func run(
        state: RelayState, at date: Date?,
        authorize: () async throws -> VerifiedMailboxes,
        setSecondaryUnread: (VerifiedMailboxes, String, Bool) async throws -> Void,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> RelayStatus {
        let mailboxes = try await HistoryIntake.poll(state: state, at: date, markRunSuccessful: false, authorize: authorize)
        try await PendingUpdateDrain.run(state: state, mailboxes: mailboxes, now: { date ?? Date() }) { id, isUnread in
            try await setSecondaryUnread(mailboxes, id, isUnread)
        }
        try state.markSuccessfulRun(at: date ?? Date())
        return try state.status()
    }
}

enum PendingUpdateDrain {
    // The caller holds the relay lock from history intake through the last write.
    static func run(
        state: RelayState,
        mailboxes: VerifiedMailboxes,
        now: () -> Date = Date.init,
        setSecondaryUnread: (_ messageID: String, _ isUnread: Bool) async throws -> Void,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        let progress = try state.progress()
        guard progress.historyGap == nil, progress.checkpoint != nil else {
            throw RelayFailure("Pending updates require a current Primary mailbox checkpoint without a History gap.")
        }

        var firstFailure: (any Error)?
        for update in try state.pendingUpdates() {
            let pairing: MessagePairing?
            do {
                pairing = try await pair(update, state: state, mailboxes: mailboxes)
                if case .paired(let secondary) = pairing {
                    try await setSecondaryUnread(secondary.id, update.isUnread)
                }
            } catch {
                firstFailure = firstFailure ?? error
                continue
            }

            switch pairing {
            case .none:
                try state.complete(update, outcome: .skipped, reason: "Primary message is no longer available")
            case .paired:
                try state.complete(update)
            case .skipped(.missingSecondary):
                let queuedAt = try Date(update.queuedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                if now().timeIntervalSince(queuedAt) >= 3_600 {
                    try state.complete(update, outcome: .unmatched)
                }
            case .skipped(let reason):
                try state.complete(update, outcome: .skipped, reason: reason.rawValue)
            }
        }
        if let firstFailure { throw firstFailure }
    }

    private static func pair(
        _ update: PendingUpdate,
        state: RelayState,
        mailboxes: VerifiedMailboxes,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> MessagePairing? {
        guard let primary = try await mailboxes.primary.messageMetadata(id: update.primaryID) else { return nil }
        return try await MessagePairing.resolve(
            primary: primary, primaryIDs: state.primaryIndex.gmailIDs(for:), secondary: mailboxes.secondary
        )
    }
}
