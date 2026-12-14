// EnrollmentCLITests.swift

#if DEBUG && !MBRELAY_CONFIGURED
import CryptoKit
import Foundation
import Testing

extension CLIIntegrationTests {
    struct EnrollmentCLITests {
        @Test
        func repeatingSetupReportsCurrentSyncStateWithoutReplacingCredentialsOrRestartingIndexing() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                if request.path.hasPrefix("/gmail/") { return mailbox.response(to: request) }
                return consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            func check(_ expected: String) throws {
                let before = try relay.success("status")
                server.clearRequests()
                let output = try relay.success("setup")
                #expect(output.contains(expected))
                #expect(!output.contains("Writes remain paused"))
                #expect(!output.contains("will index both mailboxes"))
                #expect(!output.contains("p-existing"))
                #expect(server.requests.map(\.path) == [profilePath, profilePath])
                try #expect(relay.success("status") == before)
            }
            try check("Sync: paused during initial indexing")
            try relay.success("sync")
            try check("Sync: paused pending validation and approval")
            let plan = relay.scratch.file("plan.json")
            try writeValidationPlan(to: plan, start: "90", identities: [
                "forwarded": "forwarded", "directWithoutFilter": "directWithoutFilter", "directWithFilter": "directWithFilter"
            ])
            let evidence = relay.scratch.file("evidence.json")
            try Data(relay.success("validate-mailboxes", plan.path).utf8).write(to: evidence)
            try check("Sync: paused pending approval")
            try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]
            ])
            try #require(relay.success("sync").contains("Pending updates: 1"))
            try check("Sync: active")
            var replacement = RelayConfiguration(server.baseURL)
            replacement.fixture?["primary"] = ["accessToken": "renewed", "scopes": [scopePrefix + "gmail.metadata"]]
            try replacement.write(to: relay.config)
            try check("renew activation approval")
            try #expect(relay.success("status").contains("Activation: inactive"))
            try RelayConfiguration(server.baseURL).write(to: relay.config)
            mailbox.history[HistoryPage("105")] = GmailResponse(404)
            try #require(relay.run("sync").status != 0)
            try check("recovery-report")
        }

        @Test(arguments: ["", "Primary@example.test\n"])
        func setupRequiresTwoDistinctAddressesBeforeConsent(secondary: String) throws {
            let root = try ScratchDirectory()
            let google = try FakeGmail(consent)
            try Data().write(to: root.file("brew"))
            let environment = ["MBRELAY_FIXTURE_ROOT": root.url.resolvingSymlinksInPath().path, "MBRELAY_FIXTURE_URL": google.baseURL]
            let result = try RelayProcess(["setup"], input: "primary@example.test\n" + secondary, environment: environment).wait()

            #expect(result.status != 0)
            #expect(result.stderr.contains(secondary.isEmpty ? "stopped before completion" : "distinct"))
            #expect(google.requests.isEmpty)
        }

        @Test
        func freshHomebrewSetupRegistersBeforeConsentAndSupportsInstalledCommands() throws {
            let root = try ScratchDirectory()
            let home = root.url.resolvingSymlinksInPath()
            #if MBRELAY_PRODUCTION
            let name = "mbrelay", directory = "MailboxRelay-production"
            #else
            let name = "mbrelay-dev", directory = "MailboxRelay-dev"
            #endif
            let config = home.appendingPathComponent(directory + "/relay.json")
            let job = "sh.brew.\(name)"
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "Label": job, "ProgramArguments": [home.appendingPathComponent("mbrelay").path, "--config", config.path, "sync"]
            ], format: .xml, options: 0)
            try Data().write(to: root.file("mbrelay"))
            try Data("""
                #!/bin/sh
                test "$*" = "services start \(name)" && test -f "\(directory)/relay.json" || exit 1
                cp service "\(job).plist"
                """.utf8).write(to: root.file("brew"))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.file("brew").path)
            let google = try FakeGmail(consent)
            let environment = ["MBRELAY_FIXTURE_ROOT": home.path, "MBRELAY_FIXTURE_URL": google.baseURL]
            let input = primaryEmail + "\n" + secondaryEmail + "\n"
            let failed = try RelayProcess(["setup"], input: input, environment: environment).wait()
            try #require(failed.status != 0)
            #expect(google.requests.isEmpty)
            try plist.write(to: root.file("service"))
            let launchctl = root.file("launchctl")
            try Data("""
                #!/bin/sh
                echo "$*" >> calls
                """.utf8).write(to: launchctl)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launchctl.path)
            let setup = try RelayProcess(["setup"], input: input, environment: environment).wait().successful()
            let calls = root.file("calls")
            try #expect(String(contentsOf: calls, encoding: .utf8) == "kickstart gui/\(getuid())/\(job)\n")
            try FileManager.default.removeItem(at: calls)
            #expect(setup.contains("Writes remain paused"))
            #expect(setup.contains("background"))
            #expect(setup.contains("validation and explicit activation approval"))
            #expect(!google.requests.contains { $0.path == messagesPath })
            #expect(google.requests.compactMap { $0.query["login_hint"]?.first } == [primaryEmail, secondaryEmail])
            let attributes = try FileManager.default.attributesOfItem(atPath: config.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)

            func trigger() throws -> CLIResult {
                try RelayProcess(["sync", "now"], environment: environment).wait(seconds: 3)
            }

            let jobFile = root.file(job + ".plist")
            var overridden = try #require(PropertyListSerialization.propertyList(from: plist, format: nil) as? JSONObject)
            overridden["Program"] = "/usr/bin/false"
            try PropertyListSerialization.data(fromPropertyList: overridden, format: .xml, options: 0).write(to: jobFile)
            try #expect(trigger().stderr.contains("LaunchAgent"))
            try plist.write(to: jobFile)

            google.clearRequests()
            let lock = try FileHandle(forUpdating: config.appendingPathExtension("sqlite3.lock"))
            try #require(flock(lock.fileDescriptor, LOCK_EX) == 0)
            let busy = try trigger()
            try lock.close()
            #expect(busy.status != 0)
            #expect(busy.stderr.contains("busy"))

            let requested = try trigger().successful()
            #expect(requested.contains("Writes remain paused"))
            #expect(requested.contains("\(name) status"))
            try #expect(String(contentsOf: calls, encoding: .utf8) == "kickstart gui/\(getuid())/\(job)\n")
            #expect(google.requests.isEmpty)

            let disconnected = try RelayProcess(["--config", config.path, "disconnect"]).wait()
            #expect(disconnected.stdout.contains("Disconnected"))
            let status = try RelayProcess(["status"], environment: environment).wait().successful()
            #expect(status.contains("Activation: inactive"))
            #expect(status.contains("Run \(name) reconnect"))
            try FileManager.default.removeItem(at: calls)
            let blocked = try trigger()
            #expect(blocked.status != 0)
            #expect(blocked.stderr.contains("\(name) reconnect"))
            #expect(!FileManager.default.fileExists(atPath: calls.path))
        }

        @Test(arguments: ["wrong account", "extra scope", "canceled"])
        func reconnectDiscardsBothGrantsWhenSecondaryConsentFails(_ problem: String) throws {
            let google = try FakeGmail { request in
                if problem == "wrong account", request.token == secondaryToken {
                    return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "42"])
                }
                if problem == "extra scope", request.path == "/token", form(request)["code"] == ["secret-secondary"] {
                    var token = consent(request).body
                    token["scope"] = scopePrefix + "gmail.modify " + scopePrefix + "gmail.send"
                    return GmailResponse(200, token)
                }
                if problem == "canceled", request.query["login_hint"] == [secondaryEmail],
                   let redirect = request.query["redirect_uri"]?.first, let state = request.query["state"]?.first,
                   let url = URL(string: "\(redirect)?state=\(state)&error=access_denied") {
                    URLSession.shared.dataTask(with: url) { _, _, _ in }.resume()
                    return GmailResponse(200)
                }
                return consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            let result = try relay.run("reconnect")
            #expect(result.status != 0)
            assertRedacted(result)
            #expect(result.stdout.contains("Verified the Primary mailbox"))
            #expect(result.stderr.contains("No grants were saved"))
            #expect(!google.requests.contains { $0.path == "/enroll-login-pair" })
        }

        @Test
        func reconnectRejectsUnconfiguredInstallAndDifferentPairBeforeConsent() throws {
            let missing = try RelayProcess(["reconnect"]).wait()
            #expect(missing.status != 0)
            #expect(missing.stderr.contains("Desktop client"))
            let google = try FakeGmail(consent)
            var configuration = RelayConfiguration(google.baseURL)
            let relay = try RelayCLI(configuration)
            try relay.success("reconnect")
            google.clearRequests()
            configuration.secondaryMailbox = "other@example.test"
            try configuration.write(to: relay.config)
            try #expect(relay.run("reconnect").status != 0)
            #expect(google.requests.isEmpty)
        }

        @Test(arguments: ["primary", "secondary"])
        func reconnectReplacesOnlyTheRequestedGrant(_ role: String) throws {
            let google = try FakeGmail(consent)
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            let result = try relay.run("reconnect", role)
            assertRedacted(result)
            try #expect(result.successful().contains("paused"))
            let hints = google.requests.compactMap { $0.query["login_hint"]?.first }
            #expect(hints == [role == "primary" ? primaryEmail : secondaryEmail])
            let saved = try #require(google.requests.last { $0.path == "/enroll-login-pair" })
            let grants = try JSONDecoder().decode([String: [String: String]].self, from: saved.body)
            #expect(Array(grants.keys) == [role])
            #expect(grants[role]?["refreshToken"] == "private-\(role)")
        }

        @Test
        func interruptedReplacementPausesSyncUntilBothGrantsAreRestored() throws {
            let saving = TestSignal(), resume = TestSignal()
            defer { resume.signal() }
            let google = try FakeGmail { request in
                if request.path == "/enroll-login-pair" {
                    saving.signal()
                    _ = resume.wait(5)
                }
                return consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            let replacement = try relay.start(["reconnect", "primary"])
            try #require(saving.wait(3))
            replacement.stop()
            resume.signal()
            try #expect(relay.success("status").contains("interrupted"))
            google.clearRequests()
            try relay.success("sync")
            #expect(google.requests.isEmpty)
            try relay.success("reconnect")
            try #expect(relay.success("status").contains("Waiting for scheduled authentication"))
        }

        @Test
        func disconnectPersistsUntilBothNewGrantsAreSaved() throws {
            let allowSave = TestSignal()
            let google = try FakeGmail { request in
                if request.path == "/revoke" { return GmailResponse(200) }
                if request.path == "/enroll-login-pair", !allowSave.isSet { return GmailResponse(500) }
                return consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            try relay.success("disconnect")
            try #expect(relay.run("setup").status != 0)
            try #expect(relay.success("status").contains("Disconnected"))
            allowSave.signal()
            try relay.success("reconnect", "primary")
            try #expect(relay.success("status").contains("reconnect secondary"))
            try relay.success("reconnect", "secondary")
            try #expect(relay.success("sync").contains("Activation: inactive"))
            google.clearRequests()
            try relay.success("disconnect")
            #expect(google.requests.map(\.path) == ["/revoke", "/revoke"])
        }

        @Test
        func omittedRefreshLifetimeDoesNotEstablishDurability() throws {
            let google = try FakeGmail(consent)
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            let output = try relay.success("setup")
            #if MBRELAY_PRODUCTION
            #expect(!output.contains("External Testing"))
            #expect(output.contains("verify grant durability"))
            #expect(!output.contains("temporaryGrantsAccepted"))
            #else
            #expect(output.contains("External Testing"))
            #expect(output.contains("temporaryGrantsAccepted"))
            #expect(output.contains("cannot establish production durability"))
            #expect(output.contains("seven days after each account consents"))
            #expect(output.contains("even if Google omits the lifetime"))
            #endif
            try #expect(relay.success("status").contains("Activation: inactive"))
        }

        @Test(arguments: ["primary", "secondary"])
        func explicitRefreshLifetimeIsForDevelopmentOnly(_ role: String) throws {
            let google = try FakeGmail { request in
                let response = consent(request)
                guard request.path == "/token", form(request)["code"] == ["secret-\(role)"] else {
                    return response
                }
                var token = response.body
                token["refresh_token_expires_in"] = 604_800
                return GmailResponse(200, token)
            }
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            let result = try relay.run("setup")
            assertRedacted(result)
            let saved = google.requests.contains { $0.path == "/enroll-login-pair" }
            #if MBRELAY_PRODUCTION
            #expect(result.status != 0)
            #expect(result.stderr.contains("time-limited"))
            #expect(result.stderr.contains(role.capitalized + " mailbox"))
            #expect(!saved)
            #else
            let output = try result.successful()
            #expect(output.contains("seven days after each account consents"))
            #expect(saved)
            #endif
            try #expect(relay.success("sync").contains("Activation: inactive"))
        }

        @Test
        func failedPairSaveLeavesSetupUnapprovedAndCanBeRetried() throws {
            let fail = TestSignal()
            let google = try FakeGmail { request in
                if request.path == "/enroll-login-pair", !fail.isSet {
                    fail.signal()
                    return GmailResponse(500, ["error": "private-secondary"])
                }
                return consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            let result = try relay.run("setup")
            #expect(result.status != 0)
            #expect(result.stderr.contains("could not save both grants"))
            #expect(result.stderr.contains("paused"))
            assertRedacted(result)
            try #expect(relay.success("status").contains("Activation: inactive"))
            try #expect(relay.success("setup").contains("paused"))
        }

        @Test(arguments: ["swapped", "duplicate", "unexpected", "broader", "wrong"])
        func rejectsIncorrectMailboxOrScopeBeforeSaving(_ problem: String) throws {
            let google = try FakeGmail { request in
                let response = consent(request)
                var body = response.body
                if request.path == "/gmail/v1/users/me/profile" {
                    if problem == "swapped" {
                        body["emailAddress"] = request.token == primaryToken ? secondaryEmail : primaryEmail
                    } else if problem == "duplicate" {
                        body["emailAddress"] = primaryEmail
                    } else if problem == "unexpected" {
                        body["emailAddress"] = "other@example.test"
                    }
                } else if request.path == "/token", form(request)["code"] == ["secret-secondary"] {
                    if problem == "broader" {
                        body["scope"] = scopePrefix + "gmail.modify " + scopePrefix + "gmail.send"
                    } else if problem == "wrong" {
                        body["scope"] = scopePrefix + "gmail.metadata"
                    }
                }
                return GmailResponse(response.status, body)
            }
            let result = try RelayCLI(RelayConfiguration(google.baseURL)).run("setup")
            #expect(result.status != 0)
            #expect(result.stderr.contains("mailbox"))
            #expect(result.stderr.contains("No grants were saved"))
            #expect(!google.requests.contains { $0.path == "/enroll-login-pair" })
            assertRedacted(result)
        }

        @Test(arguments: ["error=access_denied", "code=secret-secondary&code", "code=secret-secondary&error=denied"])
        func rejectedSecondaryCallbackDiscardsBothGrants(_ callback: String) throws {
            let google = try FakeGmail { request in
                guard request.path == "/o/oauth2/v2/auth", request.query["login_hint"] == [secondaryEmail],
                      let redirect = request.query["redirect_uri"]?.first,
                      let state = request.query["state"]?.first else { return consent(request) }
                let stale = URL(string: "\(redirect)?state=wrong&code=stale")!
                let current = URL(string: "\(redirect)?state=\(state)&\(callback)")!
                URLSession.shared.dataTask(with: stale) { _, response, _ in
                    #expect((response as? HTTPURLResponse)?.statusCode == 404)
                    URLSession.shared.dataTask(with: current) { _, _, _ in }.resume()
                }.resume()
                return GmailResponse(200)
            }
            let result = try RelayCLI(RelayConfiguration(google.baseURL)).run("setup")
            #expect(result.status != 0)
            #expect(result.stderr.contains("Secondary mailbox"))
            #expect(google.requests.filter { $0.path == "/token" }.count == 1)
            #expect(!google.requests.contains { $0.path == "/enroll-login-pair" })
            assertRedacted(result)
        }

        @Test
        func duplicateRefreshTokenCannotReachStorage() throws {
            let google = try FakeGmail { request in
                let response = consent(request)
                guard request.path == "/token" else { return response }
                var token = response.body
                token["refresh_token"] = "shared-refresh"
                return GmailResponse(200, token)
            }
            let result = try RelayCLI(RelayConfiguration(google.baseURL)).run("setup")
            #expect(result.status != 0)
            #expect(result.stderr.contains("separate refresh tokens"))
            #expect(!google.requests.contains { $0.path == "/enroll-login-pair" })
        }

        @Test
        func setupObtainsTwoIndependentOfflineConsentsAndLeavesWritesPaused() throws {
            let google = try FakeGmail(consent)
            let relay = try RelayCLI(RelayConfiguration(google.baseURL))
            let result = try relay.run("setup")
            let output = try result.successful()
            assertRedacted(result)
            #expect(output.contains("Primary mailbox"))
            #expect(output.contains("Secondary mailbox"))
            #expect(output.contains("paused"))
            let requests = google.requests
            let consents = requests.filter { $0.path == "/o/oauth2/v2/auth" }.map(\.query)
            let exchanges = requests.filter { $0.path == "/token" }
            try #require(consents.count == 2 && exchanges.count == 2)
            #expect(consents[0]["state"] != consents[1]["state"])
            #expect(consents[0]["code_challenge"] != consents[1]["code_challenge"])
            for (index, email) in [primaryEmail, secondaryEmail].enumerated() {
                let query = consents[index]
                let scope = index == 0 ? "gmail.metadata" : "gmail.modify"
                #expect(query["scope"] == [scopePrefix + scope])
                #expect(query["login_hint"] == [email])
                #expect(query["client_id"] == ["fixture-client"])
                #expect(query["access_type"] == ["offline"])
                #expect(query["prompt"] == ["consent"])
                #expect(query["code_challenge_method"] == ["S256"])
                let fields = form(exchanges[index])
                #expect(fields["client_id"] == query["client_id"])
                #expect(fields["redirect_uri"] == query["redirect_uri"])
                #expect(fields["grant_type"] == ["authorization_code"])
                let verifier = try #require(fields["code_verifier"]?.first)
                let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
                #expect(query["code_challenge"] == [challenge])
            }
            #expect(requests.map(\.path) == [
                "/o/oauth2/v2/auth", "/token", "/gmail/v1/users/me/profile",
                "/o/oauth2/v2/auth", "/token", "/gmail/v1/users/me/profile", "/enroll-login-pair"
            ])
            let pair = try JSONDecoder().decode([String: [String: String]].self, from: requests.last!.body)
            #expect(pair["primary"]?["refreshToken"] == "private-primary")
            #expect(pair["secondary"]?["refreshToken"] == "private-secondary")
            try #expect(relay.success("sync").contains("Activation: inactive"))
            #expect(!google.requests.contains { $0.path.hasSuffix("/modify") })
        }
    }
}

