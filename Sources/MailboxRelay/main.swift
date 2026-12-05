import Foundation

let usage = "Usage: mailbox-relay --config PATH verify-auth"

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
    guard arguments == ["verify-auth"] else {
        throw RelayFailure(usage)
    }

    let configuration = try RelayConfiguration.load(from: path)
    _ = try await GmailAccess.verify(configuration: configuration)
    print("Verified Primary mailbox (\(configuration.primaryEmail)).")
    print("Verified Secondary mailbox (\(configuration.secondaryEmail)).")
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
