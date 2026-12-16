// HistoryIntake.swift

import Foundation

struct FreshCheckpoint {
    let historyID: String
    let inventory: [GmailMessageMetadata]

    static func capture(using mailboxes: VerifiedMailboxes) async throws -> Self {
        let historyID = mailboxes.primaryProfile.historyId
        guard UInt64(historyID) != nil else {
            throw RelayFailure("Gmail returned an invalid Primary mailbox history ID.")
        }
        let inventory = try await mailboxes.primary.mailboxInventory()
        return Self(historyID: historyID, inventory: inventory)
    }
}

enum HistoryIntake {
    @discardableResult
    static func poll(
        state: RelayState,
        at date: Date? = nil,
        markRunSuccessful: Bool = true,
        authorize: () async throws -> VerifiedMailboxes,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> VerifiedMailboxes {
        let progress = try state.progress()
        guard progress.historyGap == nil else { throw historyGapError() }
        let mailboxes = try await authorize()
        guard let checkpoint = progress.checkpoint else {
            let fresh = try await FreshCheckpoint.capture(using: mailboxes)
            try state.initialize(from: fresh, at: date ?? Date(), markRunSuccessful: markRunSuccessful)
            return mailboxes
        }

        let batch: PrimaryHistoryBatch
        do {
            batch = try await mailboxes.primary.primaryHistory(after: checkpoint)
        } catch is GmailHistoryExpired {
            try state.latchHistoryGap()
            throw historyGapError()
        }

        var deliveredIDs: Set<String> = []
        for change in batch.changes {
            switch change {
                case .delivered(let id): deliveredIDs.insert(id)

                case .deleted(let id): deliveredIDs.remove(id)

                case .readStatus: break
            }
        }
        var deliveries: [String: GmailMessageMetadata] = [:]
        for id in deliveredIDs.sorted() {
            deliveries[id] = try await mailboxes.primary.messageMetadata(id: id)
        }
        if deliveries.count != deliveredIDs.count {
            try await confirmMissingDeliveries(batch, deliveries: deliveries, indexedIDs: state.primaryIndex.allGmailIDs(), mailboxes: mailboxes)
        }
        try state.commit(batch, deliveries: deliveries, at: date ?? Date(), markRunSuccessful: markRunSuccessful)
        return mailboxes
    }

    // A 404 alone cannot rule out a duplicate. Require an independent listing
    // matching the entire projected index before committing any part of the batch.
    private static func confirmMissingDeliveries(
        _ batch: PrimaryHistoryBatch, deliveries: [String: GmailMessageMetadata],
        indexedIDs: Set<String>, mailboxes: VerifiedMailboxes
    ) async throws {
        var expected = indexedIDs
        for change in batch.changes {
            switch change {
                case .delivered(let id), .deleted(let id): expected.remove(id)

                case .readStatus: break
            }
        }
        expected.formUnion(deliveries.keys)
        let failure = RelayFailure("Could not confirm missing Primary deliveries against a stable Gmail inventory. Retry later.")
        let client = mailboxes.primary
        let start: GmailProfile = try await client.get("profile")
        guard start.historyId == batch.checkpoint, start.emailAddress == mailboxes.primaryProfile.emailAddress,
              let total = start.messagesTotal, total > 0,
              try await client.currentInventoryIDs() == expected else { throw failure }

        // Gmail profile totals may exclude Spam and Trash. Both still count for pairing.
        var excluded = Set<String>()
        for label in ["SPAM", "TRASH"] {
            let ids = try await client.currentInventoryIDs(label: label)
            guard ids.isSubset(of: expected),
                  deliveries.values.allSatisfy({ ids.contains($0.id) == ($0.labelIds?.contains(label) == true) }) else { throw failure }
            excluded.formUnion(ids)
        }
        let end: GmailProfile = try await client.get("profile")
        guard end.historyId == start.historyId, end.emailAddress == start.emailAddress, end.messagesTotal == total,
              total == expected.count || total == expected.count - excluded.count else { throw failure }
    }

    private static func historyGapError() -> RelayFailure {
        RelayFailure("History gap. Primary intake is paused. Run recovery-report to review Pending updates and read-status mismatches.")
    }
}
