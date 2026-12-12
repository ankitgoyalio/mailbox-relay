// SetupCLITests.swift

import Darwin
import Foundation
import Testing

extension CLIIntegrationTests {
    struct SetupCLITests {
        #if MBRELAY_PRODUCTION
        let command = "mbrelay"
        #else
        let command = "mbrelay-dev"
        #endif

        @Test
        func setupIsAvailableBeforeARelayConfigExists() throws {
            let scratch = try ScratchDirectory()
            let help = try RelayProcess(["--help"], directory: scratch.url).wait()
            let setup = try RelayProcess(["setup"], directory: scratch.url).wait()

            #expect(help.status == 0, "\(help.stderr)")
            #expect(help.stdout.contains("\(command) setup"))
            #expect(help.stdout.contains("\(command) sync now"))
            #expect(setup.stdout.contains("Primary mailbox"))
        }

        @Test
        func personalSetupPrintsEachAccountsProjectLinksWithoutLaunchingABrowser() throws {
            let primary = "primary+relay@example.test"
            let secondary = "secondary+relay@example.test"
            let scratch = try ScratchDirectory()
            let primaryClient = try writeClient(in: scratch, "primary.json", project: "relay-primary")
            let secondaryClient = try writeClient(in: scratch, "secondary.json", project: "relay-secondary")
            let input = "\(primary)\n\(secondary)\n\(primaryClient.path)\n\(secondaryClient.path)\n\n\n"
            let marker = scratch.file("browser-launched")
            for opener in ["open", "osascript", "xdg-open"] {
                let program = scratch.file(opener)
                try Data("#!/bin/sh\nprintf 'called' > \"$RELAY_TEST_BROWSER_MARKER\"\n".utf8).write(to: program)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
            }
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = scratch.url.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
            environment["RELAY_TEST_BROWSER_MARKER"] = marker.path
            let result = try RelayProcess(
                ["setup"],
                directory: scratch.url,
                input: input,
                environment: environment
            ).wait()
            #expect(!FileManager.default.fileExists(atPath: marker.path))

            let output = try result.successful()
            #expect(!output.contains("\u{1B}"))
            #expect(!output.contains("/urls"))
            #expect(output.contains("\n2/3  Enable Gmail API\n\n  • Click Enable"))
            let links = output.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("https://") }
            let destinations = try links.map { try destination($0) }
            #expect(destinations.map(\.email) == [primary, secondary, primary, secondary])
            checkPaths(destinations)
            #expect(output.contains("avoids the seven-day Testing expiry"))
            #expect(output.contains("Choose Desktop app"))
            #expect(output.contains("Primary mailbox  https://www.googleapis.com/auth/gmail.metadata"))
            #expect(output.contains("Secondary mailbox  https://www.googleapis.com/auth/gmail.modify"))
            #expect(output.contains("3/3  Authorize both Gmail accounts"))
            #expect(output.contains("Homebrew"))
            #expect(!output.contains("legacy"))
            #expect(!output.contains("system installation"))
            #expect(output.contains("\(command) enroll-login"))
            #expect(!output.contains("administrator password"))
            #expect(output.contains("Google Cloud setup complete"))
            #expect(!output.contains("mailbox project ID:"))
            #expect(!output.contains("fixture-secret"))
        }

