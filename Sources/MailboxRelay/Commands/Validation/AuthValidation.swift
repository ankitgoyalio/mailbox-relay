// AuthValidation.swift

enum AuthValidation {
    static func printCheckpoint(configuration: RelayConfiguration, configPath: String) async throws {
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: configPath) { state in
            try state.beginInitialIndexing(at: mailboxes.primaryProfile.historyId)
        }
        print(mailboxes.primaryProfile.historyId)
    }

    static func verifyAuth(configuration: RelayConfiguration) async throws {
        _ = try await GmailAccess.verify(configuration: configuration)
        for role in MailboxRole.allCases {
            let account = configuration.fixture == nil ? "" : " (\(configuration.email(for: role)))"
            print("Verified \(role.name)\(account).")
        }
    }
}
