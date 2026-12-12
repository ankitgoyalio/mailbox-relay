// MailboxValidation.swift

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

    struct Match: Codable {
        var primaryMatches = 0
        var secondaryMatches = 0
        var paired = false
        var outcome = "headerMismatch"
    }

    struct Report: Codable {
        let schemaVersion: Int
        let environment: String
        let deployment: DeploymentStamp?
        let reconnectEvidence: String?
        let fixtureBinding: String?
        let credentialFingerprint: String?
        let observedAt: Date
        let samples: [String: Match]
        let forwardedTransitions: [String]
        let forwardedExampleChangedMembership: Bool
        let preview: PreviewReport.Summary
        let passed: Bool

        var checksPassed: Bool {
            schemaVersion == 2 && passed && !forwardedExampleChangedMembership
                && forwardedTransitions == ["read", "unread"]
                && Set(samples.keys) == Set(DeliveryPath.allCases.map(\.rawValue))
                && samples.values.allSatisfy {
                    $0.paired && $0.outcome == "paired" && $0.primaryMatches == 1 && $0.secondaryMatches == 1
                }
        }
    }

    static func run(configuration: RelayConfiguration, configPath: String, planPath: String) async throws {
        let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        let plan = try Plan.load(from: planPath)
        let reconnectEvidence = try RelayState.readStatus(configuration: configuration, configPath: configPath).reconnectEvidence
        let mailboxes = try await GmailAccess.verify(configuration: configuration, inventoryConfigPath: configPath)
        // Bound the history read before inventorying. Never use the persisted poll checkpoint or queue.
        let batch: PrimaryHistoryBatch
        do {
            batch = try await mailboxes.primary.primaryHistory(after: plan.startHistoryId)
        } catch is GmailHistoryExpired {
            throw RelayFailure("Validation history expired. Capture a new validation checkpoint and repeat the known actions.")
        }

        // Take one exact-header inventory per mailbox, including Spam and Trash.
        // Reuse the Secondary snapshot for the samples and the mismatch preview.
        let clients = [mailboxes.primary, mailboxes.secondary]
        let scans = try await mapGmailReads(clients) { client in
            let profile = client.role == .primary ? mailboxes.primaryProfile : mailboxes.secondaryProfile
            let progress = ValidationProgress(role: client.role, total: profile.messagesTotal)
            return try await progress.scan(client, interval: configuration.fixture == nil ? .seconds(30) : .seconds(1))
        }
        try Task.checkCancellation()
        // One scan can finish hours before its peer. Check both accounts again
        // after the slower scan and refresh changed inventories before pairing.
        let inventories = try await mapGmailReads(Array(clients.enumerated())) { offset, client in
            let original = client.role == .primary ? mailboxes.primaryProfile : mailboxes.secondaryProfile
            let current: GmailProfile = try await client.get("profile")
            guard current.emailAddress.caseInsensitiveCompare(original.emailAddress) == .orderedSame else {
                throw RelayFailure("Mailbox changed during validation.")
            }
            if current.historyId == original.historyId { return scans[offset] }
            return try await client.mailboxInventory()
        }
        let (inventory, secondaryInventory) = (inventories[0], inventories[1])
        let secondaryByIdentity = secondaryInventory.reduce(into: [String: [GmailMessageMetadata]]()) { index, message in
            if case .valid(let identity) = message.identityHeader {
                index[identity.value, default: []].append(message)
            }
        }
        let index = try PrimaryIdentityIndex(inventory: inventory)
        let inventoryByID = Dictionary(uniqueKeysWithValues: inventory.map { ($0.id, $0) })
        var matches: [String: Match] = [:]
        var forwarded: String?
        for (path, sample) in plan.samples {
            let (match, primaryID) = try await check(
                sample, inventoryByID: inventoryByID, index: index, secondaryByIdentity: secondaryByIdentity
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
        let preview = try await PreviewReport.build(inventory: inventory, index: index) { identity in
            secondaryByIdentity[identity.value] ?? []
        }
        let passed = matches.values.allSatisfy(\.paired) && !changedMembership && transitions == ["read", "unread"]
        try printEvidence(Report(
            schemaVersion: 2,
            environment: configuration.fixture == nil ? "live" : "fixture",
            deployment: deployment,
            reconnectEvidence: reconnectEvidence,
            fixtureBinding: StateBinding(configuration: configuration).fixtureApprovalFingerprint,
            credentialFingerprint: mailboxes.credentialFingerprint,
            observedAt: Date(),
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
        secondaryByIdentity: [String: [GmailMessageMetadata]]
    ) async throws -> (Match, String?) {
        guard let identity = MessageIdentity(headerValue: sample.primaryMessageID),
              MessageIdentity(headerValue: sample.secondaryMessageID) == identity else {
            return (Match(), nil)
        }

        let primaryMatches = try index.gmailIDs(for: identity)
        let secondaryMatches = secondaryByIdentity[identity.value] ?? []
        let primary = primaryMatches.first.flatMap { inventoryByID[$0] }
        let outcome: String
        if primaryMatches.count > 1 || secondaryMatches.count > 1 {
            outcome = "ambiguous"
        } else if let primary {
            switch try await MessagePairing.resolve(
                primary: primary, primaryIDs: { _ in primaryMatches }, secondaryMatches: { _ in secondaryMatches }
            ) {
                case .paired: outcome = "paired"

                case .skipped(.excludedPrimary) where secondaryMatches.isEmpty, .skipped(.missingSecondary):
                    outcome = "noExactSecondaryMatch"

                case .skipped(.excludedPrimary), .skipped(.excludedSecondary): outcome = "excludedForSpamOrTrash"

                case .skipped(.ambiguousPrimary), .skipped(.ambiguousSecondary): outcome = "ambiguous"

                case .skipped(.missingHeader), .skipped(.unusableHeader): outcome = "noExactPrimaryMatch"
            }
        } else {
            outcome = "noExactPrimaryMatch"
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

func evidenceDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
}

func printEvidence(_ evidence: some Encodable, log: OperationalLog? = nil) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(evidence) + Data([10])
    if let log { try log.append(data) } else { FileHandle.standardOutput.write(data) }
}
