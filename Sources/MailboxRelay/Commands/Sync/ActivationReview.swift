// ActivationReview.swift

import Foundation

enum ActivationReview {
    static func confirm(
        primary: [GmailMessageMetadata], secondary: [GmailMessageMetadata], batch: PrimaryHistoryBatch
    ) async throws {
        // Project the queue without committing intake or starting missing-copy deadlines.
        var changed = Set<String>()
        for change in batch.changes {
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
        let review = """
            Activation review
            Primary messages: \(primary.count)
            Secondary messages: \(secondary.count)
            Unique Message pairs: \(pairs)
            Pending updates: \(pending) (latest change per message, including missing copies)
            Skipped ambiguous matches: \(ambiguous)
            Pre-existing mismatches left alone: \(mismatches)
            \(AuthValidation.sampleGuidance)
            Enable sync? Type yes to approve:
            """
        try FileHandle.standardOutput.write(contentsOf: Data((review + " ").utf8))
        guard readLine() == "yes" else { throw RelayFailure("Activation canceled.") }
    }
}
