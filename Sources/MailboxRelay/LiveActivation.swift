import Darwin
import Foundation

struct LiveApproval {
    private static let path = DeploymentStamp.directory + "/sync-approval.json"
    private static let invalid = RelayFailure("Live sync requires a protected operator approval with successful evidence for this deployment.")

    private struct Observations: Decodable {
        let priorBootSession: UUID
        let launchDaemonVerified: Bool
        let noDesktopLoginBeforeVerification: Bool
        let durableGrantsVerified: Bool
        let deliveryPathsAndActionsVerified: Bool
        let previewReviewed: Bool
        let ambiguitySkipVerified: Bool
        let digestContexts: [String: UInt32]

        var reviewed: Bool {
            launchDaemonVerified && noDesktopLoginBeforeVerification && durableGrantsVerified
                && deliveryPathsAndActionsVerified && previewReviewed && ambiguitySkipVerified
                && !digestContexts.isEmpty && digestContexts.keys.allSatisfy { !$0.isEmpty }
        }
    }

    private struct Record: Decodable {
        let schemaVersion: Int
        let approved: Bool
        let authentication: LiveDeployment.Evidence
        let mailboxes: MailboxValidation.Report
        let digestProbes: [String: KeychainProbe]
        let observations: Observations
    }

    let fingerprint: String
    let credentialFingerprint: String
    let observedBoot: String

    static func load(deployment: DeploymentStamp) throws -> Self {
        guard let data = try? ProtectedDeploymentFile.read(path),
              let record = try? evidenceDecoder().decode(Record.self, from: data),
              record.schemaVersion == 1, record.approved, record.observations.reviewed else {
            throw invalid
        }

        let auth = record.authentication
        let mailboxes = record.mailboxes
        guard auth.schemaVersion == 2, auth.environment == "live", auth.serviceUID == getuid(),
              auth.processID > 1, auth.consoleAtLoginWindow, auth.profilesVerified,
              auth.verifiedScopes == LiveDeployment.scopes,
              auth.deployment.matchesDeployment(deployment),
              let boot = UUID(uuidString: auth.deployment.bootSession), boot != record.observations.priorBootSession,
              mailboxes.checksPassed, mailboxes.environment == "live", mailboxes.fixtureBinding == nil,
              mailboxes.deployment == auth.deployment, mailboxes.observedAt >= auth.observedAt,
              mailboxes.credentialFingerprint == auth.credentialFingerprint,
              Set(record.digestProbes.keys) == Set(record.observations.digestContexts.keys),
              record.observations.digestContexts.allSatisfy({ context, uid in
                  guard let probe = record.digestProbes[context] else { return false }
                  return probe.verifiesDenial && probe.deployment == auth.deployment && probe.observedAt >= auth.observedAt
                      && probe.uid == uid && uid != auth.serviceUID && uid != 0
              }) else {
            throw invalid
        }
        return Self(fingerprint: sha256(data), credentialFingerprint: auth.credentialFingerprint, observedBoot: boot.uuidString)
    }

    func requireUnchanged() throws {
        guard let data = try? ProtectedDeploymentFile.read(Self.path), sha256(data) == fingerprint else {
            throw RelayFailure("The operator's live sync approval changed during the run.")
        }
    }

    func requireCredentials() throws {
        guard try GmailAccess.enrolledCredentialFingerprint() == credentialFingerprint else {
            throw RelayFailure("The enrolled Gmail grants changed. Review new live validation before syncing.")
        }
    }
}

enum LiveRecoveryApproval {
    private struct Record: Decodable {
        let schemaVersion: Int
        let approved: Bool
        let configurationSHA256: String
        let historyGap: String
        let expiredCheckpoint: String
    }

    static func check(configuration: RelayConfiguration, configPath: String, progress: RelayProgress) throws {
        guard let gap = progress.historyGap, let checkpoint = progress.checkpoint else { return }
        let path = DeploymentStamp.directory + "/recovery-approval.json"
        guard let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath),
              let data = try? ProtectedDeploymentFile.read(path),
              let approval = try? evidenceDecoder().decode(Record.self, from: data),
              approval.schemaVersion == 1, approval.approved, approval.configurationSHA256 == deployment.configurationSHA256,
              approval.historyGap == gap, approval.expiredCheckpoint == checkpoint else {
            throw RelayFailure("Live recovery requires protected operator approval for this History gap and checkpoint.")
        }
    }
}
