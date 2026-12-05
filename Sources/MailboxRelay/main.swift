import Foundation

let usage = """
    Usage: mailbox-relay --config PATH <verify-auth|preview|poll|apply|status|recovery-report>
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
    if command == "recover", arguments == ["recover"] {
        throw RelayFailure("Recovery requires --approve. Review the recovery-report before approving a fresh checkpoint.")
    }
    guard arguments == ["recover", "--approve"]
        || (arguments.count == 1 && ["verify-auth", "preview", "poll", "apply", "status", "recovery-report"].contains(command)) else {
        throw RelayFailure(usage)
    }

    let configuration = try RelayConfiguration.load(from: path)
    switch command {
    case "apply":
        try await FixtureApply.run(configuration: configuration, configPath: path)
    case "status":
        try RelayState.readStatus(configuration: configuration, configPath: path).printReport()
    case "recovery-report":
        let status = try RelayState.readStatus(configuration: configuration, configPath: path)
        try await GapRecovery.printReport(status: status) {
            try await GmailAccess.verify(configuration: configuration)
        }
    case "recover":
        try await RelayState.withExclusiveAccess(configuration: configuration, configPath: path) { state in
            try await GapRecovery.recover(state: state) {
                try await GmailAccess.verify(configuration: configuration)
            }
        }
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
        print("Verified Primary mailbox (\(configuration.primaryEmail)).")
        print("Verified Secondary mailbox (\(configuration.secondaryEmail)).")
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
