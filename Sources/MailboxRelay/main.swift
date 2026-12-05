import Foundation

let usage = """
    Usage: mailbox-relay --config PATH <verify-auth|verify-deployment|validation-checkpoint|preview|poll|apply|sync|status|recovery-report>
           mailbox-relay --config PATH validate-mailboxes PLAN
           mailbox-relay --config PATH activate --approve [--fixture-evidence REPORT]
           mailbox-relay --config PATH recover --approve
    """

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
    guard let command = arguments.first else { throw RelayFailure(usage) }
    if arguments == ["recover"] {
        throw RelayFailure("Recovery requires --approve. Review the recovery-report before approving a fresh checkpoint.")
    }
    if command == "activate", !arguments.contains("--approve") {
        throw RelayFailure("Activation requires --approve after reviewing validation evidence.")
    }
    let singleArgumentCommands = [
        "verify-auth", "verify-deployment", "validation-checkpoint", "preview", "poll", "apply", "sync", "status", "recovery-report",
    ]
    guard arguments == ["recover", "--approve"]
        || arguments == ["activate", "--approve"]
        || (arguments.count == 4 && Array(arguments.prefix(3)) == ["activate", "--approve", "--fixture-evidence"])
        || (command == "validate-mailboxes" && arguments.count == 2)
        || (arguments.count == 1 && singleArgumentCommands.contains(command)) else {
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
    case "apply":
        try await FixtureApply.run(configuration: configuration, configPath: path)
    case "activate":
        try await ScheduledSync.activate(
            configuration: configuration, configPath: path, fixtureEvidencePath: arguments.count == 4 ? arguments[3] : nil
        )
    case "sync":
        try await ScheduledSync.run(configuration: configuration, configPath: path)
    case "status":
        try ScheduledSync.status(configuration: configuration, configPath: path).printReport()
    case "recovery-report":
        let status = try RelayState.readStatus(configuration: configuration, configPath: path)
        try await GapRecovery.printReport(status: status) {
            try await GmailAccess.verify(configuration: configuration)
        }
    case "recover":
        _ = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: path)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: path) { state in
            if configuration.fixture == nil {
                try LiveRecoveryApproval.check(configuration: configuration, configPath: path, progress: state.progress())
            }
            try await GapRecovery.recover(state: state) {
                try await GmailAccess.verify(configuration: configuration)
            }
        }
    case "poll":
        if configuration.fixture == nil {
            _ = try RelayState.readStatus(configuration: configuration, configPath: path)
            throw RelayFailure("Manual poll requires a loopback Gmail fixture. Live intake runs through the system LaunchDaemon after activation.")
        }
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