        @Test
        func personalModeRequiresDistinctProjects() throws {
            let scratch = try ScratchDirectory()
            let client = try writeClient(in: scratch, "client.json", project: "relay-shared")
            let input = "primary@example.test\nsecondary@example.test\n\(client.path)\n\(client.path)\n"
            let result = try RelayProcess(["setup"], directory: scratch.url, input: input).wait()

            #expect(result.status != 0)
            #expect(result.stderr.contains("Choose a separate Personal mode Desktop client JSON for each mailbox"))
            #expect(
                !(result.stdout.removingPercentEncoding ?? result.stdout).contains(
                    "/apis/library/gmail.googleapis.com"
                )
            )
        }

        @Test
        func rexShowsFullURLsByDefaultAndQuitsOnInterrupt() throws {
            let scratch = try ScratchDirectory()
            let primary = try writeClient(in: scratch, "primary.json", project: "relay-primary")
            let secondary = try writeClient(in: scratch, "secondary.json", project: "relay-secondary")
            let input = "primary@example.test\nsecondary@example.test\n\(primary.path)\n\(secondary.path)\n"

            var master: Int32 = -1
            var slave: Int32 = -1
            guard openpty(&master, &slave, nil, nil, nil) == 0 else {
                throw IntegrationError("Couldn't open a pseudoterminal: \(errno)")
            }
            let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
            let controller = FileHandle(fileDescriptor: master, closeOnDealloc: true)
            var mode = termios()
            guard tcgetattr(slave, &mode) == 0 else { throw IntegrationError("Couldn't read terminal settings") }
            cfmakeraw(&mode)
            guard tcsetattr(slave, TCSANOW, &mode) == 0 else {
                throw IntegrationError("Couldn't set raw terminal mode")
            }

            var environment = ProcessInfo.processInfo.environment
            environment["TERM"] = "xterm-rex"
            let child = try RelayProcess(
                ["setup"],
                directory: scratch.url,
                environment: environment,
                terminal: terminal
            )
            try terminal.close()
            try controller.write(contentsOf: Data(input.utf8))

            let transcript = try readTranscript(from: master, until: "Press Enter when done:")
            child.process.interrupt()
            let result = try child.wait(seconds: 5)

            #expect(transcript.contains("Press Ctrl+C to quit."))
            #expect(transcript.contains("Primary mailbox email:   Secondary mailbox email: "))
            #expect(!transcript.contains("/urls"))
            #expect(!transcript.contains("\u{1B}"))
            let lines = transcript.components(separatedBy: "\n")
            let links = zip(lines, lines.dropFirst()).filter {
                $0.1.hasPrefix("    https://accounts.google.com/AccountChooser?")
            }
            #expect(
                links.map { $0.0.trimmingCharacters(in: .whitespaces) } == [
                    "Primary mailbox", "Secondary mailbox",
                    "Primary mailbox · relay-primary", "Secondary mailbox · relay-secondary"
                ]
            )
            let destinations = try links.map { try destination($0.1.trimmingCharacters(in: .whitespaces)) }
            checkPaths(destinations)
            #expect(!transcript.contains("Google Cloud setup complete."))
            #expect(result.status == -SIGINT, "\(result.stderr)")
        }

        @Test
        func refusesToContinueWithTheSameMailboxTwice() throws {
            let result = try RelayProcess(["setup"], input: "example@gmail.com\nExample@gmail.com\n").wait()

            #expect(result.status != 0)
            #expect(result.stderr.lowercased().contains("distinct"))
            #expect(!result.stdout.contains("https://"))
        }

        @Test
        func endOfInputBeforeTheNextStageStopsPrintingSetupLinks() throws {
            let result = try RelayProcess(["setup"], input: "primary@example.test\nsecondary@example.test\n").wait()

            #expect(result.status != 0)
            #expect(result.stderr.lowercased().contains("stopped before completion"))
            #expect(
                !(result.stdout.removingPercentEncoding ?? result.stdout).contains(
                    "/apis/library/gmail.googleapis.com"
                )
            )
        }

        private func writeClient(in directory: ScratchDirectory, _ filename: String, project: String) throws -> URL
        {
            let file = directory.file(filename)
            try writeJSON(
                [
                    "installed": [
                        "project_id": project,
                        "client_id": "\(project).apps.googleusercontent.com",
                        "client_secret": "fixture-secret"
                    ]
                ],
                to: file
            )
            return file
        }

        private func destination(_ link: String) throws -> (email: String, url: URLComponents) {
            let chooser = try #require(URLComponents(string: link))
            let query = try #require(chooser.queryItems)
            let continuation = try #require(query.first { $0.name == "continue" }?.value)
            let destination = try #require(URLComponents(string: continuation))
            let email = try #require(query.first { $0.name == "Email" }?.value)
            #expect(chooser.host == "accounts.google.com")
            #expect(destination.host == "console.cloud.google.com")
            return (email, destination)
        }

        private func checkPaths(_ destinations: [(email: String, url: URLComponents)]) {
            #expect(
                destinations.map { $0.url.path } == [
                    "/auth/overview/personal", "/auth/overview/personal",
                    "/apis/library/gmail.googleapis.com", "/apis/library/gmail.googleapis.com"
                ]
            )
            #expect(
                destinations.map { $0.url.query ?? "" } == [
                    "", "", "project=relay-primary", "project=relay-secondary"
                ]
            )
        }

        private func readTranscript(from descriptor: Int32, until prompt: String) throws -> String {
            let deadline = Date(timeIntervalSinceNow: 5)
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while !String(decoding: output, as: UTF8.self).contains(prompt) {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { break }
                var input = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&input, 1, Int32(remaining * 1000))
                if ready < 0, errno == EINTR { continue }
                guard ready > 0 else { break }
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                output.append(contentsOf: buffer.prefix(count))
            }
            let transcript = String(decoding: output, as: UTF8.self)
            try #require(transcript.contains(prompt), "Terminal output: \(transcript)")
            return transcript
        }
    }
}
