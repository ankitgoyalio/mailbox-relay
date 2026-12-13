// ScheduledSync.swift

import Foundation

enum ScheduledSync {
    static func activate(
        configuration: RelayConfiguration, configPath: String, fixtureEvidencePath: String?
    ) async throws {
        let fixtureReport: MailboxValidation.Report?
        if configuration.fixture != nil {
            try requireFixturePaths(configPath)
            fixtureReport = try checkFixtureEvidence(fixtureEvidencePath, configuration: configuration)
        } else {
            guard fixtureEvidencePath == nil else {
                throw RelayFailure("Fixture evidence cannot authorize live activation.")
            }
            fixtureReport = nil
        }

        let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            let status = try state.status()
            guard status.progress.historyGap == nil else {
                throw RelayFailure(GapRecovery.guidance)
            }
            let liveApproval = try deployment.map(LiveApproval.load(deployment:))
            if status.awaitingApproval {
                guard let evidence = status.reconnectEvidence,
                      evidence == (fixtureReport?.reconnectEvidence ?? liveApproval?.reconnectEvidence) else {
                    throw RelayFailure("Reconnect requires fresh scheduled authentication and mailbox validation before approval.")
                }
            }
            guard let fingerprint = fixtureReport?.fixtureBinding ?? liveApproval?.fingerprint else {
                throw RelayFailure("Activation requires operator approval.")
            }
            if status.awaitingApproval || status.activation != fingerprint {
                if let deployment, let liveApproval, deployment.bootSession != liveApproval.observedBoot {
                    throw RelayFailure("Live approval requires evidence from the current boot session.")
                }
                let mailboxes = try await GmailAccess.verify(
                    configuration: configuration, expectedCredentialFingerprint: liveApproval?.credentialFingerprint,
                    inventoryConfigPath: configPath
                )
                if status.activation == nil {
                    let checkpoint = try state.initialCheckpoint()
                    let batch: PrimaryHistoryBatch
                    do {
                        batch = try await mailboxes.primary.primaryHistory(after: checkpoint)
                        guard let end = UInt64(batch.checkpoint), let observed = UInt64(mailboxes.primaryProfile.historyId),
                              end >= observed else { throw RelayFailure("Incomplete Primary history during activation.") }
                    } catch is GmailHistoryExpired {
                        try state.latchHistoryGap(expiredCheckpoint: checkpoint)
                        throw RelayFailure(GapRecovery.guidance)
                    }
                    let secondary = try await mailboxes.secondary.mailboxInventory()
                    let fresh = try await FreshCheckpoint(historyID: checkpoint, inventory: mailboxes.primary.mailboxInventory())
                    try await ActivationReview.confirm(primary: fresh.inventory, secondary: secondary, batch: batch)
                    try liveApproval?.requireUnchanged()
                    try state.activate(from: fresh, approval: fingerprint)
                } else {
                    try liveApproval?.requireUnchanged()
                    try state.renewApproval(fingerprint)
                }
            } else {
                try liveApproval?.requireCredentials()
            }
            if status.awaitingApproval { try state.finishReconnect() }
            try state.status().printReport()
        }
    }

    static func run(configuration: RelayConfiguration, configPath: String, log: OperationalLog) async throws {
        if configuration.fixture != nil {
            try requireFixturePaths(configPath)
        } else {
            _ = try LoginDeployment.capture(configuration: configuration, configPath: configPath)
            try LiveDeployment.requireLaunchdParent()
        }
        func recordFailure(_ error: any Error, in state: RelayState, indexingStage: IndexingStage? = nil) throws {
            let rejected = (error as? RejectedGrant)?.role
            if let role = try state.recordScheduledFailure(failureMessage(for: error), rejected: rejected),
               let notice = RelayNotice(rawValue: role.rawValue) {
                notify(notice)
            } else if let indexingStage, let event = indexingFailureEvent(error, stage: indexingStage),
                      try state.claimIndexingNotice(event) {
                notify(.indexingBlocked)
            }
        }
        func notify(_ notice: RelayNotice) {
            if configuration.fixture != nil {
                print("Notification: \(notice.title) — \(notice.body)")
            } else if let app = RelayBuild.verifiedNotificationApp() {
                let launch = Process()
                launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                launch.arguments = ["-g", "-n", app.path, "--args", notice.rawValue]
                launch.standardError = FileHandle.nullDevice
                try? launch.run()
                if launch.isRunning { launch.waitUntilExit() }
            }
        }

        // Keep the worker lock across the scan, but release the state lock so disconnect can cancel it.
        var worker: Int32 = -1
        defer { if worker >= 0 { close(worker) } }
        var indexing: (mailboxes: VerifiedMailboxes, id: String, checkpoint: String)?
        try await RelayState.withStateLock(configuration: configuration, configPath: configPath) { state, createState in
            let status = try state?.status() ?? RelayStatus(progress: .empty, pending: [])
            if status.blocksSync { return }
            if status.progress.historyGap != nil {
                try printStatus(status, fixture: configuration.fixture != nil, log: log)
                return
            }
            if status.indexingID != nil {
                worker = try RelayState.openPrivateFile(configPath, readOnly: true)
                try RelayState.acquireLock(worker, wait: false)
            }
            func verifyReadOnly(pause: String? = nil) async throws {
                do {
                    let evidence = status.awaitingApproval ? (status.reconnectEvidence ?? UUID().uuidString) : nil
                    let verified: VerifiedMailboxes
                    if configuration.fixture != nil {
                        verified = try await GmailAccess.verify(configuration: configuration, inventoryConfigPath: configPath)
                    } else {
                        verified = try await LiveDeployment.verify(configuration: configuration, configPath: configPath, log: log, reconnectEvidence: evidence)
                    }
                    if let evidence { try state?.recordReconnectEvidence(evidence) }
                    if let id = status.indexingID, let state {
                        try state.clearVerificationNotices()
                        indexing = try (verified, id, state.initialCheckpoint())
                    }
                    try state?.finishScheduledRun()
                } catch {
                    try recordFailure(error, in: state ?? createState(), indexingStage: status.indexingID == nil ? nil : .verify)
                    throw error
                }
                if configuration.fixture != nil || pause != nil {
                    var verified = try state?.status() ?? status
                    if let pause { verified.pause = pause }
                    try printStatus(verified, fixture: configuration.fixture != nil, log: log)
                }
            }

            guard !status.awaitingApproval, status.activation != nil, let state else {
                try await verifyReadOnly()
                return
            }
            let approval: LiveApproval?
            do {
                approval = try currentApproval(status: status, configuration: configuration, configPath: configPath)
            } catch {
                // Refresh evidence without advancing the checkpoint or draining the queue.
                try await verifyReadOnly(pause: error.localizedDescription)
                return
            }

            var grantsVerified = false
            do {
                try await SyncRun.run(state: state, at: configuration.fixture?.now) {
                    let verified = try await GmailAccess.verify(
                        configuration: configuration, expectedCredentialFingerprint: approval?.credentialFingerprint,
                        inventoryConfigPath: configPath
                    )
                    grantsVerified = true
                    return verified
                } setSecondaryUnread: { mailboxes, id, isUnread in
                    if let approval {
                        try await mailboxes.secondary.setLiveUnread(messageID: id, isUnread: isUnread, approval: approval)
                    } else {
                        try await mailboxes.secondary.setFixtureUnread(messageID: id, isUnread: isUnread)
                    }
                }
                try state.finishScheduledRun(at: configuration.fixture?.now ?? Date())
            } catch {
                if grantsVerified, !(error is RejectedGrant) { try state.clearRejectedGrant() }
                if try state.progress().historyGap == nil {
                    try recordFailure(error, in: state)
                }
                throw error
            }
            try printStatus(state.status(), fixture: configuration.fixture != nil, log: log)
        }

        guard let (mailboxes, indexingID, checkpoint) = indexing else { return }
        do {
            try await index(mailboxes, configuration: configuration, configPath: configPath, id: indexingID, checkpoint: checkpoint)
        } catch {
            try await RelayState.withStateLock(configuration: configuration, configPath: configPath) { state, _ in
                guard let state, try state.status().indexingID == indexingID else { return }
                if error is GmailHistoryExpired, try state.initialCheckpoint() == checkpoint {
                    try state.latchHistoryGap(expiredCheckpoint: checkpoint)
                    notify(.indexingBlocked)
                    throw RelayFailure(GapRecovery.guidance)
                }
                try recordFailure(error, in: state, indexingStage: .scan)
                throw error
            }
            return
        }
        try await RelayState.withStateLock(configuration: configuration, configPath: configPath) { state, _ in
            guard let state, try state.status().indexingID == indexingID else { return }
            try state.finishIndexing()
            notify(.indexed)
        }
    }

    private static func index(
        _ mailboxes: VerifiedMailboxes, configuration: RelayConfiguration, configPath: String, id: String, checkpoint: String
    ) async throws {
        @Sendable
        func stillScheduled() throws -> Bool {
            try RelayState.readStatus(configuration: configuration, configPath: configPath).indexingID == id
        }
        guard try stillScheduled() else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    try await withThrowingTaskGroup(of: Void.self) { scans in
                        for client in [mailboxes.primary, mailboxes.secondary] {
                            scans.addTask {
                                let start = ContinuousClock.now
                                let profile = client.role == .primary ? mailboxes.primaryProfile : mailboxes.secondaryProfile
                                _ = try await client.mailboxInventory { indexed, reused, phase in
                                    let snapshot = IndexingProgress(
                                        phase: phase, indexed: indexed, reused: reused, total: profile.messagesTotal, elapsed: ContinuousClock.now - start
                                    )
                                    try? await RelayState.withStateLock(configuration: configuration, configPath: configPath) { state, _ in
                                        try state?.recordProgress(snapshot, role: client.role, id: id)
                                    }
                                }
                            }
                        }
                        // Let the healthy mailbox commit its pages before reporting a peer failure.
                        try await scans.waitForAll()
                    }
                } catch let expired as ExpiredHistorySource where expired.role == .primary {
                    try await expired.confirmSetupExpiry(checkpoint, primary: mailboxes.primary)
                    throw GmailHistoryExpired()
                }
                // The login scan can start long after setup captured its checkpoint.
                if checkpoint != mailboxes.primaryProfile.historyId {
                    _ = try await mailboxes.primary.primaryHistory(after: checkpoint)
                }
            }
            group.addTask {
                repeat { try await Task.sleep(for: .seconds(1)) } while try stillScheduled()
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private static func indexingFailureEvent(_ error: any Error, stage: IndexingStage) -> String? {
        switch error {
            case let http as GmailHTTPError:
                guard !http.willRebuildInventory, (400..<500).contains(http.statusCode), ![408, 429].contains(http.statusCode),
                      http.reason?.isRateLimit != true, http.reason != .dailyLimitExceeded else { return nil }
                return stage.event("\(http.role.rawValue):\(http.statusCode):\(http.reason?.rawValue ?? "")")

            case GoogleRequestFailure.refresh(let role, let code) where (400..<500).contains(code) && ![408, 429].contains(code):
                return stage.event("oauth:\(role.rawValue):\(code)")

            case is RelayFailure:
                return stage.event("configuration")

            default:
                return nil
        }
    }

    private static func failureMessage(for error: any Error) -> String {
        if let failure = error as? GoogleRequestFailure { return failure.localizedDescription }
        if let http = error as? GmailHTTPError { return http.localizedDescription }
        if let advanced = error as? PrimaryHistoryAdvanced { return advanced.localizedDescription }
        return "The scheduled sync did not complete. Review the sync diagnostic and retry."
    }

    static func status(configuration: RelayConfiguration, configPath: String) throws -> RelayStatus {
        var status = try RelayState.readStatus(configuration: configuration, configPath: configPath)
        guard !status.blocksSync, !status.awaitingApproval, status.progress.historyGap == nil else { return status }
        if status.activation == nil {
            if configuration.fixture == nil { status.pause = "Waiting for operator activation." }
        } else {
            do {
                _ = try currentApproval(status: status, configuration: configuration, configPath: configPath)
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
            guard status.activation == StateBinding(configuration: configuration).fixtureApprovalFingerprint else {
                throw RelayFailure("Fixture grants changed. Validate and approve again to resume sync.")
            }
            return nil
        }
        let approval = try LiveApproval.load(deployment: deployment)
        guard status.activation == approval.fingerprint else {
            throw RelayFailure("Live approval changed. Review the evidence and run activate --approve to resume from the saved checkpoint.")
        }
        try approval.requireCredentials()
        return approval
    }

    private static func checkFixtureEvidence(_ path: String?, configuration: RelayConfiguration) throws -> MailboxValidation.Report {
        guard let path else {
            throw RelayFailure("Fixture activation requires --fixture-evidence from validate-mailboxes.")
        }
        guard let binding = StateBinding(configuration: configuration).fixtureApprovalFingerprint,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let report = try? evidenceDecoder().decode(MailboxValidation.Report.self, from: data),
              report.checksPassed, report.environment == "fixture", report.deployment == nil,
              report.credentialFingerprint == nil, report.fixtureBinding == binding else {
            throw RelayFailure("Activation requires successful validation for this Gmail fixture and mailbox pair.")
        }
        return report
    }

    private static func requireFixturePaths(_ configPath: String) throws {
        let path = URL(fileURLWithPath: configPath).resolvingSymlinksInPath().path
        guard path != LoginDeployment.configPath else {
            throw RelayFailure("The installed deployment configuration requires live Gmail.")
        }
    }

    private static func printStatus(_ status: RelayStatus, fixture: Bool, log: OperationalLog) throws {
        if fixture {
            status.printReport()
        }
        struct Event: Encodable {
            let event = "sync"
            let lastSuccessfulRun: String?
            let pendingUpdates: Int
            let observedAt: Date
            let paused: Bool
            let failed: Bool
        }
        try printEvidence(Event(
            lastSuccessfulRun: status.progress.lastSuccessfulRun, pendingUpdates: status.pending.count, observedAt: log.now,
            paused: status.progress.historyGap != nil || status.pause != nil || status.rejectedGrant != nil, failed: status.scheduledFailure != nil
        ), log: log)
    }
}
