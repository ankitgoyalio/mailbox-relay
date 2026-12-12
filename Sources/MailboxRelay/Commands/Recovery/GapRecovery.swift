// GapRecovery.swift

enum GapRecovery {
    private static let noGap = RelayFailure("No History gap is active. Run status to inspect relay health.")

    static func report(configuration: RelayConfiguration, configPath: String) async throws {
        let status = try RelayState.readStatus(configuration: configuration, configPath: configPath)
        try await printReport(status: status) {
            try await GmailAccess.verify(configuration: configuration)
        }
    }

    static func run(configuration: RelayConfiguration, configPath: String) async throws {
        _ = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            if configuration.fixture == nil {
                try LiveRecoveryApproval.check(configuration: configuration, configPath: configPath, progress: state.progress())
            }
            try await recover(state: state) {
                try await GmailAccess.verify(configuration: configuration)
            }
        }
    }

    private static func printReport(
        status: RelayStatus, authorize: () async throws -> VerifiedMailboxes
    ) async throws {
        guard let gap = status.progress.historyGap else {
            throw noGap
        }
        let preview = try await PreviewReport.build(using: authorize())
        print("History gap detected: \(gap)")
        print("Checkpoint: \(status.progress.checkpoint ?? "none")")
        print("Pending updates to retire: \(status.pending.count)")
        if !status.pending.isEmpty {
            print("Primary Gmail message ID\tRead status\tQueued at")
            for update in status.pending {
                print("\(update.primaryID)\t\(update.isUnread ? "unread" : "read")\t\(update.queuedAt)")
            }
        }
        preview.printReport()
    }

    private static func recover(
        state: RelayState, authorize: () async throws -> VerifiedMailboxes,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        let progress = try state.progress()
        guard let gap = progress.historyGap, let expiredCheckpoint = progress.checkpoint else {
            throw noGap
        }
        let fresh = try await FreshCheckpoint.capture(using: authorize())
        let retired = try state.recover(from: fresh, gap: gap, expiredCheckpoint: expiredCheckpoint)
        print("Fresh checkpoint: \(fresh.historyID)")
        print("Retired Pending updates: \(retired)")
    }
}

private enum LiveRecoveryApproval {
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
