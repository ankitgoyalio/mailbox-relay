// SetupWizard.swift

import Darwin
import Foundation

enum SetupWizard {
    private struct ConsoleAccount {
        let role: MailboxRole
        let email: String
        let projectID: String?
    }

    static func run() async throws {
        print("Mailbox Relay · Google OAuth setup")
        print()
        print("Open the links and check the Google account and project before editing.")
        print("Press Ctrl+C to quit.")
        print()

        let primary = try response("Primary mailbox email")
        let secondary = try response("Secondary mailbox email")
        try RelayConfiguration.validateMailboxAddresses(primary: primary, secondary: secondary)

        print()
        print("Personal mode uses one project per mailbox and avoids the seven-day Testing expiry.")
        stage(
            1, "Create Personal mode clients",
            actions: [
                "Open each link as its mailbox. Only the account that creates the app can authorize it.",
                "Select an existing Personal project or create one for that mailbox.",
                "Choose Desktop app, review Google's terms, and continue.",
                "Download each client JSON before closing the dialog. Label it for its mailbox.",
                "Save the files privately outside the repository."
            ],
            path: "/auth/overview/personal", accounts: [
                ConsoleAccount(role: .primary, email: primary, projectID: nil),
                ConsoleAccount(role: .secondary, email: secondary, projectID: nil)
            ]
        )
        let primaryClient = try desktopClient(for: .primary)
        let secondaryClient = try desktopClient(for: .secondary)
        guard primaryClient.projectID != secondaryClient.projectID,
              primaryClient.clientID != secondaryClient.clientID else {
            throw RelayFailure("Choose a separate Personal mode Desktop client JSON for each mailbox.")
        }

        stage(
            2, "Enable Gmail API",
            actions: [
                "Click Enable in each project if the Gmail API is disabled.",
                "Use each mailbox's Desktop client to authorize its scope during enrollment.",
                "\(MailboxRole.primary.name)  \(MailboxRole.primary.scope.rawValue)",
                "\(MailboxRole.secondary.name)  \(MailboxRole.secondary.scope.rawValue)"
            ],
            path: "/apis/library/gmail.googleapis.com", accounts: [
                ConsoleAccount(role: .primary, email: primary, projectID: primaryClient.projectID),
                ConsoleAccount(role: .secondary, email: secondary, projectID: secondaryClient.projectID)
            ]
        )
        try advance()

        print()
        print("3/3  Authorize both Gmail accounts")
        print()
        print("  • Setup installs the relay service and Keychain helper if needed.")
        print("  • Enter your Mac administrator password when macOS prompts for it.")
        print("  • Open the Gmail consent links when they appear.")
        print()
        let enrollment = try response("Press Enter to prepare the Mac and authorize, or type later").lowercased()
        if enrollment == "later" {
            print("Google Cloud setup complete. Run setup again with the same JSON files to authorize.")
            return
        }
        guard enrollment.isEmpty else { throw RelayFailure("Press Enter to prepare the Mac and authorize, or type later.") }

        try await OAuthEnrollment.run(primary: primaryClient, primaryEmail: primary,
                                      secondary: secondaryClient, secondaryEmail: secondary)
    }

    private static func stage(
        _ number: Int,
        _ title: String,
        actions: [String],
        path: String,
        accounts: [ConsoleAccount]
    ) {
        print()
        print("\(number)/3  \(title)")
        print()
        for action in actions {
            print("  • \(action)")
        }
        print()
        print("  Google Cloud")
        for account in accounts {
            let project = account.projectID.map { " · \($0)" } ?? ""
            print("  \(account.role.name)\(project)")
            print("    \(consoleURL(path: path, account: account))")
        }
        print()
    }

    private static func consoleURL(path: String, account: ConsoleAccount) -> String {
        var console = URLComponents()
        console.scheme = "https"
        console.host = "console.cloud.google.com"
        console.path = path
        console.queryItems = account.projectID.map { [URLQueryItem(name: "project", value: $0)] }
        var chooser = URLComponents()
        chooser.scheme = "https"
        chooser.host = "accounts.google.com"
        chooser.path = "/AccountChooser"
        // Keep the nested URL and email in separate values, including literal plus signs.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        chooser.percentEncodedQueryItems = [
            URLQueryItem(name: "Email", value: account.email.addingPercentEncoding(withAllowedCharacters: unreserved)),
            URLQueryItem(name: "continue", value: console.string!.addingPercentEncoding(withAllowedCharacters: unreserved))
        ]
        return chooser.string!
    }

    private static func desktopClient(for role: MailboxRole) throws -> DesktopOAuthClient {
        let path = try response("\(role.name) Desktop client JSON path")
        return try DesktopOAuthClient.load(path: path, role: role)
    }

    private static func response(_ prompt: String) throws -> String {
        let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        print("  \(prompt):", terminator: interactive ? " " : "\n")
        fflush(nil)
        guard let line = readLine() else {
            if interactive { print() }
            throw RelayFailure("Google Cloud setup stopped before completion.")
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func advance() throws {
        while try !response("Press Enter when done").isEmpty {
            print("  Press Enter by itself to continue.")
        }
    }
}
