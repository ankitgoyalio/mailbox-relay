// SetupCLITests.swift

import Testing

extension CLIIntegrationTests {
    struct SetupCLITests {
        @Test
        func unconfiguredSetupStopsBeforeAskingForMailboxAddresses() throws {
            let scratch = try ScratchDirectory()
            let result = try RelayProcess(["setup"], directory: scratch.url).wait()

            #expect(result.status != 0)
            #expect(result.stderr.contains("configured Homebrew build"))
            #expect(result.stderr.contains("Deployment/build.py"))
            #expect(!result.stdout.contains("mailbox email"))
            #expect(!result.stdout.contains("console.cloud.google.com"))
        }

        @Test
        func enrollmentRejectsClientPathsAndOnlyAdvertisesTheCallbackOption() throws {
            let scratch = try ScratchDirectory()
            let help = try RelayProcess(["--help"], directory: scratch.url).wait().successful()
            #expect(help.contains("enroll-login [--callback-port PORT]"))
            #expect(!help.contains("CLIENT_JSON"))

            let result = try RelayProcess(["enroll-login", "primary.json", "secondary.json"], directory: scratch.url).wait()
            #expect(result.status != 0)
            #expect(result.stderr.contains("Usage:"))
            #expect(!result.stderr.contains("primary.json"))
        }
    }
}
