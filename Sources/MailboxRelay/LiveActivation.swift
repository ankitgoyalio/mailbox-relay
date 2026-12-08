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
        let cloudNames = Set(cloud.keys)
        let names = local.union(cloudNames)
        return !names.isEmpty && names.allSatisfy { !$0.isEmpty }
            && local == probed && local.isDisjoint(with: cloudNames)
            && cloud.values.allSatisfy(\.isolated)
    }

    private struct Observations: Decodable {
        let priorBootSession: UUID?
        let launchDaemonVerified: Bool?
        let noDesktopLoginBeforeVerification: Bool?
        let launchAgentVerified: Bool?
        let durableGrantsVerified: Bool
        let deliveryPathsAndActionsVerified: Bool
        let previewReviewed: Bool
        let ambiguitySkipVerified: Bool
        let digestContexts: [String: UInt32]
        let cloudDigestContexts: [String: CloudDigestContext]?

        func reviewed(login: Bool) -> Bool {
            let serviceVerified = login
                ? launchAgentVerified == true && digestContexts.isEmpty
                : launchDaemonVerified == true && noDesktopLoginBeforeVerification == true && priorBootSession != nil
            return serviceVerified && durableGrantsVerified
                && deliveryPathsAndActionsVerified && previewReviewed && ambiguitySkipVerified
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
    private let login: Bool

    static func read(_ filename: String, login: Bool) throws -> Data {
        if login { return try LoginDeployment.readPrivateFile(LoginDeployment.directory + "/" + filename) }
        return try ProtectedDeploymentFile.read(DeploymentStamp.directory + "/" + filename)
    }

    static func load(deployment: DeploymentStamp) throws -> Self {
        let login = deployment.loginUID != nil
        guard let data = try? read("sync-approval.json", login: login),
              let record = try? evidenceDecoder().decode(Record.self, from: data),
              record.schemaVersion == 1, record.approved, record.observations.reviewed(login: login) else {
            throw invalid
        }

        let auth = record.authentication
        let mailboxes = record.mailboxes
        guard auth.schemaVersion == 2, auth.environment == "live", auth.serviceUID == getuid(),
              auth.processID > 1, auth.consoleAtLoginWindow == !login, auth.profilesVerified,
              auth.verifiedScopes == LiveDeployment.scopes,
              auth.deployment.matchesDeployment(deployment),
              let boot = UUID(uuidString: auth.deployment.bootSession),
              login || boot != record.observations.priorBootSession,
              mailboxes.checksPassed, mailboxes.environment == "live", mailboxes.fixtureBinding == nil,
              mailboxes.deployment == auth.deployment, mailboxes.observedAt >= auth.observedAt,
              mailboxes.credentialFingerprint == auth.credentialFingerprint,
              digestContextsCovered(
                  local: Set(record.observations.digestContexts.keys),
                  cloud: record.observations.cloudDigestContexts ?? [:],
                  probed: Set(record.digestProbes.keys)
              ),
              record.observations.digestContexts.allSatisfy({ context, uid in
                  guard let probe = record.digestProbes[context] else { return false }
                  return probe.verifiesDenial && probe.deployment == auth.deployment && probe.observedAt >= auth.observedAt
                      && probe.uid == uid && uid != auth.serviceUID && uid != 0
              }) else {
            throw invalid
        }
        return Self(
            fingerprint: sha256(data), credentialFingerprint: auth.credentialFingerprint,
            observedBoot: boot.uuidString, login: login
        )
    }

    func requireUnchanged() throws {
        guard let data = try? Self.read("sync-approval.json", login: login), sha256(data) == fingerprint else {
            throw RelayFailure("The operator's live sync approval changed during the run.")
        }
    }

    func requireCredentials() throws {
        guard try GmailAccess.enrolledCredentialFingerprint(login: login) == credentialFingerprint else {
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
        guard let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath),
              let data = try? LiveApproval.read("recovery-approval.json", login: deployment.loginUID != nil),
              let approval = try? evidenceDecoder().decode(Record.self, from: data),
              approval.schemaVersion == 1, approval.approved, approval.configurationSHA256 == deployment.configurationSHA256,
              approval.historyGap == gap, approval.expiredCheckpoint == checkpoint else {
            throw RelayFailure("Live recovery requires protected operator approval for this History gap and checkpoint.")
        }
    }
}
