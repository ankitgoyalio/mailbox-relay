// ScheduledSync.swift

import Foundation

enum ScheduledSync {
    static func activate(
        configuration: RelayConfiguration, configPath: String, fixtureEvidencePath: String?
    ) async throws {
        let fixtureFingerprint: String?
        if configuration.fixture != nil {
            try requireFixturePaths(configPath)
            fixtureFingerprint = try checkFixtureEvidence(fixtureEvidencePath, configuration: configuration)
        } else {
            guard fixtureEvidencePath == nil else {
                throw RelayFailure("Fixture evidence cannot authorize live activation.")
            }
            fixtureFingerprint = nil
        }

        let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            let status = try state.status()
            guard status.progress.historyGap == nil else {
                throw RelayFailure("History gap. Review recovery-report and approve recovery before activating sync.")
            }
            let liveApproval = try deployment.map(LiveApproval.load(deployment:))
            guard let fingerprint = fixtureFingerprint ?? liveApproval?.fingerprint else {
                throw RelayFailure("Activation requires operator approval.")
            }
            if status.activation != fingerprint {
                if let deployment, let liveApproval, deployment.bootSession != liveApproval.observedBoot {
                    throw RelayFailure("New live activation requires evidence from the current post-reboot session.")
                }
                let mailboxes = try await GmailAccess.verify(
                    configuration: configuration, expectedCredentialFingerprint: liveApproval?.credentialFingerprint
                )
                let fresh = try await FreshCheckpoint.capture(using: mailboxes)
                try liveApproval?.requireUnchanged()
                try state.activate(from: fresh, approval: fingerprint)
            } else {
                try liveApproval?.requireCredentials()
            }
            try state.status().printReport()
        }
    }

    static func run(configuration: RelayConfiguration, configPath: String) async throws {
        if configuration.fixture != nil {
            try requireFixturePaths(configPath)
        } else {
            if configuration.runAtLogin == true {
                try LoginDeployment.requireDesktopUser()
            } else {
                try LiveDeployment.requireServiceIdentity()
            }
            try LiveDeployment.requireDaemon()
        }
        try await RelayState.withStateLock(configuration: configuration, configPath: configPath) { state, createState in
            let status = try state?.status() ?? RelayStatus(progress: .empty, pending: [])
            if status.progress.historyGap != nil {
                try printStatus(status, fixture: configuration.fixture != nil)
                return
            }
            guard status.activation != nil, let state else {
                do {
                    try await verifyInactive(configuration: configuration, configPath: configPath)
                    try state?.finishScheduledRun()
                } catch {
                    try (state ?? createState()).recordScheduledFailure(failureMessage(for: error))
                    throw error
                }
                if configuration.fixture != nil { try (state?.status() ?? status).printReport() }
                return
            }
            let approval: LiveApproval?
            do {
                approval = try currentApproval(status: status, configuration: configuration, configPath: configPath)
                try approval?.requireCredentials()
            } catch {
                var paused = status
                paused.pause = error.localizedDescription
                try printStatus(paused, fixture: configuration.fixture != nil)
                return
            }

            do {
                try await SyncRun.run(state: state, at: configuration.fixture?.now) {
                    try await GmailAccess.verify(
                        configuration: configuration, expectedCredentialFingerprint: approval?.credentialFingerprint
                    )
                } setSecondaryUnread: { mailboxes, id, isUnread in
                    if let approval {
                        try await mailboxes.secondary.setLiveUnread(messageID: id, isUnread: isUnread, approval: approval)
                    } else {
                        try await mailboxes.secondary.setFixtureUnread(messageID: id, isUnread: isUnread)
                    }
                }
                try state.finishScheduledRun(at: configuration.fixture?.now ?? Date())
            } catch {
                if try state.progress().historyGap == nil {
                    try state.recordScheduledFailure(failureMessage(for: error))
                }
                throw error
            }
            try printStatus(state.status(), fixture: configuration.fixture != nil)
        }
    }

    private static func verifyInactive(configuration: RelayConfiguration, configPath: String) async throws {
        if configuration.fixture != nil {
            _ = try await GmailAccess.verify(configuration: configuration)
        } else {
            try await LiveDeployment.verify(configuration: configuration, configPath: configPath)
        }
    }

    private static func failureMessage(for error: any Error) -> String {
        if let http = error as? GmailHTTPError { return http.localizedDescription }
        if let advanced = error as? PrimaryHistoryAdvanced { return advanced.localizedDescription }
        return "The scheduled sync did not complete. Review the sync diagnostic and retry."
    }

    static func status(configuration: RelayConfiguration, configPath: String) throws -> RelayStatus {
        var status = try RelayState.readStatus(configuration: configuration, configPath: configPath)
        guard configuration.fixture == nil, status.progress.historyGap == nil else { return status }
        if status.activation == nil {
            status.pause = "Waiting for operator activation."
        } else {
            do {
                try currentApproval(status: status, configuration: configuration, configPath: configPath)?.requireCredentials()
            } catch {
                status.pause = error.localizedDescription
            }
        }
        return status
    }

    private static func currentApproval(
        status: RelayStatus, configuration: RelayConfiguration, configPath: String
    ) throws -> LiveApproval? {
        guard let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath) else {
            return nil
        }
        let approval = try LiveApproval.load(deployment: deployment)
        guard status.activation == approval.fingerprint else {
            throw RelayFailure("Live approval changed. Explicitly activate again to establish a fresh checkpoint.")
        }
        return approval
    }

    private static func checkFixtureEvidence(_ path: String?, configuration: RelayConfiguration) throws -> String {
        guard let path else {
            throw RelayFailure("Fixture activation requires --fixture-evidence from validate-mailboxes.")
        }
        let binding = StateBinding(configuration: configuration).fingerprint
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let report = try? evidenceDecoder().decode(MailboxValidation.Report.self, from: data),
              report.checksPassed, report.environment == "fixture", report.deployment == nil,
              report.credentialFingerprint == nil, report.fixtureBinding == binding else {
            throw RelayFailure("Activation requires successful validation for this Gmail fixture and mailbox pair.")
        }
        return binding
    }

    private static func requireFixturePaths(_ configPath: String) throws {
        let path = URL(fileURLWithPath: configPath).resolvingSymlinksInPath().path
        guard path != DeploymentStamp.configPath, path != LoginDeployment.configPath else {
            throw RelayFailure("The installed deployment configuration requires live Gmail.")
        }
    }

    private static func printStatus(_ status: RelayStatus, fixture: Bool) throws {
        if fixture {
            status.printReport()
            return
        }
        struct Event: Encodable {
            let event = "sync"
            let lastSuccessfulRun: String?
            let pendingUpdates: Int
            let pause: String?
            let scheduledFailure: String?
        }
        let pause = status.progress.historyGap == nil ? status.pause : "History gap"
        try printEvidence(Event(
            lastSuccessfulRun: status.progress.lastSuccessfulRun, pendingUpdates: status.pending.count, pause: pause,
            scheduledFailure: status.scheduledFailure
        ))
    }
}
