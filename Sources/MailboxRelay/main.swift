// main.swift

import Foundation

let usage = """
    Environment: \(RelayBuild.environment)
    Usage: \(RelayBuild.command) setup
           \(RelayBuild.command) status
           \(RelayBuild.command) sync now
           \(RelayBuild.command) reconnect [primary|secondary]
           \(RelayBuild.command) disconnect
           \(RelayBuild.command) uninstall
           \(RelayBuild.command) enroll-login [--callback-port PORT]
           \(RelayBuild.command) --config PATH <verify-auth|verify-deployment|validation-checkpoint|preview|poll|apply|sync|status|recovery-report>
           \(RelayBuild.command) --config PATH validate-mailboxes PLAN
           \(RelayBuild.command) --config PATH diagnose-transitions PLAN [--previous-auth PREVIOUS_AUTH]
           \(RelayBuild.command) --config PATH carry-inventory PREVIOUS_AUTH
           \(RelayBuild.command) --config PATH activate --preview
           \(RelayBuild.command) --config PATH activate --approve [--fixture-evidence REPORT]
           \(RelayBuild.command) --config PATH recover --approve
    """

private func reconnectRoles(_ arguments: [String]) throws -> [MailboxRole] {
    if arguments.count == 1 { return MailboxRole.allCases }
    guard arguments.count == 2, let role = MailboxRole(rawValue: arguments[1]) else { throw RelayFailure(usage) }
    return [role]
}

private enum CLICommand: String {
    case verifyAuth = "verify-auth"
    case verifyDeployment = "verify-deployment"
    case validationCheckpoint = "validation-checkpoint"
    case carryInventory = "carry-inventory"
    case diagnoseTransitions = "diagnose-transitions"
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
                if arguments == ["activate", "--preview"] { return command }
                if !arguments.contains("--approve") {
                    throw RelayFailure("Activation requires --approve after reviewing validation evidence.")
                }
                valid = arguments == ["activate", "--approve"]
                    || (arguments.count == 4 && Array(arguments.prefix(3)) == ["activate", "--approve", "--fixture-evidence"])

            case .diagnoseTransitions:
                valid = arguments.count == 2 || (arguments.count == 4 && arguments[2] == "--previous-auth")

            case .validateMailboxes, .carryInventory:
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
    if arguments == ["--verify-installation"] {
        try LoginDeployment.verifyInstallation()
        guard RelayBuild.verifiedNotificationApp() != nil else {
            throw RelayFailure("Expected a matching signed Mailbox Relay notification app.")
        }
        print(RelayBuild.environment)
        exit(0)
    }
    if arguments == ["--verify-oauth-client"] {
        try OAuthEnrollment.verifyClient(FileHandle.standardInput.readDataToEndOfFile())
        exit(0)
    }
    if arguments == ["--environment"] {
        print(RelayBuild.environment)
        exit(0)
    }
    if arguments.first == "reconnect", !arguments.contains("--config") {
        try await OAuthEnrollment.runAtLogin(callbackPort: 0, roles: reconnectRoles(arguments))
        exit(0)
    }
    if arguments == ["uninstall"] {
        try await Uninstall.run()
        exit(0)
    }
    #if DEBUG && !MBRELAY_CONFIGURED
    if arguments.count == 3, arguments.prefix(2) == ["uninstall", "--fixture-root"] {
        try await Uninstall.run(fixtureRoot: URL(fileURLWithPath: arguments[2]))
        exit(0)
    }
    #endif
    if arguments == ["disconnect"] {
        let path = LoginDeployment.configPath
        try await Disconnect.run(configuration: RelayConfiguration.load(from: path), configPath: path)
        exit(0)
    }
    if arguments == ["status"] || arguments == ["setup"] || arguments == ["sync", "now"] {
        var installedPath = LoginDeployment.configPath
        var fixtureRoot: URL?
        #if DEBUG && !MBRELAY_CONFIGURED
        if let root = ProcessInfo.processInfo.environment["MBRELAY_FIXTURE_ROOT"] {
            fixtureRoot = URL(fileURLWithPath: root)
        }
        #endif
        if arguments == ["sync", "now"] {
            try LoginDeployment.Homebrew(fixtureRoot: fixtureRoot).requestSync()
            exit(0)
        }
        #if DEBUG && !MBRELAY_CONFIGURED
        if let fixtureRoot {
            let installation = try LoginDeployment.Homebrew(fixtureRoot: fixtureRoot)
            installedPath = installation.directory.appendingPathComponent("relay.json").path
            if arguments == ["setup"] {
                try SetupWizard.prepareInstallation(installation)
                try await OAuthEnrollment.runFixture(configuration: RelayConfiguration.load(from: installedPath), configPath: installedPath)
                installation.requestInitialIndexing()
                exit(0)
            }
        }
        #endif
        if arguments == ["status"] { arguments += ["--config", installedPath] }
    }
    if arguments == ["setup"] {
        try await SetupWizard.run()
        exit(0)
    }
    if arguments.first == "enroll-login" {
        arguments.removeFirst()
        let port: UInt16
        switch arguments.count {
            case 0: port = 0

            case 2 where arguments[0] == "--callback-port":
                guard let value = UInt16(arguments[1]), value >= 1024 else { throw RelayFailure(usage) }
                port = value

            default: throw RelayFailure(usage)
        }
        try await OAuthEnrollment.runAtLogin(callbackPort: port)
        exit(0)
    }

