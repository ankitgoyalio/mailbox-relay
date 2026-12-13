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
            schemaVersion == 2 && passed && Self.validates(
                samples: samples, transitions: forwardedTransitions,
                changedMembership: forwardedExampleChangedMembership, preview: preview
            )
        }

        static func validates(
            samples: [String: Match], transitions: [String], changedMembership: Bool, preview: PreviewReport.Summary
        ) -> Bool {
            guard !changedMembership, transitions == ["read", "unread"],
                  samples.count == DeliveryPath.allCases.count else { return false }
            return DeliveryPath.allCases.allSatisfy { path in
                guard let match = samples[path.rawValue], match.primaryMatches == 1 else { return false }
                if match.paired {
                    return match.outcome == "paired" && match.secondaryMatches == 1
                }
                return path == .directWithFilter && match.outcome == "skippedAmbiguousSecondary"
                    && match.secondaryMatches > 1
                    && preview.pairingExceptions[PairingException.ambiguousSecondary.rawValue, default: 0] > 0
            }
        }
    }

    private static func validationHistory(_ primary: GmailClient, plan: Plan) async throws -> PrimaryHistoryBatch {
        do {
            return try await primary.primaryHistory(after: plan.startHistoryId)
        } catch is GmailHistoryExpired {
            throw ExpiredHistorySource(
                role: .primary, checkpoint: plan.startHistoryId,
                errorDescription: "Validation history expired. Capture a new validation checkpoint and repeat the known actions."
            )
        }
    }

    static func diagnoseTransitions(configuration: RelayConfiguration, configPath: String, planPath: String, previousAuth: String?) async throws {
        let plan = try Plan.load(from: planPath)
        let mailboxes = try await GmailAccess.verify(configuration: configuration, inventoryConfigPath: configPath)
        guard let sample = plan.samples[DeliveryPath.forwarded.rawValue],
              let identity = MessageIdentity(headerValue: sample.primaryMessageID),
              let cache = mailboxes.primary.inventoryCache else {
            throw RelayFailure("Missing forwarded Primary sample.")
        }
        let id = try cache.primarySampleID(for: identity, previousAuth: previousAuth)
        guard let message = try await mailboxes.primary.messageMetadata(id: id),
              case .valid(let header) = message.identityHeader, header == identity else {
            throw RelayFailure("Could not verify the cached forwarded Primary sample.")
        }
        let batch = try await validationHistory(mailboxes.primary, plan: plan)
        guard let end = UInt64(batch.checkpoint), let observed = UInt64(mailboxes.primaryProfile.historyId),
              end >= observed else {
            throw RelayFailure("Incomplete Primary history for the diagnostic.")
        }
        let (changedMembership, transitions) = forwardedChanges(batch, forwarded: id)
        guard !changedMembership, transitions == ["read", "unread"] else {
            throw RelayFailure("Expected exactly read → unread on the existing forwarded Primary sample.")
        }
        print("Primary history diagnostic only. Observed read → unread. Full validation is still required.")
    }

    private static func forwardedChanges(_ batch: PrimaryHistoryBatch, forwarded: String?) -> (Bool, [String]) {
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
        return (changedMembership, transitions)
    }

    static func run(configuration: RelayConfiguration, configPath: String, planPath: String) async throws {
        let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        let plan = try Plan.load(from: planPath)
        let reconnectEvidence = try RelayState.readStatus(configuration: configuration, configPath: configPath).reconnectEvidence
        let mailboxes = try await GmailAccess.verify(configuration: configuration, inventoryConfigPath: configPath)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            try state.beginInitialIndexing(at: mailboxes.primaryProfile.historyId)
            try state.recordValidationForStatus(passed: false)
        }
        let batch: PrimaryHistoryBatch

        // Take one exact-header inventory per mailbox, including Spam and Trash.
        // Reuse the Secondary snapshot for the samples and the mismatch preview.
        let clients = [mailboxes.primary, mailboxes.secondary]
        let interval: Duration = configuration.fixture == nil ? .seconds(30) : .seconds(1)
        let profiles = [mailboxes.primaryProfile, mailboxes.secondaryProfile]
        let progress = clients.indices.map { ValidationProgress(role: clients[$0].role, total: profiles[$0].messagesTotal) }
        let inventories: [[GmailMessageMetadata]]
        do {
            batch = try await validationHistory(mailboxes.primary, plan: plan)
            let scans = try await mapGmailReads(Array(clients.indices)) { i in
                try await progress[i].scan(clients[i], interval: interval)
            }
            try Task.checkCancellation()
            // One scan can finish hours before its peer. Recheck both before reporting completion.
            inventories = try await mapGmailReads(Array(clients.indices)) { i in
                try await progress[i].refresh(clients[i], original: profiles[i], scan: scans[i], interval: interval)
            }
        } catch let expired as ExpiredHistorySource where expired.role == .primary {
            try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
                guard try state.activation() == nil, try state.progress().historyGap == nil else { throw expired }
                let initial = try state.initialCheckpoint()
                if initial != expired.checkpoint {
                    // A scan or validation sample can have its own history position.
                    do {
                        _ = try await mailboxes.primary.primaryHistory(after: initial)
                        throw expired
                    } catch is GmailHistoryExpired {
                        // Only confirmed expiry of the original checkpoint stops activation.
                    }
                }
                try state.latchHistoryGap(expiredCheckpoint: initial)
            }
            throw RelayFailure(GapRecovery.guidance)
        }
        for i in clients.indices {
            await progress[i].complete(count: inventories[i].count)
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
                sample, path: path, inventoryByID: inventoryByID, index: index, secondaryByIdentity: secondaryByIdentity
            )
            matches[path] = match
            if path == DeliveryPath.forwarded.rawValue { forwarded = primaryID }
        }
        let (changedMembership, transitions) = forwardedChanges(batch, forwarded: forwarded)
        let preview = try await PreviewReport.build(inventory: inventory, index: index) { identity in
            secondaryByIdentity[identity.value] ?? []
        }.summary
        let passed = Report.validates(samples: matches, transitions: transitions, changedMembership: changedMembership, preview: preview)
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
            preview: preview,
            passed: passed
        ))
        guard passed else { throw RelayFailure("Mailbox validation did not pass. Review the reported results before activation.") }
        try await RelayState.withStateLock(configuration: configuration, configPath: configPath) { state, _ in
            try state?.recordValidationForStatus(passed: true)
        }
    }

    private static func check(
        _ sample: Sample,
        path: String,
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
        if primaryMatches.count > 1 {
            outcome = "ambiguous"
        } else if let primary {
            switch try await MessagePairing.resolve(
                primary: primary, primaryIDs: { _ in primaryMatches }, secondaryMatches: { _ in secondaryMatches }
            ) {
                case .paired: outcome = "paired"

                case .skipped(.excludedPrimary) where secondaryMatches.isEmpty, .skipped(.missingSecondary):
                    outcome = "noExactSecondaryMatch"

                case .skipped(.excludedPrimary), .skipped(.excludedSecondary): outcome = "excludedForSpamOrTrash"

                case .skipped(.ambiguousSecondary) where path == DeliveryPath.directWithFilter.rawValue:
                    outcome = "skippedAmbiguousSecondary"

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
