import Foundation

let usage = "Usage: mailbox-relay --config PATH <verify-auth|preview>"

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
          ["verify-auth", "preview"].contains(command) else {
        throw RelayFailure(usage)
    }

    let configuration = try RelayConfiguration.load(from: path)
    let mailboxes = try await GmailAccess.verify(configuration: configuration)
    if command == "preview" {
        let report = try await PreviewReport.build(using: mailboxes)
        report.printReport()
    } else {
        print("Verified Primary mailbox (\(configuration.primaryEmail)).")
        print("Verified Secondary mailbox (\(configuration.secondaryEmail)).")
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
