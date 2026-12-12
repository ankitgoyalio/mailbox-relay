// AuthValidation.swift

enum AuthValidation {
    static func printCheckpoint(configuration: RelayConfiguration) async throws {
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        guard UInt64(mailboxes.primaryProfile.historyId) != nil else {
            throw RelayFailure("Gmail returned an invalid Primary mailbox history ID.")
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