private func assertRedacted(_ result: CLIResult) {
    for secret in ["secret-primary", "secret-secondary", "private-primary", "private-secondary",
                   primaryToken, secondaryToken, "fixture-secret", "stale"] {
        #expect(!(result.stdout + result.stderr).contains(secret))
    }
}

private func form(_ request: GmailRequest) -> [String: [String]] {
    GmailRequest("POST", "/?" + String(decoding: request.body, as: UTF8.self)).query
}

func consent(_ request: GmailRequest) -> GmailResponse {
    switch request.path {
        case "/o/oauth2/v2/auth":
            let query = request.query
            let role = query["login_hint"] == [primaryEmail] ? "primary" : "secondary"
            guard let redirect = query["redirect_uri"]?.first, redirect.hasPrefix("http://127.0.0.1:"),
                  let state = query["state"]?.first,
                  let url = URL(string: "\(redirect)?state=\(state)&code=secret-\(role)") else { return GmailResponse(400) }
            URLSession.shared.dataTask(with: url) { _, _, _ in }.resume()
            return GmailResponse(200)

        case "/token":
            let primary = form(request)["code"] == ["secret-primary"]
            return GmailResponse(200, [
                "access_token": primary ? primaryToken : secondaryToken, "token_type": "Bearer", "expires_in": 3600,
                "refresh_token": primary ? "private-primary" : "private-secondary",
                "scope": scopePrefix + (primary ? "gmail.metadata" : "gmail.modify")
            ])

        case "/gmail/v1/users/me/profile":
            return GmailResponse(200, [
                "emailAddress": request.token == primaryToken ? primaryEmail : secondaryEmail, "historyId": "42"
            ])

        case "/enroll-login-pair": return GmailResponse(204)

        case messagesPath: return GmailResponse(200, ["messages": []])

        default: return GmailResponse(404)
    }
}
#endif