    guard let option = arguments.firstIndex(of: "--config"), option + 1 < arguments.count else {
        throw RelayFailure(usage)
    }
    let path = arguments[option + 1]
    arguments.removeSubrange(option...(option + 1))
    #if DEBUG && !MBRELAY_CONFIGURED
    if arguments.first == "reconnect" {
        try await OAuthEnrollment.runFixture(configuration: RelayConfiguration.load(from: path), configPath: path, roles: reconnectRoles(arguments))
        exit(0)
    }
    if arguments == ["setup"] {
        try await OAuthEnrollment.runFixture(configuration: RelayConfiguration.load(from: path), configPath: path)
        exit(0)
    }
    if arguments == ["disconnect"] {
        let configuration = try RelayConfiguration.load(from: path)
        guard configuration.fixture != nil else { throw RelayFailure(usage) }
        try await Disconnect.run(configuration: configuration, configPath: path)
        exit(0)
    }
    #endif
    let command = try CLICommand.parse(arguments)

    // Hold a shared directory lock across both scans and the final refresh.
    // Load configuration only after locking so a waiter sees a completed uninstall.
    var directory: Int32 = -1
    defer { if directory >= 0 { close(directory) } }
    if [.validateMailboxes, .diagnoseTransitions, .carryInventory, .preview].contains(command) {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_SHLOCK)
        guard directory >= 0 else { throw RelayFailure("Could not lock the relay configuration directory.") }
    }

    let configuration = try RelayConfiguration.load(from: path)
    let log = OperationalLog(configuration: configuration, configPath: path)
    if command != .carryInventory, configuration.fixture != nil || path == LoginDeployment.configPath { try log.rotate() }
    // These read-only commands do not otherwise need a deployment stamp.
    if [.verifyAuth, .diagnoseTransitions, .preview, .validationCheckpoint, .recoveryReport].contains(command) {
        _ = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: path)
    }
    switch command {
        case .verifyDeployment:
            try await LiveDeployment.verify(configuration: configuration, configPath: path)

        case .validationCheckpoint:
            try await AuthValidation.printCheckpoint(configuration: configuration, configPath: path)

        case .carryInventory:
            try await InventoryCache.carry(configuration: configuration, configPath: path, evidencePath: arguments[1])

        case .diagnoseTransitions:
            try await MailboxValidation.diagnoseTransitions(
                configuration: configuration, configPath: path, planPath: arguments[1],
                previousAuth: arguments.count == 4 ? arguments[3] : nil
            )

        case .validateMailboxes:
            try await GmailReadPacer.$indexing.withValue(true) {
                try await MailboxValidation.run(configuration: configuration, configPath: path, planPath: arguments[1])
            }

        case .apply:
            try await FixtureApply.run(configuration: configuration, configPath: path)

        case .activate:
            if arguments == ["activate", "--preview"] {
                try await ActivationReview.preview(configuration: configuration, configPath: path)
                break
            }
            try await ScheduledSync.activate(
                configuration: configuration, configPath: path, fixtureEvidencePath: arguments.count == 4 ? arguments[3] : nil
            )

        case .sync:
            do {
                try await ScheduledSync.run(configuration: configuration, configPath: path, log: log)
            } catch {
                if configuration.fixture != nil || path == LoginDeployment.configPath {
                    // Never persist arbitrary error descriptions or server response bodies.
                    let message = log.now.ISO8601Format() + " Scheduled sync failed. Check relay status.\n"
                    try? log.append(Data(message.utf8), failure: true)
                }
                throw error
            }

        case .status:
            try ScheduledSync.status(configuration: configuration, configPath: path).printReport(showAge: configuration.fixture == nil)

        case .recoveryReport:
            try await GapRecovery.report(configuration: configuration, configPath: path)

        case .recover:
            try await GapRecovery.run(configuration: configuration, configPath: path)

        case .poll:
            try await Poll.run(configuration: configuration, configPath: path)

        case .preview:
            let mailboxes = try await GmailAccess.verify(configuration: configuration)
            try await PreviewReport.build(using: mailboxes).printReport()

        case .verifyAuth:
            try await AuthValidation.verifyAuth(configuration: configuration)
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
