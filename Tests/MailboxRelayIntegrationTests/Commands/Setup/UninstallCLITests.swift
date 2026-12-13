// UninstallCLITests.swift

import Foundation
import Testing

#if DEBUG && !MBRELAY_CONFIGURED
#if MBRELAY_PRODUCTION
private let selectedDirectory = "MailboxRelay-production", otherEnvironment = "MailboxRelay-dev"
private let logsName = "Logs-production", formula = "mbrelay"
#else
private let selectedDirectory = "MailboxRelay-dev", otherEnvironment = "MailboxRelay-production"
private let logsName = "Logs-development", formula = "mbrelay-dev"
#endif

extension CLIIntegrationTests {
    struct UninstallCLITests {
        @Test
        func cancellationLeavesInstallationUntouched() throws {
            let installation = try Installation()
            for answer in ["", "no", "y"] {
                let result = try installation.start(answer).wait()
                #expect(result.stdout.contains("other installations"))
                #expect(result.stdout.contains("Keychain"))
                #expect(result.stdout.contains("Canceled"))
                try #expect(installation.root.contents() == [selectedDirectory, "brew", "grants.json"])
                try #expect(Data(contentsOf: installation.file("relay.json")).count > 0)
            }
        }

        @Test
        func mixedRevocationStillRemovesLocalInstallation() throws {
            let server = try FakeGmail { request in
                GmailResponse(request.body == Data("token=primary-fixture-token".utf8) ? 200 : 503)
            }
            let installation = try Installation(origin: server.baseURL)
            for name in ["relay.json.sqlite3", "relay.json.sqlite3-wal", "sync-approval.json", "recovery-approval.json",
                         "gmail-pacing", "gmail-pacing.lock", "gmail-pacing.primary", "gmail-pacing.secondary",
                         "relay.json.sqlite3.primary.inventory", "relay.json.sqlite3.primary.inventory.lock",
                         "relay.json.sqlite3.secondary.inventory", "relay.json.sqlite3.secondary.inventory-journal",
                         "validation-plan.json", "validation.err", "validation.jsonl", "notes"] {
                try Data("private".utf8).write(to: installation.file(name))
            }
            let logs = installation.file(logsName)
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
            for name in ["validation.2026-10-10.err", "validation.2026-11-01.jsonl", "validation.mine.err"] {
                try Data().write(to: logs.appendingPathComponent(name))
            }
            let legacy = installation.root.file("MailboxRelay")
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let legacyConfig = legacy.appendingPathComponent("relay.json")
            try Data("preserve".utf8).write(to: legacyConfig)
            try Data().write(to: installation.root.file(otherEnvironment))
            let result = try installation.start().wait()
            #expect(server.requests == [
                GmailRequest("POST", "/revoke", body: Data("token=primary-fixture-token".utf8)),
                GmailRequest("POST", "/revoke", body: Data("token=secondary-fixture-token".utf8))
            ])
            #expect(result.stderr.contains("Secondary mailbox revocation unconfirmed"))
            #expect(!result.stderr.contains("Primary mailbox revocation unconfirmed"))
            #expect(result.stderr.contains("https://myaccount.google.com/connections"))
            #expect(result.stdout.contains("Local uninstall complete"))
            try #expect(String(contentsOf: installation.root.file("calls"), encoding: .utf8) == "services stop \(formula)\nuninstall --formula \(formula)\n")
            try #expect(installation.root.contents() == ["MailboxRelay", "MailboxRelay-dev", "MailboxRelay-production", "brew", "calls"])
            try #expect(String(contentsOf: legacyConfig, encoding: .utf8) == "preserve")
            try #expect(FileManager.default.contentsOfDirectory(atPath: installation.directory.path).sorted() == [logsName, "notes"])
            try #expect(FileManager.default.contentsOfDirectory(atPath: logs.path) == ["validation.mine.err"])
        }

        @Test
        func uninstallWaitsForValidationAndQueuedValidationCannotRecreateInventories() throws {
            let scanning = TestSignal(), finishScan = TestSignal()
            let revoking = TestSignal(), finishRemoval = TestSignal()
            defer { finishScan.signal(); finishRemoval.signal() }
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                if request.path == "/revoke" {
                    revoking.signal()
                    _ = finishRemoval.wait(5)
                    return GmailResponse(200)
                }
                if request.path == messagesPath, request.token == primaryToken {
                    scanning.signal()
                    _ = finishScan.wait(5)
                }
                return mailbox.response(to: request)
            }
            let installation = try Installation(origin: server.baseURL)
            let plan = installation.root.file("plan.json")
            try writeValidationPlan(to: plan, start: "90", identities: [
                "forwarded": "forwarded", "directWithoutFilter": "directWithoutFilter", "directWithFilter": "directWithFilter"
            ])
            let arguments = ["--config", installation.file("relay.json").path, "validate-mailboxes", plan.path]
            let active = try RelayProcess(arguments)
            try #require(scanning.wait(3))
            let uninstall = try installation.start()
            #expect(!revoking.wait(0.4))
            finishScan.signal()
            try #expect(active.wait().status == 0)
            try #require(revoking.wait(3))
            let queued = try RelayProcess(arguments)
            #expect(!queued.hasExited(within: 0.25))
            finishRemoval.signal()
            try #expect(uninstall.wait().stdout.contains("Local uninstall complete"))
            try #expect(queued.wait().status != 0)
            #expect(!FileManager.default.fileExists(atPath: installation.directory.path))
        }

        @Test
        func waitsForActiveWorkBeforeStoppingService() throws {
            let installation = try Installation()
            let lock = installation.file("relay.json.sqlite3.lock")
            try Data().write(to: lock)
            let handle = try FileHandle(forWritingTo: lock)
            try #require(flock(handle.fileDescriptor, LOCK_EX) == 0)
            let uninstall = try installation.start()
            #expect(!uninstall.hasExited(within: 0.4))
            #expect(!FileManager.default.fileExists(atPath: installation.root.file("calls").path))
            try handle.close()
            let result = try uninstall.wait()
            #expect(result.stdout.contains("Local uninstall complete"))
            #expect(!FileManager.default.fileExists(atPath: lock.path))
        }

        @Test
        func offlineRetryAfterPackageFailureDoesNotNeedConfiguration() throws {
            let installation = try Installation()
            try Data("""
                #!/bin/sh
                echo "$@" >> calls
                if [ "$1" = uninstall ] && [ ! -f retry ]; then touch retry; exit 1; fi
                """.utf8).write(to: installation.root.file("brew"))
            let first = try installation.start().wait()
            #expect(first.status != 0)
            #expect(first.stderr.contains("Retry uninstall"))
            #expect(!FileManager.default.fileExists(atPath: installation.directory.path))
            let retry = try installation.start().wait()
            #expect(retry.stdout.contains("Local uninstall complete"))
            for result in [first, retry] {
                #expect(result.stderr.contains("Primary mailbox revocation unconfirmed"))
                #expect(result.stderr.contains("Secondary mailbox revocation unconfirmed"))
                #expect(result.stderr.contains("https://myaccount.google.com/connections"))
                #expect(!(result.stdout + result.stderr).contains(primaryToken))
            }
        }

        @Test
        func foreignConfigurationPreventsAllRemoval() throws {
            let server = try FakeGmail { _ in GmailResponse(200) }
            let installation = try Installation(origin: server.baseURL)
            var foreign = RelayConfiguration(server.baseURL)
            foreign.environment = formula == "mbrelay" ? "development" : "production"
            try foreign.write(to: installation.file("relay.json"))
            try #expect(installation.start().wait().status != 0)
            #expect(server.requests.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: installation.root.file("calls").path))
            #expect(FileManager.default.fileExists(atPath: installation.file("relay.json").path))
            #expect(FileManager.default.fileExists(atPath: installation.root.file("grants.json").path))
        }

        @Test
        func missingConfigurationStillRevokesAvailableCredentials() throws {
            let server = try FakeGmail { _ in GmailResponse(200) }
            let installation = try Installation(origin: server.baseURL)
            try FileManager.default.removeItem(at: installation.file("relay.json"))
            let result = try installation.start().wait()
            #expect(server.requests.map(\.path) == ["/revoke", "/revoke"])
            #expect(!result.stderr.contains("unconfirmed"))
            #expect(!FileManager.default.fileExists(atPath: installation.root.file("grants.json").path))
        }

        @Test
        func unsafeEntriesCannotRedirectCleanupOrPreventRemovalOfSafeFiles() throws {
            let installation = try Installation()
            let other = installation.root.file(otherEnvironment)
            let files = FileManager.default
            try files.createDirectory(at: other, withIntermediateDirectories: false)
            let target = other.appendingPathComponent("validation.2026-10-10.err")
            try Data("preserve".utf8).write(to: target)
            try files.createSymbolicLink(at: installation.file(logsName), withDestinationURL: other)
            try files.createSymbolicLink(at: installation.file("relay.json.sqlite3"), withDestinationURL: target)
            let first = try installation.start().wait()
            #expect(first.status != 0)
            try #expect(String(contentsOf: target, encoding: .utf8) == "preserve")
            #expect(!files.fileExists(atPath: installation.file("relay.json").path))
            try #expect(String(contentsOf: installation.root.file("calls"), encoding: .utf8) == "services stop \(formula)\n")
            try files.removeItem(at: installation.file(logsName))
            try files.removeItem(at: installation.file("relay.json.sqlite3"))
            try #expect(installation.start().wait().stdout.contains("Local uninstall complete"))
        }

        @Test
        func serviceMustBeUnregisteredBeforeCredentialsAreRemoved() throws {
            let server = try FakeGmail { _ in GmailResponse(200) }
            let installation = try Installation(origin: server.baseURL)
            let job = installation.root.file("sh.brew.\(formula).plist")
            try Data().write(to: job)
            let result = try installation.start().wait()
            #expect(result.status != 0)
            #expect(server.requests.isEmpty)
            #expect(FileManager.default.fileExists(atPath: installation.file("relay.json").path))
            #expect(FileManager.default.fileExists(atPath: installation.root.file("grants.json").path))
        }

        @Test
        func interruptedRevocationCanRetryAndQueuedSyncCannotRecreateState() throws {
            let started = TestSignal(), finish = TestSignal()
            let retryStarted = TestSignal(), finishRetry = TestSignal()
            defer { finish.signal(); finishRetry.signal() }
            let server = try FakeGmail { request in
                if request.body == Data("token=primary-fixture-token".utf8) {
                    started.signal()
                    _ = finish.wait(5)
                } else {
                    retryStarted.signal()
                    _ = finishRetry.wait(5)
                }
                return GmailResponse(200)
            }
            let installation = try Installation(origin: server.baseURL)
            let interrupted = try installation.start()
            try #require(started.wait(3))
            interrupted.stop()
            finish.signal()
            let retry = try installation.start()
            try #require(retryStarted.wait(3))
            let queued = try RelayProcess(["--config", installation.file("relay.json").path, "sync"])
            #expect(!queued.hasExited(within: 0.25))
            finishRetry.signal()
            try #expect(retry.wait().stdout.contains("Local uninstall complete"))
            try #expect(queued.wait().status != 0)
            #expect(server.requests.allSatisfy { $0.path == "/revoke" })
            #expect(!FileManager.default.fileExists(atPath: installation.directory.path))
        }

        private struct Installation {
            let root: ScratchDirectory
            let directory: URL

            init(origin: String = "http://127.0.0.1:1") throws {
                root = try ScratchDirectory()
                directory = root.file(selectedDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                try RelayConfiguration(origin).write(to: root.file("grants.json"))
                try RelayConfiguration(origin).write(to: directory.appendingPathComponent("relay.json"))
                try Data("""
                    #!/bin/sh
                    echo "$@" >> calls
                    """.utf8).write(to: root.file("brew"))
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.file("brew").path)
            }

            func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

            func start(_ answer: String = "uninstall") throws -> RelayProcess {
                try RelayProcess(["uninstall", "--fixture-root", root.url.path], input: answer + "\n")
            }
        }
    }
}
#endif
