// EnvironmentCLITests.swift

import Foundation
import Testing

extension CLIIntegrationTests {
    struct EnvironmentCLITests {
        @Test
        func installationRejectsAnUnpairedRelay() throws {
            let scratch = try ScratchDirectory()
            let source = try RelayProcess.executable()
            let copy = scratch.file(source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: copy)
            let result = try RelayProcess(["--verify-installation"], executable: copy).wait()
            #expect(result.status != 0)
            #expect(result.stderr.contains("signed relay and Keychain helper"))
        }

        @Test
        func liveStatusRequiresTheInstalledEnvironment() throws {
            var configuration = RelayConfiguration("http://127.0.0.1:1")
            configuration.fixture = nil
            let relay = try RelayCLI(configuration)
            let status = try relay.run("status")
            #expect(status.status != 0)
            #expect(status.stderr.contains("installed Homebrew configuration"))
            try #expect(relay.scratch.contents() == ["relay.json"])
        }

        @Test
        func foreignConfigurationCannotOpenStateOrScheduleSync() throws {
            let scratch = try ScratchDirectory()
            let config = scratch.file("relay.json")
            let identity = try RelayProcess(["--environment"]).wait().successful()
            try writeJSON([
                "environment": identity == "production\n" ? "development" : "production",
                "primaryEmail": primaryEmail, "secondaryEmail": secondaryEmail,
                "fixture": ["baseURL": "http://127.0.0.1:1"]
            ], to: config)
            var commands = ["status", "sync"]
            #if DEBUG && !MBRELAY_CONFIGURED
            commands.append("disconnect")
            #endif
            for command in commands {
                let result = try RelayProcess(["--config", config.path, command]).wait()
                #expect(result.status != 0)
                #expect(result.stderr.contains("environment"))
            }
            try #expect(scratch.contents() == ["relay.json"])
        }

        @Test
        func buildIdentifiesItsEnvironmentBeforeSetup() throws {
            #if MBRELAY_PRODUCTION
            let expected = "production"
            #else
            let expected = "development"
            #endif
            let identity = try RelayProcess(["--environment"]).wait().successful()
            #expect(identity == expected + "\n")
            let setup = try RelayProcess(["setup"]).wait()
            #expect(setup.stdout.contains("Environment: " + expected))
            #expect(setup.stdout.contains("seven days after each account consents") == (expected == "development"))
        }
    }
}
