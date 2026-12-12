// Poll.swift

enum Poll {
    static func run(configuration: RelayConfiguration, configPath: String) async throws {
        if configuration.fixture == nil {
            _ = try RelayState.readStatus(configuration: configuration, configPath: configPath)
        }
        let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            guard try !state.status().awaitingApproval else {
                throw RelayFailure("Renew activation approval after reconnecting before resuming.")
            }
            if deployment != nil, try state.activation() != nil {
                throw RelayFailure("Live poll is available before activation. After activation, the scheduled sync handles intake.")
            }
            try await HistoryIntake.poll(state: state, at: configuration.fixture?.now) {
                try await GmailAccess.verify(configuration: configuration)
            }
            var status = try state.status()
            if deployment != nil { status.pause = "Waiting for operator activation." }
            status.printReport()
        }
    }
}
