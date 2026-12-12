// FixtureApply.swift

import Foundation

enum FixtureApply {
    static func run(configuration: RelayConfiguration, configPath: String) async throws {
        guard let fixture = configuration.fixture else {
            throw RelayFailure("Apply requires a loopback Gmail fixture.")
        }
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            guard try !state.status().awaitingApproval else {
                throw RelayFailure("Renew activation approval after reconnecting before resuming.")
            }
            try await SyncRun.run(state: state, at: fixture.now) {
                try await GmailAccess.verify(configuration: configuration)
            } setSecondaryUnread: { mailboxes, messageID, isUnread in
                try await mailboxes.secondary.setFixtureUnread(messageID: messageID, isUnread: isUnread)
            }
            try state.markSuccessfulRun(at: fixture.now ?? Date())
            try state.status().printReport()
        }
    }
}
