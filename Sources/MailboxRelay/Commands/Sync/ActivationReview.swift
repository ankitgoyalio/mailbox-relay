// ActivationReview.swift

import Foundation

enum ActivationReview {
    static func preview(configuration: RelayConfiguration, configPath: String) async throws {
        _ = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        try await RelayState.withStateLock(configuration: configuration, configPath: configPath) { state, _ in
            guard let state else { throw RelayFailure("Run setup before reviewing activation.") }
            let status = try state.status()
            guard !status.blocksSync else { throw RelayFailure("Finish reconnect before reviewing activation.") }
            guard status.progress.historyGap == nil else { throw RelayFailure(GapRecovery.guidance) }
            let initial = status.activation == nil
            let checkpoint = try initial ? state.initialCheckpoint() : status.progress.checkpoint
            guard let checkpoint else { throw RelayFailure("Missing sync checkpoint.") }
            let mailboxes = try await GmailAccess.verify(configuration: configuration, inventoryConfigPath: configPath)
            do {
                let review = try await snapshot(mailboxes, checkpoint: checkpoint)
                print(try await report(review, pendingUpdates: initial ? [] : status.pending))
                print("Preview only. Sync and approval are unchanged.")
            } catch is GmailHistoryExpired {
                throw RelayFailure("Primary history expired. No review is available. Run status and follow history gap recovery guidance.")
            }
        }
    }

    struct Snapshot {
        let primary: [GmailMessageMetadata]
        let secondary: [GmailMessageMetadata]
        let batch: PrimaryHistoryBatch
    }

    static func snapshot(_ mailboxes: VerifiedMailboxes, checkpoint: String) async throws -> Snapshot {
        var primaryStart = mailboxes.primaryProfile
        var secondaryStart = mailboxes.secondaryProfile
        // Bound retries on busy mailboxes. The replay checkpoint never moves with the review.
        for _ in 0..<3 {
            let batch = try await mailboxes.primary.primaryHistory(after: checkpoint)
            guard let end = UInt64(batch.checkpoint), let observed = UInt64(primaryStart.historyId),
                  end >= observed else { throw RelayFailure("Incomplete Primary history during activation.") }
            let secondary = try await mailboxes.secondary.mailboxInventory()
            let primary = try await mailboxes.primary.mailboxInventory()
            let primaryEnd: GmailProfile = try await mailboxes.primary.get("profile")
            let secondaryEnd: GmailProfile = try await mailboxes.secondary.get("profile")
            guard primaryEnd.emailAddress.lowercased() == primaryStart.emailAddress.lowercased(),
                  secondaryEnd.emailAddress.lowercased() == secondaryStart.emailAddress.lowercased(),
                  UInt64(secondaryEnd.historyId) != nil else {
                throw RelayFailure("Could not verify both mailboxes during activation review.")
            }
            if primaryEnd.historyId == batch.checkpoint, secondaryEnd.historyId == secondaryStart.historyId {
                return Snapshot(primary: primary, secondary: secondary, batch: batch)
            }
            primaryStart = primaryEnd
            secondaryStart = secondaryEnd
        }
        throw RelayFailure("Mailboxes kept changing during activation review. Retry when changes settle.")
    }

    static func report(_ snapshot: Snapshot, pendingUpdates: [PendingUpdate] = []) async throws -> String {
        let primary = snapshot.primary, secondary = snapshot.secondary
        // Project the queue without committing intake or starting missing-copy deadlines.
        var changed = Set(pendingUpdates.map(\.primaryID))
        for change in snapshot.batch.changes {
            switch change {
                case .readStatus(let id, _): changed.insert(id)

                case .deleted(let id): changed.remove(id)

                case .delivered: break
            }
        }
        let index = try PrimaryIdentityIndex(inventory: primary)
        let copies = secondary.reduce(into: [String: [GmailMessageMetadata]]()) { result, message in
            if case .valid(let identity) = message.identityHeader {
                result[identity.value, default: []].append(message)
            }
        }
        var pairs = 0, pending = 0, mismatches = 0, ambiguous = 0
        for message in primary {
            let result = try await MessagePairing.resolve(
                primary: message, primaryIDs: index.gmailIDs(for:), secondaryMatches: { copies[$0.value] ?? [] }
            )
            switch result {
                case .paired(let copy):
                    pairs += 1
                    if changed.contains(message.id) {
                        pending += 1
                    } else if message.isUnread != copy.isUnread {
                        mismatches += 1
                    }

                case .skipped(.missingSecondary):
                    if changed.contains(message.id) { pending += 1 }

                case .skipped(.ambiguousPrimary), .skipped(.ambiguousSecondary):
                    ambiguous += 1

                case .skipped: break
            }
        }
        return """
            Activation review
            Primary messages: \(primary.count)
            Secondary messages: \(secondary.count)
            Unique Message pairs: \(pairs)
            Pending updates: \(pending) (latest change per message, including missing copies)
            Skipped ambiguous matches: \(ambiguous)
            Pre-existing mismatches left alone: \(mismatches)
            \(AuthValidation.sampleGuidance)
            Later changes will sync automatically once approved. These counts are a snapshot.
            """
    }

    static func confirm(_ snapshot: Snapshot) async throws {
        let review = try await report(snapshot)
        try FileHandle.standardOutput.write(contentsOf: Data((review + "\nEnable sync? Type yes to approve: ").utf8))
        guard readLine() == "yes" else { throw RelayFailure("Activation canceled.") }
    }
}
