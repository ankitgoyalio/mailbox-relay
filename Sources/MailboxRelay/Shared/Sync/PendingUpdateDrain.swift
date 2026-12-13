// PendingUpdateDrain.swift

import Foundation

struct PrimaryHistoryAdvanced: LocalizedError {
    var errorDescription: String? {
        "Primary mailbox history advanced during pairing. Pending updates will retry after fresh history intake."
    }
}

enum SyncRun {
    static func run(
        state: RelayState, at date: Date?,
        authorize: () async throws -> VerifiedMailboxes,
        setSecondaryUnread: (VerifiedMailboxes, String, Bool) async throws -> Void,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        let mailboxes = try await HistoryIntake.poll(state: state, at: date, markRunSuccessful: false, authorize: authorize)
        try await PendingUpdateDrain.run(state: state, mailboxes: mailboxes, now: { date ?? Date() }) { id, isUnread in
            try await setSecondaryUnread(mailboxes, id, isUnread)
        }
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
        guard progress.historyGap == nil, let checkpoint = progress.checkpoint.flatMap(UInt64.init) else {
            throw RelayFailure("Pending updates require a current Primary mailbox checkpoint without a History gap.")
        }

        var firstFailure: (any Error)?
        for var update in try state.pendingUpdates() {
            try state.beginLookup(&update, at: now())
            let pairing: MessagePairing
            do {
                guard let primary = try await mailboxes.primary.messageMetadata(id: update.primaryID) else {
                    try state.complete(update, outcome: .skipped, reason: "Primary message is no longer available")
                    continue
                }
                // A cached miss may defer a retry, never authorize a write or retire an update.
                if update.waitingForCopy, !primary.isInSpamOrTrash, case .valid(let identity) = primary.identityHeader,
                   try state.primaryIndex.gmailIDs(for: identity) == [primary.id],
                   mailboxes.secondary.inventoryCache?.secondaryStillMissing(identity, history: mailboxes.secondaryProfile.historyId) == true,
                   try now() < update.lookupDeadline() {
                    continue
                }
                pairing = try await MessagePairing.resolve(
                    primary: primary, primaryIDs: state.primaryIndex.gmailIDs(for:),
                    secondaryMatches: mailboxes.secondary.exactMatches(for:)
                )
            } catch {
                if error is RejectedGrant { throw error }
                firstFailure = firstFailure ?? error
                continue
            }

            switch pairing {
                case .paired(let secondary):
                    if update.waitingForCopy {
                        guard try now() < update.lookupDeadline() else {
                            try state.complete(update, outcome: .unmatched)
                            continue
                        }
                        // Persist discovery before any further network call. Write retries still recheck the pair.
                        try state.setCounterpartMissing(false, for: update)
                    }
                    // Recheck after both mailbox lookups. Gmail has no atomic guard across accounts.
                    let profile: GmailProfile = try await mailboxes.primary.get("profile")
                    guard let current = UInt64(profile.historyId), current >= checkpoint else {
                        throw RelayFailure("Could not confirm the current Primary mailbox history checkpoint before writing.")
                    }
                    guard current == checkpoint else { throw PrimaryHistoryAdvanced() }
                    do {
                        try await setSecondaryUnread(secondary.id, update.isUnread)
                    } catch {
                        if error is RejectedGrant { throw error }
                        firstFailure = firstFailure ?? error
                        continue
                    }
                    try state.complete(update)

                case .skipped(.missingSecondary):
                    if try now() >= update.lookupDeadline() {
                        try state.complete(update, outcome: .unmatched)
                    } else {
                        try state.setCounterpartMissing(true, for: update)
                    }

                case .skipped(let reason):
                    try state.complete(update, outcome: .skipped, reason: reason.rawValue)
            }
        }
        if let firstFailure { throw firstFailure }
    }
}
