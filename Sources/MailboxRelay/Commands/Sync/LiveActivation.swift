// LiveActivation.swift

import Darwin
import Foundation

struct LiveApproval {
    private static let invalid = RelayFailure("Live sync requires a protected operator approval with successful evidence for this deployment.")

    struct CloudDigestContext: Decodable {
        let usesSeparateGmailConnection: Bool
        let hasNoRelayHostAccess: Bool
        let hasNoRelayCredentials: Bool

        var isolated: Bool {
            usesSeparateGmailConnection && hasNoRelayHostAccess && hasNoRelayCredentials
        }
    }

    static func digestContextsCovered(
        local: Set<String>, cloud: [String: CloudDigestContext], probed: Set<String>
    ) -> Bool {
        local.isEmpty && probed.isEmpty && !cloud.isEmpty
            && cloud.allSatisfy { !$0.key.isEmpty && $0.value.isolated }
    }

    private struct Observations: Decodable {
        let launchAgentVerified: Bool
        let durableGrantsVerified: Bool
        let temporaryGrantsAccepted: Bool?
        let deliveryPathsAndActionsVerified: Bool
        let previewReviewed: Bool
        let ambiguitySkipVerified: Bool
        let digestContexts: [String: UInt32]?
        let cloudDigestContexts: [String: CloudDigestContext]?

        var reviewed: Bool {
            let grantsReviewed = temporaryGrantsAccepted == true
                ? RelayBuild.allowsTemporaryGrants && !durableGrantsVerified
                : durableGrantsVerified
            return launchAgentVerified && grantsReviewed
                && deliveryPathsAndActionsVerified && previewReviewed && ambiguitySkipVerified
        }
    }

    private struct Record: Decodable {
        let schemaVersion: Int
        let approved: Bool
        let authentication: LiveDeployment.Evidence
        let mailboxes: MailboxValidation.Report
        let digestProbes: [String: Never]?
        let observations: Observations
    }

    let fingerprint: String
    let credentialFingerprint: String
    let reconnectEvidence: String?
    let observedBoot: String

    static func read(_ filename: String) throws -> Data {
        try LoginDeployment.readPrivateFile(LoginDeployment.directory + "/" + filename)
    }

    static func load(deployment: DeploymentStamp) throws -> Self {
        guard let data = try? read("sync-approval.json"),
              let record = try? evidenceDecoder().decode(Record.self, from: data),
              record.schemaVersion == 1, record.approved, record.observations.reviewed else {
            throw invalid
        }

        let auth = record.authentication
        let mailboxes = record.mailboxes
        guard auth.schemaVersion == 2, auth.environment == "live", auth.serviceUID == getuid(),
              auth.processID > 1, !auth.consoleAtLoginWindow, auth.profilesVerified,
              auth.verifiedScopes == LiveDeployment.scopes,
              auth.deployment.matchesDeployment(deployment),
              let boot = UUID(uuidString: auth.deployment.bootSession),
              mailboxes.checksPassed, mailboxes.environment == "live", mailboxes.fixtureBinding == nil,
              mailboxes.deployment == auth.deployment, mailboxes.observedAt >= auth.observedAt,
              mailboxes.reconnectEvidence == auth.reconnectEvidence,
              mailboxes.credentialFingerprint == auth.credentialFingerprint,
              digestContextsCovered(
                  local: Set((record.observations.digestContexts ?? [:]).keys),
                  cloud: record.observations.cloudDigestContexts ?? [:],
                  probed: Set((record.digestProbes ?? [:]).keys)
              ) else {
            throw invalid
        }
        return Self(
            fingerprint: sha256(data), credentialFingerprint: auth.credentialFingerprint,
            reconnectEvidence: auth.reconnectEvidence, observedBoot: boot.uuidString
        )
    }

    func requireUnchanged() throws {
        guard let data = try? Self.read("sync-approval.json"), sha256(data) == fingerprint else {
            throw RelayFailure("The operator's live sync approval changed during the run.")
        }
    }

    func requireCredentials() throws {
        guard try GmailAccess.enrolledCredentialFingerprint() == credentialFingerprint else {
            throw RelayFailure("The enrolled Gmail grants changed. Review new live validation before syncing.")
        }
    }
}
