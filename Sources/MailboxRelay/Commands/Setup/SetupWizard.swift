// SetupWizard.swift

import Darwin
import Foundation

enum SetupWizard {
    static func run() async throws {
        print("Mailbox Relay · Google OAuth setup")
        print("Environment: \(RelayBuild.environment)")
        print()
        try await OAuthEnrollment.runAtLogin(callbackPort: 0, setup: true)
        try LoginDeployment.Homebrew().requestInitialIndexing()
    }

    static func prepareInstallation(_ installation: LoginDeployment.Homebrew) throws {
        try installation.prepare {
            print("Primary mailbox supplies read status. Secondary mailbox receives read-status updates.")
            let primary = try response("Primary mailbox email")
            let secondary = try response("Secondary mailbox email")
            try RelayConfiguration.validateMailboxAddresses(primary: primary, secondary: secondary)
            return (primary, secondary)
        }
    }

    private static func response(_ prompt: String) throws -> String {
        let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        print("  \(prompt):", terminator: interactive ? " " : "\n")
        fflush(nil)
        guard let line = readLine() else {
            if interactive { print() }
            throw RelayFailure("Mailbox setup stopped before completion.")
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
