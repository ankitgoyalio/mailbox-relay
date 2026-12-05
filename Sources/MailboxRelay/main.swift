import Foundation

let usage = "Usage: mailbox-relay --config PATH <verify-auth|verify-deployment|validation-checkpoint|validate-mailboxes PLAN|preview|poll|status>"

do {
    var arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["--help"] || arguments == ["-h"] {
        print(usage)
        exit(0)
    }

    guard let option = arguments.firstIndex(of: "--config"), option + 1 < arguments.count else {
        throw RelayFailure(usage)
    }
    let path = arguments[option + 1]
    arguments.removeSubrange(option...(option + 1))
    let commands = ["verify-auth", "verify-deployment", "validation-checkpoint", "validate-mailboxes",
                    "preview", "poll", "status"]
    guard let command = arguments.first, commands.contains(command),
          arguments.count == (command == "validate-mailboxes" ? 2 : 1) else {
        throw RelayFailure(usage)
    }

    let configuration = try RelayConfiguration.load(from: path)
    switch command {
    case "verify-deployment":
        try await LiveDeployment.verify(configuration: configuration, configPath: path)
    case "validation-checkpoint":
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        guard UInt64(mailboxes.primaryProfile.historyId) != nil else {
            throw RelayFailure("Gmail returned an invalid Primary mailbox history ID.")
        }
        print(mailboxes.primaryProfile.historyId)
    case "validate-mailboxes":
        try await MailboxValidation.run(configuration: configuration, configPath: path, planPath: arguments[1])
    case "status":
        try RelayState.readStatus(configuration: configuration, configPath: path).printReport()
    case "poll":
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: path) { state in
            try await HistoryIntake.poll(state: state) {
                try await GmailAccess.verify(configuration: configuration)
            }
            try state.status().printReport()
        }
    case "preview":
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        try await PreviewReport.build(using: mailboxes).printReport()
    default:
        _ = try await GmailAccess.verify(configuration: configuration)
        for role in MailboxRole.allCases {
            let account = configuration.fixture == nil ? "" : " (\(configuration.email(for: role)))"
            print("Verified \(role.name)\(account).")
        }
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
