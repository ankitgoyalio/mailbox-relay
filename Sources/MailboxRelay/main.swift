import Foundation

let usage = """
    Usage: mailbox-relay setup
           mailbox-relay enroll-login PRIMARY_CLIENT_JSON SECONDARY_CLIENT_JSON [--callback-port PORT]
           mailbox-relay --config PATH <verify-auth|verify-deployment|validation-checkpoint|preview|poll|apply|sync|status|recovery-report>
           mailbox-relay --config PATH validate-mailboxes PLAN
           mailbox-relay --config PATH activate --approve [--fixture-evidence REPORT]
           mailbox-relay --config PATH recover --approve
    """

private enum CLICommand: String {
    case verifyAuth = "verify-auth"
    case verifyDeployment = "verify-deployment"
    case validationCheckpoint = "validation-checkpoint"
    case validateMailboxes = "validate-mailboxes"
    case preview, poll, apply, sync, status
    case recoveryReport = "recovery-report"
    case recover, activate

    static func parse(_ arguments: [String]) throws -> Self {
        guard let name = arguments.first, let command = Self(rawValue: name) else {
            throw RelayFailure(usage)
        }
        let valid: Bool
        switch command {
        case .recover:
            if arguments.count == 1 {
                throw RelayFailure("Recovery requires --approve. Review the recovery-report before approving a fresh checkpoint.")
            }
            valid = arguments == ["recover", "--approve"]
        case .activate:
            if !arguments.contains("--approve") {
                throw RelayFailure("Activation requires --approve after reviewing validation evidence.")
            }
            valid = arguments == ["activate", "--approve"]
                || (arguments.count == 4 && Array(arguments.prefix(3)) == ["activate", "--approve", "--fixture-evidence"])
        case .validateMailboxes:
            valid = arguments.count == 2
        case .verifyAuth, .verifyDeployment, .validationCheckpoint, .preview, .poll, .apply, .sync, .status, .recoveryReport:
            valid = arguments.count == 1
        }
        guard valid else { throw RelayFailure(usage) }
        return command
    }
}

do {
    var arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["--help"] || arguments == ["-h"] {
        print(usage)
        exit(0)
    }
    if arguments == ["setup"] {
        try await SetupWizard.run()
        exit(0)
    }
    if arguments.first == "enroll-login" {
        let port: UInt16
        switch arguments.count {
        case 3: port = 0
        case 5 where arguments[3] == "--callback-port":
            guard let value = UInt16(arguments[4]), value >= 1024 else { throw RelayFailure(usage) }
            port = value
        default: throw RelayFailure(usage)
        }
        try await OAuthEnrollment.runAtLogin(primaryPath: arguments[1], secondaryPath: arguments[2], callbackPort: port)
        exit(0)
    }

    guard let option = arguments.firstIndex(of: "--config"), option + 1 < arguments.count else {
        throw RelayFailure(usage)
    }
    let path = arguments[option + 1]
    arguments.removeSubrange(option...(option + 1))
    let command = try CLICommand.parse(arguments)

    let configuration = try RelayConfiguration.load(from: path)
    switch command {
    case .verifyDeployment:
        try await LiveDeployment.verify(configuration: configuration, configPath: path)
    case .validationCheckpoint:
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        guard UInt64(mailboxes.primaryProfile.historyId) != nil else {
            throw RelayFailure("Gmail returned an invalid Primary mailbox history ID.")
        }
        print(mailboxes.primaryProfile.historyId)
    case .validateMailboxes:
        try await MailboxValidation.run(configuration: configuration, configPath: path, planPath: arguments[1])
    case .apply:
        try await FixtureApply.run(configuration: configuration, configPath: path)
    case .activate:
        try await ScheduledSync.activate(
            configuration: configuration, configPath: path, fixtureEvidencePath: arguments.count == 4 ? arguments[3] : nil
        )
    case .sync:
        try await ScheduledSync.run(configuration: configuration, configPath: path)
    case .status:
        try ScheduledSync.status(configuration: configuration, configPath: path).printReport()
    case .recoveryReport:
        let status = try RelayState.readStatus(configuration: configuration, configPath: path)
        try await GapRecovery.printReport(status: status) {
            try await GmailAccess.verify(configuration: configuration)
        }
    case .recover:
        _ = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: path)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: path) { state in
            if configuration.fixture == nil {
                try LiveRecoveryApproval.check(configuration: configuration, configPath: path, progress: state.progress())
            }
            try await GapRecovery.recover(state: state) {
                try await GmailAccess.verify(configuration: configuration)
            }
        }
    case .poll:
        if configuration.fixture == nil {
            _ = try RelayState.readStatus(configuration: configuration, configPath: path)
        }
        let deployment = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: path)
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: path) { state in
            if deployment != nil, try state.activation() != nil {
                throw RelayFailure("Live poll is available before activation. Active intake runs through the system LaunchDaemon.")
            }
            try await HistoryIntake.poll(state: state, at: configuration.fixture?.now) {
                try await GmailAccess.verify(configuration: configuration)
            }
            var status = try state.status()
            if deployment != nil { status.pause = "Waiting for operator activation." }
            status.printReport()
        }
    case .preview:
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        try await PreviewReport.build(using: mailboxes).printReport()
    case .verifyAuth:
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
