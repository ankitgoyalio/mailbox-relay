import Foundation

struct MailboxValidation {
    private enum DeliveryPath: String, CaseIterable {
        case forwarded, directWithoutFilter, directWithFilter
    }

    private struct Sample: Decodable {
        let primaryMessageID: String
        let secondaryMessageID: String
    }

    private struct Plan: Decodable {
        let startHistoryId: String
        let samples: [String: Sample]

        static func load(from path: String) throws -> Self {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let plan = try? JSONDecoder().decode(Self.self, from: data),
                  UInt64(plan.startHistoryId) != nil,
                  Set(plan.samples.keys) == Set(DeliveryPath.allCases.map(\.rawValue)),
                  plan.hasDistinctSamples(\.primaryMessageID),
                  plan.hasDistinctSamples(\.secondaryMessageID) else {
                throw RelayFailure("Invalid validation plan. Supply a history checkpoint and three distinct, known delivery examples.")
            }
            return plan
        }

        private func hasDistinctSamples(_ header: KeyPath<Sample, String>) -> Bool {
            let identities = samples.values.compactMap { MessageIdentity(headerValue: $0[keyPath: header])?.value }
            return Set(identities).count == DeliveryPath.allCases.count
        }
    }

    private struct Match: Encodable {
        var primaryMatches = 0
        var secondaryMatches = 0
        var paired = false
        var outcome = "headerMismatch"
    }

    private struct Report: Encodable {
        let schemaVersion = 1
        let environment: String
        let deployment: DeploymentStamp?
        let observedAt = Date()
        let samples: [String: Match]
        let forwardedTransitions: [String]
        let forwardedExampleChangedMembership: Bool
        let preview: PreviewReport.Summary
        let passed: Bool
    }

    static func run(configuration: RelayConfiguration, configPath: String, planPath: String) async throws {
        let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        let plan = try Plan.load(from: planPath)
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        // Bound the history read before inventorying. Never use the persisted poll checkpoint or queue.
        let batch: PrimaryHistoryBatch
        do {
            batch = try await mailboxes.primary.primaryHistory(after: plan.startHistoryId)
        } catch is GmailHistoryExpired {
            throw RelayFailure("Validation history expired. Capture a new validation checkpoint and repeat the known actions.")
        }

        let inventory = try await mailboxes.primary.mailboxInventory()
        let index = try PrimaryIdentityIndex(inventory: inventory)
        let inventoryByID = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        var matches: [String: Match] = [:]
        var forwarded: String?
        for (path, sample) in plan.samples {
            let (match, primaryID) = try await check(
                sample, inventoryByID: inventoryByID, index: index, secondary: mailboxes.secondary
            )
            matches[path] = match
            if path == DeliveryPath.forwarded.rawValue { forwarded = primaryID }
        }
        var changedMembership = false
        var transitions: [String] = []
        for change in batch.changes {
            switch change {
            case .delivered(let id) where id == forwarded, .deleted(let id) where id == forwarded:
                changedMembership = true
            case .readStatus(let id, let isUnread) where id == forwarded:
                transitions.append(isUnread ? "unread" : "read")
            default:
                break
            }
        }
        let preview = try await PreviewReport.build(inventory: inventory, index: index, secondary: mailboxes.secondary)
        let passed = matches.values.allSatisfy(\.paired) && !changedMembership && transitions == ["read", "unread"]
        try printEvidence(Report(
            environment: configuration.fixture == nil ? "live" : "fixture",
            deployment: deployment,
            samples: matches,
            forwardedTransitions: transitions,
            forwardedExampleChangedMembership: changedMembership,
            preview: preview.summary,
            passed: passed
        ))
        guard passed else { throw RelayFailure("Mailbox validation did not pass. Review the reported results before activation.") }
    }

    private static func check(
        _ sample: Sample,
        inventoryByID: [String: GmailMessageMetadata],
        index: PrimaryIdentityIndex,
        secondary: GmailClient
    ) async throws -> (Match, String?) {
        guard let identity = MessageIdentity(headerValue: sample.primaryMessageID),
              MessageIdentity(headerValue: sample.secondaryMessageID) == identity else {
            return (Match(), nil)
        }

        let primaryMatches = try index.gmailIDs(for: identity)
        let secondaryMatches = try await secondary.exactMatches(for: identity)
        let primary = primaryMatches.first.flatMap { inventoryByID[$0] }
        let outcome: String
        if primaryMatches.count > 1 || secondaryMatches.count > 1 {
            outcome = "ambiguous"
        } else if primary == nil {
            outcome = "noExactPrimaryMatch"
        } else if secondaryMatches.isEmpty {
            outcome = "noExactSecondaryMatch"
        } else if primary?.isInSpamOrTrash == true || secondaryMatches.first?.isInSpamOrTrash == true {
            outcome = "excludedForSpamOrTrash"
        } else {
            outcome = "paired"
        }
        let match = Match(
            primaryMatches: primaryMatches.count,
            secondaryMatches: secondaryMatches.count,
            paired: outcome == "paired",
            outcome: outcome
        )
        return (match, match.paired ? primary?.id : nil)
    }

}

func printEvidence(_ evidence: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(evidence)
    FileHandle.standardOutput.write(data + Data([10]))
}
