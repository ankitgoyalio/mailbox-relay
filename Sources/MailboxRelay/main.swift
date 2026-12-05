import Foundation

let usage = "Usage: mailbox-relay --config PATH <verify-auth|preview|poll|apply|status>"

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
    guard arguments.count == 1, let command = arguments.first,
          ["verify-auth", "preview", "poll", "apply", "status"].contains(command) else {
        throw RelayFailure(usage)
    }

    let configuration = try RelayConfiguration.load(from: path)
    switch command {
    case "apply":
        try await FixtureApply.run(configuration: configuration, configPath: path)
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
        print("Verified Primary mailbox (\(configuration.primaryEmail)).")
        print("Verified Secondary mailbox (\(configuration.secondaryEmail)).")
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
