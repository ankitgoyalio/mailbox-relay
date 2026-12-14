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
            // A 404 alone cannot prove a newly delivered duplicate is gone.
            deliveries[id] = try await mailboxes.primary.requiredMetadata(id: id)
        }
        try state.commit(batch, deliveries: deliveries, at: date ?? Date(), markRunSuccessful: markRunSuccessful)
        return mailboxes
    }

    private static func historyGapError() -> RelayFailure {
        RelayFailure("History gap. Primary intake is paused. Run recovery-report to review Pending updates and read-status mismatches.")
    }
}
