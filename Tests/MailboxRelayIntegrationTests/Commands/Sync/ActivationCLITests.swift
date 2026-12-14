// ActivationCLITests.swift

import Foundation
import Testing

extension CLIIntegrationTests {
    struct ActivationCLITests {
        #if DEBUG && !MBRELAY_CONFIGURED
        @Test
        func loginScanDetectsExpiredSetupHistoryEvenWithCurrentInventories() throws {
            let mailbox = ActivationMailbox()
            var enrolling = true
            let server = try FakeGmail { request in
                if enrolling {
                    if request.path == profilePath, request.token == primaryToken {
                        return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "90"])
                    }
                    return consent(request)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            enrolling = false
            server.clearRequests()
            mailbox.history[HistoryPage("90")] = GmailResponse(404)
            let failure = try relay.run("sync")
            #expect(failure.stderr.contains("recovery-report"))
            #expect(failure.stdout.contains("Notification: Mailbox Relay — Indexing needs attention."))
            let paused = try relay.success("sync")
            #expect(paused.contains("Health: History gap"))
            #expect(!paused.contains("Notification:"))
            try #expect(relay.success("recovery-report").contains("Checkpoint: 90"))
            try relay.success("recover", "--approve")
            try #expect(relay.success("sync").contains("Activation: inactive"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func loginAfterWorkerTerminationResumesTheNextPageOnlyOnce() throws {
            let mailbox = ActivationMailbox()
            mailbox.primaryPages = [["p-existing"], mailbox.primary.keys.filter { $0 != "p-existing" }]
            let blocked = TestSignal(), release = TestSignal()
            defer { release.signal() }
            let server = try FakeGmail { request in
                if !request.path.hasPrefix("/gmail/") { return consent(request) }
                if request.token == primaryToken, request.path == messagesPath, request.query["pageToken"] != nil, !blocked.isSet {
                    blocked.signal()
                    _ = release.wait(6)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            let worker = try relay.start(["sync"])
            try #require(blocked.wait(3))
            let status = try relay.success("status")
            #expect(status.contains("Primary: scanning, 1 indexed, 0 reused, estimated total unknown"))
            #expect(status.contains("new msg/s, ETA unknown"))
            #expect(!status.contains("p-existing"))
            #expect(!status.contains("@example.test"))
            server.clearRequests()
            try #expect(relay.run("sync").stderr.contains("busy"))
            #expect(!server.requests.contains { $0.token == primaryToken })
            worker.stop()
            release.signal()
            server.clearRequests()
            try #expect(relay.success("sync").contains("Activation: inactive"))
            let pages = server.requests.filter { $0.token == primaryToken && $0.path == messagesPath }
            #expect(pages.count == 1)
            #expect(pages.first?.query["pageToken"] != nil)
        }

        @Test(arguments: [1, 5])
        func statusShowsIndependentScansAndFinalRefresh(total: Int) throws {
            let mailbox = ActivationMailbox()
            mailbox.primaryPages = [["p-existing"], mailbox.primary.keys.filter { $0 != "p-existing" }]
            let nextPage = TestSignal(), resume = TestSignal(), refreshing = TestSignal(), finish = TestSignal()
            defer { resume.signal(); finish.signal() }
            let server = try FakeGmail { request in
                if !request.path.hasPrefix("/gmail/") { return consent(request) }
                if request.token == primaryToken {
                    if request.path == profilePath {
                        if nextPage.isSet {
                            refreshing.signal()
                            _ = finish.wait(6)
                        }
                        // The estimate during pagination can lag the final, settled count.
                        return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "100", "messagesTotal": nextPage.isSet ? 5 : total])
                    }
                    if request.path == messagesPath, request.query["labelIds"] != nil {
                        return GmailResponse(200, ["resultSizeEstimate": 0])
                    }
                    if request.path == messagesPath, request.query["pageToken"] != nil {
                        nextPage.signal()
                        _ = resume.wait(6)
                    }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            let worker = try relay.start(["sync"])
            try #require(nextPage.wait(3))
            var status = try relay.success("status")
            let deadline = ContinuousClock.now + .seconds(2)
            while !status.contains("Secondary: complete"), ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.05)
                status = try relay.success("status")
            }
            let primary = try #require(status.split(separator: "\n").first { $0.hasPrefix("Primary:") })
            #expect(primary.contains("scanning, 1 indexed, 0 reused, estimated total \(total)"))
            #expect(primary.contains(total == 1 ? "ETA unknown" : "ETA ~"))
            #expect(status.contains("Secondary: complete, 6 indexed, 0 reused, estimated total unknown"))
            resume.signal()
            try #require(refreshing.wait(3))
            let refresh = try relay.success("status")
            let line = try #require(refresh.split(separator: "\n").first { $0.hasPrefix("Primary: final refresh, 5 indexed") })
            finish.signal()
            _ = try worker.wait().successful()
            // Time waiting for history must not change the measured scan throughput.
            let completed = line.replacingOccurrences(of: "final refresh", with: "complete")
            try #expect(relay.success("status").contains(completed))
        }

        @Test
        func disconnectStopsAnInFlightLoginScanWithoutWaitingForGmail() throws {
            let mailbox = ActivationMailbox()
            let blocked = TestSignal(), release = TestSignal()
            defer { release.signal() }
            let server = try FakeGmail { request in
                if request.path == "/revoke" { return GmailResponse(200) }
                if !request.path.hasPrefix("/gmail/") { return consent(request) }
                if request.path == messagesPath, request.token == primaryToken {
                    blocked.signal()
                    _ = release.wait(6)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            let worker = try relay.start(["sync"])
            try #require(blocked.wait(3))
            let disconnect = try relay.start(["disconnect"])
            try #require(disconnect.wait(seconds: 3).successful().contains("Disconnected"))
            #expect(worker.hasExited(within: 2))
            release.signal()
            server.clearRequests()
            try relay.success("sync")
            #expect(server.requests.isEmpty)
        }

        @Test
        func loginServiceNotifiesOncePerIndexingFailureAndRearmsAfterRecovery() throws {
            let mailbox = ActivationMailbox()
            var denied: String?
            let server = try FakeGmail { request in
                if !request.path.hasPrefix("/gmail/") { return consent(request) }
                if request.token == denied, request.path == (denied == primaryToken ? profilePath : messagesPath) {
                    return GmailResponse(403, ["error": ["message": "private-id", "errors": [["reason": "insufficientPermissions"]]]])
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            for token in [primaryToken, secondaryToken, primaryToken] {
                denied = token
                let failure = try relay.run("sync")
                #expect(failure.status != 0)
                let notices = failure.stdout.split(separator: "\n").filter { $0.hasPrefix("Notification:") }
                #expect(notices == ["Notification: Mailbox Relay — Indexing needs attention. Run mbrelay-dev status to review the failure."])
                try #expect(!relay.run("sync").stdout.contains("Notification:"))
            }
            denied = nil
            try #expect(relay.success("sync").contains("Both mailboxes indexed."))
            try #expect(!relay.success("sync").contains("Notification:"))
        }

        @Test
        func throttledMailboxLeavesPeerFreeToFinish() throws {
            let mailbox = ActivationMailbox()
            var throttled = true
            let server = try FakeGmail { request in
                if !request.path.hasPrefix("/gmail/") { return consent(request) }
                if throttled, request.token == primaryToken, request.path == messagesPath {
                    return GmailResponse(429, headers: ["Retry-After": "120"])
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            let interrupted = try relay.run("sync")
            #expect(interrupted.status != 0)
            #expect(!interrupted.stdout.contains("Notification:"))
            throttled = false
            server.clearRequests()
            try #expect(relay.success("sync").contains("Both mailboxes indexed."))
            #expect(server.requests.filter { $0.path == messagesPath }.map(\.token) == [primaryToken])
        }

        @Test
        func loginServiceDistinguishesBusyAndUnsafeInventory() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                request.path.hasPrefix("/gmail/") ? mailbox.response(to: request) : consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            let lock = relay.state.appendingPathExtension("secondary.inventory.lock")
            try Data().write(to: lock)
            let handle = try FileHandle(forUpdating: lock)
            try #require(flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            let busy = try relay.run("sync")
            #expect(busy.status != 0)
            #expect(!busy.stdout.contains("Notification:"))
            try handle.close()
            let inventory = relay.state.appendingPathExtension("secondary.inventory")
            try Data().write(to: inventory)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: inventory.path)
            try #expect(relay.run("sync").stdout.contains("Notification: Mailbox Relay — Indexing needs attention."))
            try #expect(!relay.run("sync").stdout.contains("Notification:"))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inventory.path)
            try #expect(relay.success("sync").contains("Both mailboxes indexed."))
        }

        @Test
        func loginServiceQuietlyRebuildsAfterAnExpiredPageToken() throws {
            let mailbox = ActivationMailbox()
            mailbox.primaryPages = [["p-existing"], mailbox.primary.keys.filter { $0 != "p-existing" }]
            var expired = true
            let server = try FakeGmail { request in
                if !request.path.hasPrefix("/gmail/") { return consent(request) }
                if expired, request.token == primaryToken, request.path == messagesPath, request.query["pageToken"] != nil {
                    return GmailResponse(400)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            let interrupted = try relay.run("sync")
            #expect(interrupted.status != 0)
            #expect(!interrupted.stdout.contains("Notification:"))
            expired = false
            try #expect(relay.success("sync").contains("Both mailboxes indexed."))
        }

        @Test
        func loginServiceResumesSetupAfterTerminalExitAndNetworkRecovery() throws {
            let mailbox = ActivationMailbox()
            mailbox.primaryPages = [["p-existing"], mailbox.primary.keys.filter { $0 != "p-existing" }]
            let secondaryListed = TestSignal(), secondaryRefreshing = TestSignal()
            var enrolling = true
            var offline = true
            let server = try FakeGmail { request in
                if enrolling {
                    if request.path == profilePath, request.token == primaryToken {
                        return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "90"])
                    }
                    return consent(request)
                }
                if request.token == secondaryToken {
                    if request.path == messagesPath { secondaryListed.signal() }
                    if request.path == profilePath, secondaryListed.isSet { secondaryRefreshing.signal() }
                }
                if offline, request.token == primaryToken, request.path == messagesPath, request.query["pageToken"] != nil {
                    // Let Secondary commit its page before interrupting Primary.
                    secondaryRefreshing.wait(3)
                    return GmailResponse(503)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("setup")
            enrolling = false
            let interrupted = try relay.run("sync")
            #expect(interrupted.status != 0)
            #expect(!interrupted.stdout.contains("Notification:"))
            #expect(server.requests.contains { $0.path == messagesPath && $0.token == secondaryToken })
            #expect(server.requests.contains { $0.path == messagesPath + "/p-existing" })
            let paused = try relay.success("status")
            #expect(paused.contains("Primary: scanning, 1 indexed, 0 reused"))
            offline = false
            server.clearRequests()
            let resumed = try relay.success("sync")
            #expect(resumed.contains("Activation: inactive"))
            let notices = resumed.split(separator: "\n").filter { $0.hasPrefix("Notification:") }
            #expect(notices == ["Notification: Mailbox Relay — Both mailboxes indexed. Sync is paused until validation and approval."])
            #expect(server.requests.contains { $0.path == messagesPath && $0.query["pageToken"] != nil })
            #expect(!server.requests.contains { $0.path == messagesPath + "/p-existing" || $0.method != "GET" })
            server.clearRequests()
            try #expect(!relay.success("sync").contains("Notification:"))
            #expect(server.requests.allSatisfy { $0.path == profilePath })
            let indexed = try relay.success("status")
            #expect(indexed.contains("Primary: complete, 5 indexed, 1 reused"))
            #expect(indexed.contains("Secondary: complete, 6 indexed, 6 reused, estimated total unknown, 0.00 new msg/s"))
            #expect(indexed.contains("Sync: paused pending validation and approval"))
            let evidence = try mailboxEvidence(relay)
            try #expect(relay.success("status").contains("Sync: paused pending approval"))
            #expect(!server.requests.contains { $0.path == messagesPath })
            let approved = try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            #expect(approved.contains("Checkpoint: 90"))
            try #expect(relay.success("status").contains("Sync: active"))
        }

        @Test
        func indexingDiagnosticsCountOnlyInventoryRequestsAndRedactPrivateData() throws {
            let mailbox = ActivationMailbox()
            let throttle = TestSignal()
            let server = try FakeGmail { request in
                if request.path == "/token" { return refreshResponse(request) { _ in nil } }
                if request.token == primaryToken, request.path == messagesPath, !throttle.isSet {
                    throttle.signal()
                    return GmailResponse(429)
                }
                return mailbox.response(to: request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            configuration.fixture?["now"] = "2026-03-01T12:00:00Z"
            let relay = try RelayCLI(configuration)
            _ = try mailboxEvidence(relay)
            let file = relay.scratch.file(logDirectory + "/indexing.2026-03-01.jsonl")
            let text = try String(contentsOf: file, encoding: .utf8)
            for secret in [primaryEmail, secondaryEmail, primaryToken, secondaryToken, "fixture-refresh", "p-existing", "forwarded", "example.test"] {
                #expect(!text.contains(secret))
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
            let rows = try text.split(separator: "\n").map {
                try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? JSONObject)
            }
            #expect(rows.allSatisfy { $0["startedAt"] as? String == "2026-03-01T12:00:00Z" })
            let scans = rows.filter { $0["phase"] as? String == "scan" }
            let primary = try #require(scans.first { $0["mailbox"] as? String == "primary" })
            let secondary = try #require(scans.first { $0["mailbox"] as? String == "secondary" })
            #expect(primary["outcome"] as? String == "completed")
            #expect(primary["requests"] as? Int == 8)
            #expect(primary["retries"] as? Int == 1)
            #expect(secondary["retries"] as? Int == 0)
            #expect(primary["indexed"] as? Int == 5)
            #expect(primary["reused"] as? Int == 0)
            let seconds = try #require(primary["seconds"] as? Double)
            #expect(seconds >= 1)
            let rate = try #require(primary["messagesPerSecond"] as? Double)
            #expect(abs(rate * seconds - 5) < 0.001)
        }

        @Test
        func indexingDiagnosticsSeparateInterruptedAndResumedScansFromFinalRefresh() throws {
            let mailbox = ActivationMailbox()
            mailbox.primaryPages = [["p-existing"], mailbox.primary.keys.filter { $0 != "p-existing" }]
            var interrupt = true
            let server = try FakeGmail { request in
                if interrupt, request.token == primaryToken, request.path == messagesPath, request.query["pageToken"] != nil {
                    return GmailResponse(503)
                }
                return mailbox.response(to: request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-03-01T12:00:00Z"
            let relay = try RelayCLI(configuration)
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            try #require(relay.run("validate-mailboxes", plan.path).status != 0)
            interrupt = false
            _ = try mailboxEvidence(relay)
            let file = relay.scratch.file(logDirectory + "/indexing.2026-03-01.jsonl")
            let rows = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").compactMap {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as? JSONObject
            }.filter { $0["mailbox"] as? String == "primary" }
            #expect(rows.compactMap { $0["phase"] as? String } == ["scan", "scan", "refresh", "finalRefresh"])
            #expect(rows.compactMap { $0["outcome"] as? String } == ["interrupted", "completed", "completed", "completed"])
            #expect(rows.first?["indexed"] as? Int == 1)
            let resumed = try #require(rows.first { $0["resumed"] as? Bool == true })
            #expect(resumed["reused"] as? Int == 1)
            #expect(resumed["indexed"] as? Int == 5)
            #expect(rows.last?["requests"] as? Int == 1)
        }

        private func developmentDeployment() -> JSONObject {
            [
                "environment": "development", "bootSession": UUID().uuidString,
                "hostFingerprint": "host", "executableSHA256": String(repeating: "a", count: 64),
                "configurationSHA256": "config", "launchAgentSHA256": "job", "loginUID": 501
            ]
        }

        private func previousAuthentication(_ relay: RelayCLI, _ deployment: JSONObject) throws -> String {
            let previous = relay.scratch.file("previous.json")
            try writeJSON([
                "schemaVersion": 2, "environment": "fixture", "observedAt": "2026-01-01T00:00:00Z",
                "deployment": deployment, "processID": 123, "serviceUID": 501,
                "consoleAtLoginWindow": false, "profilesVerified": true, "credentialFingerprint": "",
                "verifiedScopes": ["primary": scopePrefix + "gmail.metadata", "secondary": scopePrefix + "gmail.modify"]
            ], to: previous)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: previous.path)
            let evidence = try #require(realpath(previous.path, nil))
            defer { free(evidence) }
            return String(cString: evidence)
        }

        @Test
        func diagnoseTransitionsAfterUpgradeRequiresPreviousBindingAndLiveSample() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            var deployment = developmentDeployment()
            configuration.fixture?["inventoryDeployment"] = deployment
            let relay = try RelayCLI(configuration)
            _ = try mailboxEvidence(relay)
            let previous = try previousAuthentication(relay, deployment)
            let plan = relay.scratch.file("plan.json").path
            deployment["executableSHA256"] = String(repeating: "b", count: 64)
            configuration.fixture?["inventoryDeployment"] = deployment
            try configuration.write(to: relay.config)
            server.clearRequests()
            let output = try relay.success("diagnose-transitions", plan, "--previous-auth", previous)
            #expect(output.contains("diagnostic only"))
            #expect(try relay.run("diagnose-transitions", plan).status != 0)
            mailbox.primary["p-forwarded"] = message("p-forwarded", "<different@example.test>")
            #expect(try relay.run("diagnose-transitions", plan, "--previous-auth", previous).status != 0)
            mailbox.primary["p-forwarded"] = message("p-forwarded", "<forwarded@example.test>")
            deployment["hostFingerprint"] = "other"
            configuration.fixture?["inventoryDeployment"] = deployment
            try configuration.write(to: relay.config)
            #expect(try relay.run("diagnose-transitions", plan, "--previous-auth", previous).status != 0)
            #expect(server.requests.allSatisfy { $0.method == "GET" && $0.path != messagesPath })
        }

        @Test(arguments: [true, false])
        func carryInventoryReplaysHistoryWithoutChangingSyncStateOrRescanning(excludesSpamTrash: Bool) throws {
            let mailbox = CountedMailbox()
            mailbox.excludesSpamTrash = excludesSpamTrash
            mailbox.secondary["s-other"]?.labels = ["SPAM", "TRASH"]
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            var deployment = developmentDeployment()
            configuration.fixture?["inventoryDeployment"] = deployment
            let relay = try RelayCLI(configuration)
            _ = try mailboxEvidence(relay)
            let previous = try previousAuthentication(relay, deployment)
            deployment["executableSHA256"] = String(repeating: "b", count: 64)
            configuration.fixture?["inventoryDeployment"] = deployment
            try configuration.write(to: relay.config)
            let before = try relay.success("status")
            mailbox.currentHistoryID = "110"
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "110", "history": [["id": "110", "messages": [["id": "p-existing"]]]]
            ])
            mailbox.primary["p-existing"]?.labels = ["TRASH"]
            server.clearRequests()
            try relay.success("carry-inventory", previous)
            #expect(server.requests.contains { $0.path == messagesPath + "/p-existing" })
            #expect(try relay.success("status") == before)
            let plan = relay.scratch.file("plan.json")
            let result = try ValidationReport.decode(relay.success("validate-mailboxes", plan.path))
            #expect(result.preview.primaryReadSecondaryUnread == 0)
            #expect(!server.requests.contains { $0.path == messagesPath && $0.query["labelIds"] == nil })
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: ["partial", "grants", "host", "permissions", "expired", "total", "missingTotal", "hidden", "wrongLabel"])
        func carryInventoryRejectsUnsafeUpgradeAndPreservesOriginalCaches(fault: String) throws {
            let mailbox = CountedMailbox()
            mailbox.excludesSpamTrash = fault == "hidden" || fault == "wrongLabel"
            if fault == "wrongLabel" { mailbox.secondary["s-other"]?.labels = ["TRASH"] }
            var migrating = false
            var interrupted = fault == "partial"
            mailbox.secondaryPages = [["s-forwarded"], mailbox.secondary.keys.filter { $0 != "s-forwarded" }]
            let server = try FakeGmail { request in
                if request.token == secondaryToken {
                    if interrupted, request.path == messagesPath, request.query["pageToken"] != nil {
                        return GmailResponse(503)
                    }
                    if migrating, request.path == profilePath {
                        if fault == "expired" { return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "55"]) }
                        if fault == "total" { return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "50", "messagesTotal": 1]) }
                        if fault == "missingTotal" { return profiles(request) }
                    }
                    if migrating, request.path == historyPath { return GmailResponse(404) }
                }
                return mailbox.response(to: request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            var deployment = developmentDeployment()
            configuration.fixture?["inventoryDeployment"] = deployment
            let original = configuration
            let relay = try RelayCLI(configuration)
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            if interrupted {
                try #require(relay.run("validate-mailboxes", plan.path).status != 0)
                interrupted = false
            } else {
                _ = try mailboxEvidence(relay)
            }
            let previous = try previousAuthentication(relay, deployment)
            deployment["executableSHA256"] = String(repeating: "b", count: 64)
            if fault == "host" { deployment["hostFingerprint"] = "other" }
            if fault == "permissions" { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: previous) }
            if fault == "grants" {
                configuration.fixture?["primary"] = ["accessToken": "renewed", "scopes": [scopePrefix + "gmail.metadata"]]
            }
            configuration.fixture?["inventoryDeployment"] = deployment
            try configuration.write(to: relay.config)
            server.clearRequests()
            migrating = true
            if fault == "hidden" { mailbox.secondary["hidden"] = message("hidden", "<forwarded@example.test>", "SPAM") }
            if fault == "wrongLabel" { mailbox.secondary["s-other"]?.labels = ["SPAM"] }
            let result = try relay.run("carry-inventory", previous)
            #expect(result.status != 0)
            #expect(result.stdout.isEmpty)
            #expect(!server.requests.contains { $0.path == messagesPath && $0.query["labelIds"] == nil })
            migrating = false
            mailbox.secondary["hidden"] = nil
            if fault == "wrongLabel" { mailbox.secondary["s-other"]?.labels = ["TRASH"] }
            try original.write(to: relay.config)
            server.clearRequests()
            _ = try mailboxEvidence(relay)
            #expect(!server.requests.contains {
                $0.path == messagesPath && $0.query["labelIds"] == nil && $0.query["pageToken"] == nil && (fault != "partial" || $0.token == secondaryToken)
            })
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func validationReusesInventoriesAcrossBootsUntilDeploymentOrGrantsChange() throws {
            let mailbox = CountedMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let relay = try RelayCLI(configuration)
            func validate(executable: String) throws -> Bool {
                configuration.fixture?["inventoryDeployment"] = [
                    "environment": "development", "bootSession": UUID().uuidString,
                    "hostFingerprint": "host", "executableSHA256": executable,
                    "configurationSHA256": "config", "launchAgentSHA256": "job", "loginUID": 501
                ] as JSONObject
                try configuration.write(to: relay.config)
                server.clearRequests()
                _ = try mailboxEvidence(relay)
                return server.requests.contains { $0.path == messagesPath }
            }
            try #expect(validate(executable: "first"))
            try #expect(!validate(executable: "first"))
            try #expect(validate(executable: "updated"))
            configuration.fixture?["primary"] = ["accessToken": "renewed", "scopes": [scopePrefix + "gmail.metadata"]]
            try #expect(validate(executable: "updated"))
        }
        #endif

        private func loseChangedMessage(_ mailbox: ActivationMailbox) {
            mailbox.currentHistoryID = "110"
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "110", "history": [["id": "110", "messages": [["id": "p-existing"]]]]
            ])
            mailbox.primary["p-existing"] = nil
            mailbox.primaryPages = [["p-unread"], mailbox.primary.keys.filter { $0 != "p-unread" }]
        }

        @Test
        func missingChangeRequiresCompleteListingBeforeRemovingCachedMetadata() throws {
            let mailbox = CountedMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            loseChangedMessage(mailbox)
            let plan = relay.scratch.file("plan.json")
            let report = try ValidationReport.decode(relay.success("validate-mailboxes", plan.path))
            #expect(report.passed)
            #expect(report.preview.primaryReadSecondaryUnread == 0)
            #expect(server.requests.contains { $0.path == messagesPath && $0.query["pageToken"] == ["1"] })
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: [true, false])
        func missingChangeDiscoversUnreportedTrashDuplicateAcrossRestarts(excludesSpamTrash: Bool) throws {
            let mailbox = CountedMailbox()
            mailbox.excludesSpamTrash = excludesSpamTrash
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            loseChangedMessage(mailbox)
            mailbox.primary["extra"] = message("extra", "<forwarded@example.test>", "TRASH")
            mailbox.primaryPages[1].append("extra")
            for _ in 0..<2 {
                let result = try relay.run("validate-mailboxes", relay.scratch.file("plan.json").path)
                let report = try ValidationReport.decode(result.stdout)
                #expect(result.status != 0)
                #expect(report.samples["forwarded"]?.primaryMatches == 2)
                #expect(!report.passed)
            }
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: ["listed", "truncated", "empty", "repeated", "duplicate", "error", "unreadable", "total", "missingTotal", "zeroTotal"])
        func missingChangeRejectsUnconfirmedAbsenceAndRetriesOriginalHistory(fault: String) throws {
            let mailbox = CountedMailbox()
            var failing = false
            let server = try FakeGmail { request in
                if failing, request.token == primaryToken {
                    if fault == "missingTotal", request.path == messagesPath + "/extra" {
                        Issue.record("Fetched unconfirmed metadata without a reliable total")
                    }
                    if fault == "missingTotal", request.path == profilePath {
                        return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "110"])
                    }
                    if fault == "zeroTotal", request.path == profilePath {
                        return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "110", "messagesTotal": 0])
                    }
                    if fault == "total", request.path == profilePath {
                        return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "110", "messagesTotal": 5])
                    }
                    if request.path == messagesPath, request.query["pageToken"] == ["1"] {
                        switch fault {
                            case "empty": return GmailResponse(200, [:])

                            case "error": return GmailResponse(400)

                            case "repeated": return GmailResponse(200, ["messages": [["id": "x"]], "nextPageToken": "1"])

                            default: break
                        }
                    }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            loseChangedMessage(mailbox)
            let pages = mailbox.primaryPages
            switch fault {
                case "listed": mailbox.primaryPages[1].append("p-existing")

                case "truncated": mailbox.primaryPages = [["p-unread"]]

                case "duplicate": mailbox.primaryPages[1].append("p-unread")

                case "unreadable": mailbox.primaryPages[1].append("unknown")

                case "missingTotal": mailbox.primaryPages[1].append("extra")

                default: break
            }
            failing = true
            let plan = relay.scratch.file("plan.json")
            let result = try relay.run("validate-mailboxes", plan.path)
            #expect(result.status != 0)
            #expect(result.stdout.isEmpty)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
            server.clearRequests()
            failing = false
            mailbox.primaryPages = pages
            _ = try relay.success("validate-mailboxes", plan.path)
            #expect(server.requests.contains { $0.path == historyPath && $0.query["startHistoryId"] == ["100"] })
        }

        @Test
        func missingChangeStopsWhenHistoryKeepsMoving() throws {
            let mailbox = CountedMailbox()
            var changes = 0
            let server = try FakeGmail { request in
                let response = mailbox.response(to: request)
                if mailbox.currentHistoryID != "100", request.token == primaryToken,
                   request.path == messagesPath, request.query["pageToken"] == ["1"], changes < 10 {
                    changes += 1
                    mailbox.currentHistoryID = String(110 + changes)
                    mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                        "historyId": mailbox.currentHistoryID, "history": [["id": "110", "messages": [["id": "p-existing"]]]]
                    ])
                }
                return response
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            loseChangedMessage(mailbox)
            let result = try relay.run("validate-mailboxes", relay.scratch.file("plan.json").path)
            #expect(result.status != 0)
            #expect(result.stderr.contains("kept changing"))
            #expect(changes < 10)
        }

        @Test
        func missingChangeRechecksHistoryBeforeCommittingAListing() throws {
            final class RacingMailbox: CountedMailbox {
                override func respond(_ request: GmailRequest) -> GmailResponse {
                    let response = super.respond(request)
                    if currentHistoryID == "110", request.token == primaryToken,
                       request.path == messagesPath, request.query["pageToken"] == ["1"] {
                        currentHistoryID = "120"
                        primary["extra"] = message("extra", "<forwarded@example.test>", "SPAM")
                        primaryPages[0].append("extra")
                        history[HistoryPage("100")] = GmailResponse(200, ["historyId": "120", "history": [
                            ["id": "110", "messages": [["id": "p-existing"]]],
                            ["id": "120", "messages": [["id": "extra"]]]
                        ]])
                    }
                    return response
                }
            }
            let mailbox = RacingMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            loseChangedMessage(mailbox)
            let result = try relay.run("validate-mailboxes", relay.scratch.file("plan.json").path)
            let report = try ValidationReport.decode(result.stdout)
            #expect(report.samples["forwarded"]?.outcome == "ambiguous")
            #expect(!report.passed)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func missingChangeCannotHideSecondaryDuplicateFromPendingUpdate() throws {
            let mailbox = CountedMailbox()
            let unusual = "<part+tag@example.test>"
            mailbox.primary["p-existing"] = message("p-existing", unusual)
            mailbox.secondary["s-read"] = message("s-read", unusual, "UNREAD")
            var advanced = false
            let server = try FakeGmail { request in
                if advanced, request.token == secondaryToken {
                    if request.path == profilePath {
                        return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "60", "messagesTotal": mailbox.secondary.count])
                    }
                    if request.path == historyPath, request.query["startHistoryId"] == ["50"] {
                        return GmailResponse(200, ["historyId": "60", "history": [
                            ["id": "60", "messages": [["id": "s-other"]]]
                        ]])
                    }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("activate", "--approve", "--fixture-evidence", mailboxEvidence(relay).path)
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]
            ])
            advanced = true
            mailbox.secondary["s-other"] = nil
            server.clearRequests()
            try #expect(relay.run("sync").status != 0)
            try #expect(relay.success("status").contains("Pending updates: 1"))
            mailbox.secondary["extra"] = message("extra", unusual, "SPAM")
            mailbox.secondaryPages = [mailbox.secondary.keys.sorted()]
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            try #expect(relay.success("sync").contains("Skipped updates: 1"))
            #expect(!server.requests.contains { $0.method == "POST" })
        }

        @Test
        func diagnoseTransitionsUsesBoundSampleWithoutScanningOrProducingEvidence() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            loseChangedMessage(mailbox)
            mailbox.history[HistoryPage("90")] = GmailResponse(200, ["historyId": "110", "history": [
                ["id": "91", "labelsRemoved": [label("p-forwarded", "UNREAD")]],
                ["id": "95", "labelsAdded": [label("p-forwarded", "UNREAD")]],
                ["id": "110", "messages": [["id": "p-existing"]]]
            ]])
            let plan = relay.scratch.file("plan.json")
            server.clearRequests()
            let output = try relay.success("diagnose-transitions", plan.path)
            #expect(output.contains("read → unread"))
            #expect(!output.contains("forwarded@example.test"))
            #expect(!output.contains("p-forwarded"))
            #expect(server.requests.allSatisfy { $0.method == "GET" && $0.path != messagesPath })
            #expect(server.requests.contains { $0.path == messagesPath + "/p-forwarded" && $0.token == primaryToken })
            #expect(server.requests.contains { $0.path == historyPath && $0.query["startHistoryId"] == ["90"] })
            let diagnostic = relay.scratch.file("diagnostic.txt")
            try Data(output.utf8).write(to: diagnostic)
            try #expect(relay.run("activate", "--approve", "--fixture-evidence", diagnostic.path).status != 0)
            try #expect(relay.success("status").contains("Checkpoint: none"))
        }

        @Test(arguments: ["stale", "expired", "delivery", "extra", "header", "duplicate", "grant"])
        func diagnoseTransitionsRejectsUnverifiedSamplesOrHistory(fault: String) throws {
            let mailbox = ActivationMailbox()
            if fault == "duplicate" {
                mailbox.primary["extra"] = message("extra", "<forwarded@example.test>", "TRASH")
                mailbox.primaryPages[0].append("extra")
            }
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let relay = try RelayCLI(configuration)
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            _ = try relay.run("validate-mailboxes", plan.path)
            switch fault {
                case "stale": mailbox.currentHistoryID = "115"

                case "expired": mailbox.history[HistoryPage("90")] = GmailResponse(404)

                case "header": mailbox.primary["p-forwarded"] = message("p-forwarded", "<other@example.test>")

                case "grant":
                    configuration.fixture?["primary"] = ["accessToken": "renewed", "scopes": [scopePrefix + "gmail.metadata"]]
                    try configuration.write(to: relay.config)

                case "delivery", "extra":
                    let event = fault == "delivery" ? "messagesAdded" : "labelsRemoved"
                    mailbox.history[HistoryPage("90")] = GmailResponse(200, ["historyId": "100", "history": [
                        ["id": "91", event: [label("p-forwarded", "UNREAD")]],
                        ["id": "92", "labelsRemoved": [label("p-forwarded", "UNREAD")]],
                        ["id": "95", "labelsAdded": [label("p-forwarded", "UNREAD")]]
                    ]])

                default: break
            }
            server.clearRequests()
            let result = try relay.run("diagnose-transitions", plan.path)
            #expect(result.status != 0)
            #expect(result.stdout.isEmpty)
            #expect(server.requests.allSatisfy { $0.method == "GET" && $0.path != messagesPath })
        }

        @Test
        func incompleteChangeRecordCannotConfirmCachedUniqueness() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            mailbox.currentHistoryID = "110"
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "110", "history": [["id": "110"]]])
            let result = try relay.run("activate", "--approve", "--fixture-evidence", evidence.path)
            #expect(result.status != 0)
            let status = try relay.success("status")
            #expect(status.contains("Activation: inactive"))
            #expect(status.contains("Checkpoint: none"))
            #expect(!server.requests.contains { $0.method == "POST" })
        }

        @Test
        func validationChecksTheFasterMailboxAgainAfterTheOtherScanFinishes() throws {
            let mailbox = ActivationMailbox()
            let refreshing = TestSignal(), resume = TestSignal()
            defer { resume.signal() }
            let listed = TestSignal(), finished = TestSignal(), duplicate = TestSignal()
            let server = try FakeGmail { request in
                if request.token == secondaryToken {
                    if request.path == messagesPath { listed.signal() }
                    if request.path == profilePath, listed.isSet {
                        if duplicate.isSet {
                            return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "51"])
                        }
                        finished.signal()
                    }
                    if request.path == historyPath {
                        refreshing.signal()
                        _ = resume.wait(5)
                        return GmailResponse(200, ["historyId": "51", "history": [
                            ["id": "51", "messagesAdded": [["message": ["id": "late"]]]]
                        ]])
                    }
                    if request.path == messagesPath + "/late" {
                        return GmailResponse(200, message("late", "<forwarded@example.test>", "TRASH").body)
                    }
                } else if request.path == messagesPath {
                    guard finished.wait(3) else { return GmailResponse(503) }
                    duplicate.signal()
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let validation = try relay.start(["validate-mailboxes", plan.path])
            try #require(refreshing.wait(3))
            let progress = try validation.stderrSoFar()
            #expect(progress.contains("Secondary mailbox: refreshing history"))
            #expect(!progress.contains(", complete"))
            resume.signal()
            let result = try validation.wait()
            #expect(result.stderr.contains("Secondary mailbox: 7/? indexed"))
            #expect(result.stderr.components(separatedBy: ", complete").count == 3)
            let report = try ValidationReport.decode(result.stdout)
            #expect(report.samples["forwarded"]?.outcome == "ambiguous")
            #expect(!report.passed)
        }

        @Test(arguments: [primaryToken, secondaryToken], [true, false])
        func repeatedInventoryIDCannotHideATrashDuplicate(token: String, resume: Bool) throws {
            let mailbox = CountedMailbox()
            let first = token == primaryToken ? "p-forwarded" : "s-forwarded"
            let duplicate = message("hidden", "<forwarded@example.test>", "TRASH")
            let ids = token == primaryToken ? mailbox.primaryPages[0] : try #require(mailbox.secondaryPages?.first)
            func list(_ last: String) {
                let pages = resume ? [ids, [last]] : [ids + [last]]
                if token == primaryToken {
                    mailbox.primary[duplicate.id] = duplicate
                    mailbox.primaryPages = pages
                } else {
                    mailbox.secondary[duplicate.id] = duplicate
                    mailbox.secondaryPages = pages
                }
            }
            list(first)
            var interrupt = resume
            let server = try FakeGmail { request in
                if interrupt, request.token == token, request.path == messagesPath, request.query["pageToken"] != nil {
                    return GmailResponse(503)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            if resume {
                try #require(relay.run("validate-mailboxes", plan.path).stderr.contains("503"))
                interrupt = false
            }
            let invalid = try relay.run("validate-mailboxes", plan.path)
            #expect(invalid.status != 0)
            #expect(invalid.stdout.isEmpty)
            try #expect(relay.success("status").contains("Activation: inactive"))
            list(duplicate.id)
            let retry = try relay.run("validate-mailboxes", plan.path)
            try #expect(ValidationReport.decode(retry.stdout).samples["forwarded"]?.outcome == "ambiguous")
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: [true, false])
        func incompleteListingCannotHideADuplicateEvenWhenProfileOmitsTrash(excludesTrash: Bool) throws {
            let mailbox = CountedMailbox()
            mailbox.excludesSpamTrash = excludesTrash
            mailbox.primary["hidden"] = message("hidden", "<existing@example.test>", "TRASH")
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let incomplete = try relay.run("validate-mailboxes", plan.path)
            #expect(incomplete.status != 0)
            #expect(incomplete.stdout.isEmpty)
            mailbox.primaryPages[0].append("hidden")
            let evidence = relay.scratch.file("report.json")
            let report = try relay.success("validate-mailboxes", plan.path)
            try Data(report.utf8).write(to: evidence)
            try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]
            ])
            try #expect(relay.success("sync").contains("Ambiguous Primary match: 1"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func interruptedTrashCheckResumesWithoutPublishingOrRescanningPages() throws {
            let mailbox = CountedMailbox()
            var offline = true
            let server = try FakeGmail { request in
                if offline, request.token == primaryToken, request.query["labelIds"] == ["TRASH"] {
                    return GmailResponse(503)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            for _ in 0..<2 {
                let result = try relay.run("validate-mailboxes", plan.path)
                #expect(result.status != 0)
                #expect(result.stdout.isEmpty)
                #expect(result.stderr.contains("503"))
            }
            offline = false
            _ = try mailboxEvidence(relay)
            let requests = server.requests.filter { $0.token == primaryToken && $0.path == messagesPath }
            #expect(requests.filter { $0.query["labelIds"] == nil }.count == 1)
            #expect(requests.filter { $0.query["labelIds"] == ["TRASH"] }.count == 3)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func emptyPageWithPositiveEstimateCannotFinishAResumedInventory() throws {
            let mailbox = ActivationMailbox()
            mailbox.secondaryPages?.append(["duplicate"])
            mailbox.secondary["duplicate"] = message("duplicate", "<forwarded@example.test>", "TRASH")
            var incomplete = true
            let server = try FakeGmail { request in
                if incomplete, request.path == messagesPath, request.token == secondaryToken, request.query["pageToken"] != nil {
                    return GmailResponse(200, ["messages": [], "resultSizeEstimate": 6])
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            for _ in 0..<2 {
                let result = try relay.run("validate-mailboxes", plan.path)
                #expect(result.status != 0)
                #expect(result.stdout.isEmpty)
                #expect(result.stderr.contains("incomplete inventory page"))
            }
            incomplete = false
            let result = try relay.run("validate-mailboxes", plan.path)
            try #expect(ValidationReport.decode(result.stdout).samples["forwarded"]?.outcome == "ambiguous")
        }

        @Test
        func incompleteInventoryCannotBecomeValidationEvidence() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                if request.path == messagesPath, request.token == secondaryToken, request.query["pageToken"] != nil {
                    return GmailResponse(200, ["resultSizeEstimate": 6])
                }
                return mailbox.response(to: request)
            }
            mailbox.secondaryPages?.append(["unavailable"])
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let result = try relay.run("validate-mailboxes", plan.path)
            #expect(result.status != 0)
            #expect(result.stdout.isEmpty)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: [primaryToken, secondaryToken], [true, false])
        func validationRebuildsOnlyTheCorruptInventory(token: String, malformedMetadata: Bool) throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            let role = token == primaryToken ? "primary" : "secondary"
            let file = relay.state.appendingPathExtension(role + ".inventory")
            if malformedMetadata {
                let damage = Process()
                damage.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
                damage.arguments = [file.path, "UPDATE messages SET metadata = '{'"]
                try damage.run()
                damage.waitUntilExit()
                try #require(damage.terminationStatus == 0)
            } else {
                try Data("damaged inventory".utf8).write(to: file)
            }
            server.clearRequests()

            _ = try mailboxEvidence(relay)
            #expect(server.requests.filter { $0.path == messagesPath }.map(\.token) == [token])
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: [true, false])
        func activationRechecksSecondaryChangesAndRefusesUnstableCounts(keepsChanging: Bool) throws {
            let mailbox = ActivationMailbox()
            var reviewing = false
            var secondaryScanned = false
            var version = 50
            let server = try FakeGmail { request in
                if reviewing, request.token == secondaryToken {
                    if request.path == profilePath {
                        secondaryScanned = true
                        return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": String(version)])
                    }
                    if request.path == historyPath {
                        return GmailResponse(200, ["historyId": String(version), "history": [
                            ["id": String(version), "messagesAdded": [["message": ["id": "duplicate"]]]]
                        ]])
                    }
                } else if secondaryScanned, request.path == profilePath, request.token == primaryToken,
                          keepsChanging || version == 50 {
                    // The second mailbox changes while the first is being refreshed.
                    version += 1
                    mailbox.secondary["duplicate"] = message("duplicate", "<existing@example.test>", "TRASH")
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            let before = try relay.success("status")
            server.clearRequests()
            reviewing = true
            let result = try relay.run("activate", "--approve", "--fixture-evidence", evidence.path)
            if keepsChanging {
                #expect(result.status != 0)
                #expect(result.stderr.contains("kept changing"))
                #expect(!result.stdout.contains("Enable sync?"))
                try #expect(relay.success("status") == before)
            } else {
                try #expect(result.successful().contains("Skipped ambiguous matches: 1"))
            }
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func activationPreviewNeverApprovesOrConsumesPendingWork() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            let before = try relay.success("status")
            let preview = try relay.success("activate", "--preview")
            #expect(preview.contains("Pre-existing mismatches left alone: 1"))
            #expect(!preview.contains("Enable sync?"))
            try #expect(relay.success("status") == before)
            try #expect(relay.run("activate", "--preview", "--approve").status != 0)
            try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "105", "history": [
                ["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]
            ]])
            try relay.success("sync")
            let pending = try relay.success("status")
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            try #expect(relay.success("activate", "--preview").contains("Pending updates: 1 (latest change"))
            try #expect(relay.success("status") == pending)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func activationIncludesChangeDuringSecondaryRefreshAndReplaysItOnce() throws {
            let mailbox = ActivationMailbox()
            var reviewing = false
            var secondaryReads = 0
            let server = try FakeGmail { request in
                if reviewing, request.token == secondaryToken, request.path == profilePath {
                    secondaryReads += 1
                    if secondaryReads == 2 {
                        mailbox.primary["p-directWithoutFilter"]?.labels = ["UNREAD"]
                        mailbox.currentHistoryID = "101"
                        mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "101", "history": [
                            ["id": "101", "labelsAdded": [label("p-directWithoutFilter", "UNREAD")]]
                        ]])
                    }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            reviewing = true
            let review = try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            #expect(review.contains("Pending updates: 1 (latest change"))
            #expect(review.contains("Pre-existing mismatches left alone: 1"))
            #expect(review.contains("Later changes"))
            #expect(review.contains("Checkpoint: 100"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
            try relay.success("sync")
            mailbox.history[HistoryPage("101")] = GmailResponse(200, ["historyId": "101"])
            try relay.success("sync")
            try #expect(gmailWrites(server.requests) == [["addLabelIds": ["UNREAD"]]])
        }

        @Test
        func activationRefreshesBothInventoriesAfterValidation() throws {
            let mailbox = ActivationMailbox()
            var changed = false
            let server = try FakeGmail { request in
                if changed, request.token == secondaryToken {
                    if request.path == profilePath {
                        return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "55"])
                    }
                    if request.path == historyPath, request.query["startHistoryId"] == ["50"] {
                        return GmailResponse(200, ["historyId": "55", "history": [
                            ["id": "55", "messagesAdded": [["message": ["id": "duplicate"]]]]
                        ]])
                    }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            mailbox.secondary["duplicate"] = message("duplicate", "<existing@example.test>", "SPAM")
            mailbox.searches["existing@example.test"] = [["s-read", "duplicate"]]
            mailbox.currentHistoryID = "101"
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "101", "history": [
                ["id": "101", "labelsRemoved": [label("p-existing", "UNREAD")]]
            ]])
            changed = true
            server.clearRequests()

            let review = try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            #expect(review.contains("Secondary messages: 7"))
            #expect(review.contains("Unique Message pairs: 4"))
            #expect(review.contains("Pending updates: 0 (latest change"))
            #expect(review.contains("Skipped ambiguous matches: 1"))
            for id in ["p-existing", "duplicate"] {
                #expect(server.requests.filter { $0.path == messagesPath + "/" + id }.count == 1)
            }
            #expect(server.requests.allSatisfy { $0.method == "GET" && $0.path != messagesPath })
            server.clearRequests()
            let result = try relay.run("validate-mailboxes", relay.scratch.file("plan.json").path)
            try #expect(ValidationReport.decode(result.stdout).preview.primaryReadSecondaryUnread == 0)
            #expect(!server.requests.contains { $0.path == messagesPath + "/duplicate" })
            mailbox.history[HistoryPage("101")] = GmailResponse(200, ["historyId": "101"])
            try #expect(relay.success("sync").contains("Skipped updates: 1"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: [primaryToken, secondaryToken])
        func expiredPageCannotProduceEvidenceAndNextAttemptRebuildsOnlyThatMailbox(token: String) throws {
            let mailbox = ActivationMailbox()
            var reject = false
            let server = try FakeGmail { request in
                if reject, request.token == token, request.path == messagesPath, request.query["pageToken"] != nil {
                    return GmailResponse(400)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            _ = try mailboxEvidence(relay)
            let role = token == primaryToken ? "primary" : "secondary"
            try FileManager.default.removeItem(at: relay.state.appendingPathExtension(role + ".inventory"))
            let first = token == primaryToken ? "p-existing" : "s-read"
            if token == primaryToken {
                mailbox.primaryPages = [[first], mailbox.primary.keys.filter { $0 != first }]
            } else {
                mailbox.secondaryPages = [[first], mailbox.secondary.keys.filter { $0 != first }]
            }
            reject = true
            server.clearRequests()
            let failure = try relay.run("validate-mailboxes", relay.scratch.file("plan.json").path)
            #expect(failure.status != 0)
            #expect(failure.stdout.isEmpty)
            #expect(server.requests.contains { $0.path == messagesPath && $0.token == token && $0.query["pageToken"] != nil })
            reject = false
            server.clearRequests()
            _ = try mailboxEvidence(relay)
            let lists = server.requests.filter { $0.path == messagesPath }
            #expect(lists.allSatisfy { $0.token == token })
            #expect(lists.contains { $0.query["pageToken"] == nil })
            #expect(server.requests.contains { $0.path == messagesPath + "/" + first })
        }

        @Test
        func unusualIdentityUsesLiveListingWhenValidationOwnsTheInventory() throws {
            let mailbox = ActivationMailbox()
            let unusual = "<part+tag@example.test>"
            mailbox.primary["p-existing"] = message("p-existing", unusual)
            mailbox.secondary["s-read"] = message("s-read", unusual, "UNREAD")
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("activate", "--approve", "--fixture-evidence", mailboxEvidence(relay).path)
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            mailbox.currentHistoryID = "105"
            let lock = try FileHandle(forUpdating: relay.state.appendingPathExtension("secondary.inventory.lock"))
            defer { try? lock.close() }
            try #require(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            server.clearRequests()
            try #expect(relay.success("sync").contains("Pending updates: 0"))
            #expect(server.requests.contains { $0.path == messagesPath && $0.token == secondaryToken })
            try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]]])
        }

        @Test
        func unusualIdentityRequiresCurrentSecondaryInventoryBeforeWriting() throws {
            let mailbox = ActivationMailbox()
            let unusual = "<part+tag@example.test>"
            mailbox.primary["p-existing"] = message("p-existing", unusual)
            mailbox.secondary["s-read"] = message("s-read", unusual, "UNREAD")
            var expired = false
            let server = try FakeGmail { request in
                if expired, request.token == secondaryToken {
                    if request.path == profilePath {
                        return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "60"])
                    }
                    if request.path == historyPath { return GmailResponse(404) }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("activate", "--approve", "--fixture-evidence", mailboxEvidence(relay).path)
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            expired = true
            server.clearRequests()
            try #expect(relay.run("sync").status != 0)
            try #expect(relay.success("status").contains("Pending updates: 1"))
            #expect(!server.requests.contains { $0.path == messagesPath || $0.method == "POST" })
            mailbox.secondary["duplicate"] = message("duplicate", unusual, "SPAM")
            mailbox.secondaryPages = [mailbox.secondary.keys.sorted()]
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            try #expect(relay.success("sync").contains("Skipped updates: 1"))
            #expect(server.requests.contains { $0.path == messagesPath })
            #expect(!server.requests.contains { $0.method == "POST" })
        }

        @Test
        func validationReconcilesChangesDuringScanAndReusesOnlyCurrentMetadata() throws {
            let mailbox = ActivationMailbox()
            var changed = false
            let server = try FakeGmail { request in
                if request.token == secondaryToken {
                    if request.path == profilePath, changed {
                        return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "55"])
                    }
                    if request.path == historyPath, request.query["startHistoryId"] == ["50"] {
                        if request.query["pageToken"] == nil {
                            return GmailResponse(200, ["historyId": "55", "nextPageToken": "next", "history": [
                                ["id": "51", "messagesAdded": [["message": ["id": "duplicate"]]]]
                            ]])
                        }
                        return GmailResponse(200, ["historyId": "55", "history": [
                            ["id": "52", "labelsAdded": [label("s-directWithFilter", "SPAM")]],
                            ["id": "55", "messagesDeleted": [["message": ["id": "s-directWithoutFilter"]]]]
                        ]])
                    }
                    if request.path == messagesPath + "/s-directWithFilter" {
                        if changed {
                            return GmailResponse(200, message("s-directWithFilter", "<directWithFilter@example.test>", "SPAM").body)
                        }
                        changed = true
                    }
                    if request.path == messagesPath + "/duplicate" {
                        return GmailResponse(200, message("duplicate", "<forwarded@example.test>", "TRASH").body)
                    }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            for _ in 0..<2 {
                let result = try relay.run("validate-mailboxes", plan.path)
                let report = try ValidationReport.decode(result.stdout)
                #expect(report.samples["forwarded"]?.outcome == "ambiguous")
                #expect(report.samples["directWithFilter"]?.outcome == "excludedForSpamOrTrash")
                #expect(report.samples["directWithoutFilter"]?.secondaryMatches == 0)
                #expect(!report.passed)
            }
            #expect(server.requests.filter { $0.path == messagesPath }.count == 2)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: [primaryToken, secondaryToken])
        func validationResumesCompletedPagesAndCountsDuplicatesAcrossRestart(token: String) throws {
            let mailbox = ActivationMailbox()
            let first = token == primaryToken ? "p-forwarded" : "s-forwarded"
            let duplicate = message("duplicate", "<forwarded@example.test>", "TRASH")
            if token == primaryToken {
                mailbox.primary[duplicate.id] = duplicate
                mailbox.primaryPages = [[first], mailbox.primary.keys.filter { $0 != first }]
            } else {
                mailbox.secondary[duplicate.id] = duplicate
                mailbox.secondaryPages = [[first], mailbox.secondary.keys.filter { $0 != first }]
            }
            var interrupted = true
            let server = try FakeGmail { request in
                if interrupted, request.token == token, request.path == messagesPath, request.query["pageToken"] != nil {
                    return GmailResponse(503)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let before = try relay.success("status")
            try #require(relay.run("validate-mailboxes", plan.path).stderr.contains("503"))
            interrupted = false
            server.clearRequests()
            let result = try relay.run("validate-mailboxes", plan.path)
            #expect(result.status != 0)
            let report = try ValidationReport.decode(result.stdout)
            #expect(report.samples["forwarded"]?.outcome == "ambiguous")
            #expect(!server.requests.contains { $0.path == messagesPath + "/" + first })
            #expect(server.requests.allSatisfy { $0.method == "GET" })
            try #expect(relay.success("status") == before)
        }

        #if DEBUG && !MBRELAY_CONFIGURED
        @Test
        func reconnectClearsOnlyTheReplacedMailboxFailure() throws {
            var primaryRejected = false
            var failSave = false
            let server = try FakeGmail { request in
                if request.path == "/token", String(decoding: request.body, as: UTF8.self).contains("grant_type=refresh_token") {
                    return refreshResponse(request) { account in
                        account == "secondary" || primaryRejected ? GmailResponse(400, ["error": "invalid_grant"]) : nil
                    }
                }
                if request.path == "/enroll-login-pair", failSave { return GmailResponse(500) }
                return consent(request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            try #require(relay.run("sync").status != 0)
            primaryRejected = true
            try #require(relay.run("sync").stdout.contains("Notification: Mailbox Relay — Primary"))
            try relay.success("reconnect", "primary")
            primaryRejected = false
            try #expect(relay.success("status").contains("reconnect secondary"))
            try #expect(!relay.run("sync").stdout.contains("Notification:"))
            failSave = true
            try #expect(relay.run("reconnect").status != 0)
            try #expect(relay.success("status").contains("reconnect secondary"))
            failSave = false
            try relay.success("reconnect", "secondary")
            try #expect(!relay.success("status").contains("reconnect secondary"))
            try #expect(relay.run("sync").status != 0)
            try #expect(relay.success("status").contains("reconnect secondary"))
        }

        @Test
        func reconnectBothPreservesHistoryGapForRecoveryReview() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                request.path.hasPrefix("/gmail/") ? mailbox.response(to: request) : consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let activate = ["activate", "--approve", "--fixture-evidence", try mailboxEvidence(relay).path]
            try relay.success(activate)
            try relay.success("reconnect")
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "100"])
            try #expect(relay.run("apply").status != 0)
            try #expect(relay.run("poll").status != 0)
            try #expect(relay.success("sync").contains("Activation: inactive"))
            _ = try mailboxEvidence(relay)
            try relay.success(activate)
            mailbox.history[HistoryPage("100")] = GmailResponse(404)
            try #expect(relay.run("sync").stderr.contains("History gap"))
            try #expect(relay.success("status").contains("Health: History gap"))
            try #expect(relay.run(activate).stderr.contains("recovery-report"))
            #expect(!server.requests.contains { $0.path.hasSuffix("/modify") })
        }

        @Test
        func reconnectRequiresScheduledEvidenceAndRenewalBeforeReplay() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                if request.path.hasPrefix("/gmail/") { return mailbox.response(to: request) }
                if request.path == "/revoke" { return GmailResponse(200) }
                return consent(request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let activate = ["activate", "--approve", "--fixture-evidence", try mailboxEvidence(relay).path]
            try relay.success(activate)
            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #require(relay.success("sync").contains("Pending updates: 1"))
            try relay.success("disconnect")
            try relay.success("reconnect", "primary")
            try #expect(relay.success("status").contains("Health: Reconnecting"))
            try #expect(relay.success("status").contains("reconnect secondary"))
            try #expect(relay.run(activate).status != 0)
            server.clearRequests()
            try relay.success("sync")
            #expect(server.requests.isEmpty)
            try relay.success("reconnect", "secondary")
            try #expect(relay.run(activate).status != 0)
            mailbox.currentHistoryID = "110"
            // Inventory is still at validation's position. Sync already consumed the first change.
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "110", "history": [
                ["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]],
                ["id": "110", "labelsAdded": [label("p-unread", "UNREAD")]]
            ]])
            mailbox.history[HistoryPage("105")] = GmailResponse(
                200, ["historyId": "110", "history": [["id": "110", "labelsAdded": [label("p-unread", "UNREAD")]]]]
            )
            try #expect(relay.success("sync").contains("Pending updates: 1"))
            try #expect(relay.run(activate).status != 0)
            _ = try mailboxEvidence(relay)
            mailbox.inventoryAvailable = false
            mailbox.searches["existing@example.test"] = [["s-read"]]
            try #expect(relay.success("sync").contains("Checkpoint: 105"))
            #expect(!server.requests.contains { $0.path.hasSuffix("/modify") })
            try relay.success(activate)
            server.clearRequests()
            try #expect(relay.success("sync").contains("Checkpoint: 110"))
            try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]], ["addLabelIds": ["UNREAD"]]])
        }

        @Test(arguments: ["primary", "secondary"])
        func revokedRefreshPausesUntilTheMailboxRecovers(role: String) throws {
            let mailbox = ActivationMailbox()
            var rejected = false
            let server = try FakeGmail { request in
                guard request.path == "/token" else { return mailbox.response(to: request) }
                return refreshResponse(request) { account in
                    guard rejected, role == account else { return nil }
                    return GmailResponse(400, ["error": "invalid_grant", "error_description": "private-code"])
                }
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            try relay.success("activate", "--approve", "--fixture-evidence", mailboxEvidence(relay).path)
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            mailbox.searches["existing@example.test"] = nil
            try #require(relay.success("sync").contains("Pending updates: 1"))
            mailbox.searches["existing@example.test"] = [["s-read"]]
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            rejected = true
            #if MBRELAY_PRODUCTION
            let command = "mbrelay"
            #else
            let command = "mbrelay-dev"
            #endif
            let alert = "Notification: Mailbox Relay — \(role.capitalized) mailbox needs access. Run \(command) reconnect \(role)."
            for attempt in 0..<2 {
                let failure = try relay.run("sync")
                let alerts = failure.stdout.split(separator: "\n").filter { $0.hasPrefix("Notification:") }.map(String.init)
                #expect(alerts == (attempt == 0 ? [alert] : []))
                #expect(failure.status != 0)
                let status = try relay.success("status")
                #expect(status.contains("Health: Paused"))
                #expect(status.contains("\(role.capitalized) mailbox"))
                #expect(status.contains("reconnect \(role)"))
                #expect(status.contains("Pending updates: 1"))
                for secret in ["private-code", primaryToken, secondaryToken, "fixture-refresh"] {
                    #expect(!(status + failure.stderr + failure.stdout).contains(secret))
                }
            }
            #expect(!server.requests.contains { $0.path.hasSuffix("/modify") })
            rejected = false
            let recovered = try relay.success("sync")
            #expect(recovered.contains("Pending updates: 0"))
            #expect(!recovered.contains("reconnect"))
            #expect(server.requests.contains { $0.path.hasSuffix("/s-read/modify") })
            rejected = true
            try #expect(relay.run("sync").stdout.contains(alert))
        }

        @Test
        func unresolvedSecondaryDoesNotAlertAgainAfterPrimaryBlocksVerification() throws {
            var primaryRejected = false
            let server = try FakeGmail { request in
                guard request.path == "/token" else { return profiles(request) }
                return refreshResponse(request) { account in
                    account == "secondary" || primaryRejected ? GmailResponse(400, ["error": "invalid_grant"]) : nil
                }
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            try #expect(relay.run("sync").stdout.contains("Notification: Mailbox Relay — Secondary"))
            primaryRejected = true
            try #expect(relay.run("sync").stdout.contains("Notification: Mailbox Relay — Primary"))
            primaryRejected = false
            try #expect(!relay.run("sync").stdout.contains("Notification:"))
            try #expect(relay.success("status").contains("reconnect secondary"))
            // Primary refreshed successfully on the previous run, so its next rejection is new.
            primaryRejected = true
            try #expect(relay.run("sync").stdout.contains("Notification: Mailbox Relay — Primary"))
        }

        @Test(arguments: ["primary", "secondary"])
        func temporaryRefreshFailuresBackOffWithoutRequestingConsent(role: String) throws {
            var responses = [503, 429]
            let server = try FakeGmail { request in
                guard request.path == "/token" else { return profiles(request) }
                return refreshResponse(request) { account in
                    guard role == account, !responses.isEmpty else { return nil }
                    return GmailResponse(responses.removeFirst(), ["error": "private-code"])
                }
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            let start = ContinuousClock.now
            try relay.success("sync")
            #expect(start.duration(to: .now) >= .seconds(3))
            for code in [503, 429] {
                responses = Array(repeating: code, count: 4)
                let failed = try relay.run("sync")
                #expect(failed.status != 0)
                #expect(!failed.stdout.contains("Notification:"))
                let status = try relay.success("status")
                #expect(status.contains("HTTP \(code)"))
                #expect(status.contains(role.capitalized))
                #expect(!status.contains("reconnect"))
                #expect(!(status + failed.stderr).contains("private-code"))
                responses = []
                try relay.success("sync")
                try #expect(!relay.success("status").contains("Scheduled sync failure"))
            }
        }

        @Test
        func rejectedRefreshDuringWriteStopsTheQueue() throws {
            let mailbox = ActivationMailbox()
            var expired = false
            var rejected = false
            let server = try FakeGmail { request in
                if request.path == "/token" {
                    return refreshResponse(request) { account in
                        rejected && account == "secondary" ? GmailResponse(400, ["error": "invalid_grant"]) : nil
                    }
                }
                if expired && request.path.hasSuffix("/modify") {
                    expired = false
                    rejected = true
                    return GmailResponse(401)
                }
                return mailbox.response(to: request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            try relay.success("activate", "--approve", "--fixture-evidence", mailboxEvidence(relay).path)
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [
                    ["id": "104", "labelsRemoved": [label("p-existing", "UNREAD")]],
                    ["id": "105", "labelsAdded": [label("p-unread", "UNREAD")]]
                ]
            ])
            expired = true
            try #expect(relay.run("sync").status != 0)
            let status = try relay.success("status")
            #expect(status.contains("reconnect secondary"))
            #expect(status.contains("Pending updates: 2"))
            #expect(server.requests.filter { $0.path.hasSuffix("/modify") }.count == 1)
        }

        @Test(arguments: ["primary", "secondary"])
        func gmailQuotaIsNotARejectedGrant(role: String) throws {
            let token = role == "primary" ? primaryToken : secondaryToken
            var limited = true
            let server = try FakeGmail { request in
                if request.path == "/token" { return refreshResponse(request) { _ in nil } }
                if request.token == token, limited {
                    limited = false
                    return GmailResponse(403, ["error": ["errors": [["reason": "userRateLimitExceeded"]]]])
                }
                return profiles(request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            try relay.success("sync")
        }

        @Test
        func exhaustedGmailQuotaIsReportedWithoutSignIn() throws {
            let server = try FakeGmail { request in
                if request.path == "/token" { return refreshResponse(request) { _ in nil } }
                return GmailResponse(403, ["error": ["errors": [["reason": "userRateLimitExceeded"]]]],
                                     headers: ["Retry-After": "120"])
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            let failed = try relay.run("sync")
            #expect(failed.status != 0)
            #expect(!failed.stderr.contains("authorization"))
            try #expect(relay.success("status").contains("userRateLimitExceeded"))
        }

        @Test
        func interruptedGmailReadsRetryAndReportConnectivity() throws {
            var interrupted = true
            let server = try FakeGmail { request in
                if request.path == "/token" { return refreshResponse(request) { _ in nil } }
                if interrupted {
                    return GmailResponse(200, headers: ["Content-Length": "500"])
                }
                return profiles(request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["refresh"] = true
            let relay = try RelayCLI(configuration)
            let start = ContinuousClock.now
            try #expect(relay.run("sync").status != 0)
            #expect(start.duration(to: .now) >= .seconds(3))
            let status = try relay.success("status")
            #expect(status.contains("Could not reach Gmail"))
            #expect(!status.contains("reconnect"))
            interrupted = false
            try relay.success("sync")
        }

        @Test
        func disconnectRevokesBothGrantsAndRetainsPendingWork() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                request.path == "/revoke" ? GmailResponse(200) : mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let original = try Data(contentsOf: relay.config)
            let evidence = try mailboxEvidence(relay)
            try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #require(relay.success("sync").contains("Pending updates: 1"))
            server.clearRequests()
            let result = try relay.run("disconnect")
            let output = try result.successful()
            #expect(result.stderr.contains("other installations"))
            #expect(output.contains("Disconnected"))
            #expect(server.requests == [
                GmailRequest("POST", "/revoke", body: Data("token=primary-fixture-token".utf8)),
                GmailRequest("POST", "/revoke", body: Data("token=secondary-fixture-token".utf8))
            ])
            try #expect(Data(contentsOf: relay.config) == original)
            let status = try relay.success("status")
            #expect(status.contains("Checkpoint: 105"))
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("p-existing\tread"))
        }

        @Test
        func disconnectRemainsEffectiveAcrossRepeatedCommands() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                request.path == "/revoke" ? GmailResponse(200) : mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            let activate = ["activate", "--approve", "--fixture-evidence", evidence.path]
            try relay.success(activate)
            try relay.success("disconnect")
            server.clearRequests()
            try relay.success("disconnect")
            try relay.success("sync")
            try #expect(relay.run(activate).status != 0)
            try #expect(relay.run("apply").status != 0)
            let status = try relay.success("status")
            #expect(status.contains("Disconnected"))
            #expect(status.contains("Checkpoint: 100"))
            #expect(server.requests.isEmpty)
        }

        @Test
        func disconnectReportsEachUnconfirmedRevocationEvenOnRepeat() throws {
            for failed in [primaryToken, secondaryToken, "both"] {
                let server = try FakeGmail { request in
                    if failed == "both" || request.body == Data("token=\(failed)".utf8) {
                        return GmailResponse(503, ["error": "private response"])
                    }
                    return GmailResponse(200)
                }
                let relay = try RelayCLI(RelayConfiguration(server.baseURL))
                for _ in 0..<2 {
                    let result = try relay.run("disconnect")
                    #expect(result.status != 0)
                    #expect(result.stderr.contains("Primary mailbox") == (failed != secondaryToken))
                    #expect(result.stderr.contains("Secondary mailbox") == (failed != primaryToken))
                    #expect(result.stderr.contains("https://myaccount.google.com/connections"))
                    for secret in [primaryToken, secondaryToken, "private response"] {
                        #expect(!(result.stderr + result.stdout).contains(secret))
                    }
                    try relay.success("sync")
                }
                #expect(server.requests.map(\.path) == ["/revoke", "/revoke"])
                try #expect(relay.success("status").contains("Disconnected"))
            }
        }

        @Test
        func disconnectWaitsForSyncAndPausesQueuedRunsBeforeRevocation() throws {
            let mailbox = ActivationMailbox()
            let syncing = TestSignal(), finishSync = TestSignal()
            let revoking = TestSignal(), finishRevoke = TestSignal()
            defer { finishSync.signal(); finishRevoke.signal() }
            let server = try FakeGmail { request in
                if mailbox.currentHistoryID == "106", request.path == historyPath, request.query["startHistoryId"] == ["100"] {
                    syncing.signal()
                    _ = finishSync.wait(5)
                }
                if request.path == "/revoke" {
                    revoking.signal()
                    _ = finishRevoke.wait(5)
                    return GmailResponse(200)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            mailbox.currentHistoryID = "106"
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "106"])
            let sync = try relay.start(["sync"])
            try #require(syncing.wait(3))
            let disconnect = try relay.start(["disconnect"])
            #expect(!revoking.wait(0.25))
            finishSync.signal()
            try #expect(sync.wait().successful().contains("Checkpoint: 106"))
            try #require(revoking.wait(3))
            try #expect(relay.success("status").contains("Disconnecting"))
            server.clearRequests()
            let queued = try relay.start(["sync"])
            finishRevoke.signal()
            _ = try disconnect.wait().successful()
            _ = try queued.wait().successful()
            #expect(server.requests.map(\.path) == ["/revoke"])
        }

        #endif
        private var environment: String {
            #if MBRELAY_PRODUCTION
            "production"
            #else
            "development"
            #endif
        }

        private var logDirectory: String { "Logs-" + environment }

        @Test
        func statusRotatesLegacyLogsByUTCModificationDayWithoutDailyLogs() throws {
            let server = try FakeGmail(ActivationMailbox().response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-03-01T12:00:00Z"
            let relay = try RelayCLI(configuration)
            let files = FileManager.default
            let expired = try Date("2026-01-30T23:59:59Z", strategy: .iso8601)
            let retained = try Date("2026-01-31T00:00:00Z", strategy: .iso8601)
            for name in ["validation.jsonl", "validation.err", "validation.jsonl.bak", "approval.json"] {
                let url = relay.scratch.file(name)
                try Data("example".utf8).write(to: url)
                let date = name == "validation.err" ? retained : expired
                try files.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            }
            try relay.success("status")
            try #expect(relay.scratch.contents().contains("validation.jsonl"))

            configuration.environment = environment
            try configuration.write(to: relay.config)
            try relay.success("status")
            let remaining = try relay.scratch.contents()
            #expect(!remaining.contains("validation.jsonl"))
            #expect(remaining.contains("validation.err"))
            #expect(!remaining.contains(logDirectory))

            configuration.fixture?["now"] = "2026-03-02T00:00:00Z"
            try configuration.write(to: relay.config)
            try relay.success("status")
            let nextDay = try relay.scratch.contents()
            #expect(!nextDay.contains("validation.err"))
            #expect(nextDay.contains("validation.jsonl.bak"))
            #expect(nextDay.contains("approval.json"))
        }

        @Test
        func statusPreservesLegacyLogNamesLinkedToApprovalEvidence() throws {
            let server = try FakeGmail(ActivationMailbox().response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.environment = environment
            let relay = try RelayCLI(configuration)
            let files = FileManager.default
            let evidence = relay.scratch.file("sync-approval.json")
            let output = relay.scratch.file("validation.jsonl")
            let error = relay.scratch.file("validation.err")
            try Data("approval".utf8).write(to: evidence)
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: evidence.path)
            try files.linkItem(at: evidence, to: output)
            try files.createSymbolicLink(at: error, withDestinationURL: evidence)
            try relay.success("status")
            try #expect(String(contentsOf: output, encoding: .utf8) == "approval")
            try #expect(files.destinationOfSymbolicLink(atPath: error.path) == evidence.path)
            try #expect(String(contentsOf: evidence, encoding: .utf8) == "approval")
        }

        @Test
        func statusRequiresExactLegacyLogNames() throws {
            let server = try FakeGmail(ActivationMailbox().response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.environment = environment
            let relay = try RelayCLI(configuration)
            let unrelated = relay.scratch.file("Validation.err")
            try Data("unrelated".utf8).write(to: unrelated)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: unrelated.path)
            try relay.success("status")
            try #expect(relay.scratch.contents().contains("Validation.err"))
        }

        @Test
        func scheduledLogsArePrivateAndResumeAfterRotation() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let relay = try RelayCLI(configuration)
            let logs = relay.scratch.file(logDirectory)
            let files = FileManager.default
            for date in ["2026-01-30", "2026-03-01"] {
                configuration.fixture?["now"] = date + "T12:00:00Z"
                configuration.fixture?["primary"] = ["accessToken": "rejected", "scopes": [scopePrefix + "gmail.metadata"]]
                try configuration.write(to: relay.config)
                try #expect(relay.run("sync").status != 0)
                configuration.fixture?["primary"] = ["accessToken": primaryToken, "scopes": [scopePrefix + "gmail.metadata"]]
                try configuration.write(to: relay.config)
                try relay.success("sync")
                try relay.success("sync")
                let names = try files.contentsOfDirectory(atPath: logs.path).sorted()
                #expect(names == ["validation.\(date).err", "validation.\(date).jsonl"])
                for name in names {
                    let url = logs.appendingPathComponent(name)
                    let attributes = try files.attributesOfItem(atPath: url.path)
                    #expect(attributes[.posixPermissions] as? Int == 0o600)
                    let text = try String(contentsOf: url, encoding: .utf8)
                    #expect(text.split(separator: "\n").count == (name.hasSuffix(".err") ? 1 : 2))
                    for secret in [primaryToken, secondaryToken, primaryEmail, "rejected", "fixture authentication detail"] {
                        #expect(!text.contains(secret))
                    }
                }
            }
        }

        @Test
        func statusPrunesOnlyExpiredOperationalLogsAndKeepsApprovalEvidence() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-03-01T12:00:00Z"
            let relay = try RelayCLI(configuration)
            let evidence = try mailboxEvidence(relay)
            let activate = ["activate", "--approve", "--fixture-evidence", evidence.path]
            try relay.success(activate)
            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #require(relay.success("sync").contains("Pending updates: 1"))
            let files = FileManager.default
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: evidence.path)
            let logs = relay.scratch.file(logDirectory)
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: relay.state.path)
            for name in [
                "validation.2026-01-30.jsonl", "validation.2026-01-30.err", "validation.2026-01-31.jsonl", "other.err",
                "indexing.2026-01-30.jsonl", "indexing.2026-01-31.jsonl", "indexing.2026-01-30.err"
            ] {
                try Data("example".utf8).write(to: logs.appendingPathComponent(name))
            }
            let status = try relay.success("status")
            #expect(status.contains("Checkpoint: 105"))
            #expect(status.contains("Pending updates: 1"))
            let remaining = try files.contentsOfDirectory(atPath: logs.path).sorted()
            #expect(remaining == [
                "indexing.2026-01-30.err", "indexing.2026-01-31.jsonl", "indexing.2026-03-01.jsonl",
                "other.err", "validation.2026-01-31.jsonl", "validation.2026-03-01.jsonl"
            ])
            try #expect(relay.success(activate) == status)
            server.clearRequests()
            _ = try mailboxEvidence(relay)
            #expect(!server.requests.contains { $0.path == messagesPath })
        }

        @Test
        func changedGrantsTriggerReadOnlyRevalidationUntilExplicitApproval() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let config = try RelayCLI(configuration)
            let evidence = try mailboxEvidence(config).path
            try config.success("activate", "--approve", "--fixture-evidence", evidence)
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            configuration.fixture?["primary"] = ["accessToken": "rejected", "scopes": [scopePrefix + "gmail.metadata"]]
            try configuration.write(to: config.config)
            try #expect(config.run("sync").status != 0)
            try #expect(config.success("status").contains("Health: Failed"))
            configuration.fixture?["primary"] = ["accessToken": "renewed", "scopes": [scopePrefix + "gmail.metadata"]]
            try configuration.write(to: config.config)
            for _ in 0..<2 {
                server.clearRequests()
                let paused = try config.success("sync")
                #expect(paused.contains("Health: Paused"))
                #expect(paused.contains("Checkpoint: 100"))
                #expect(paused.contains("Last successful run: none"))
                try #expect(config.success("status").contains("Health: Paused"))
                #expect(server.requests.map(\.path) == [profilePath, profilePath])
                #expect(server.requests.allSatisfy { $0.method == "GET" })
            }
            _ = try mailboxEvidence(config)
            try config.success("activate", "--approve", "--fixture-evidence", evidence)
            try #expect(config.success("sync").contains("Checkpoint: 105"))
            try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]]])
        }

        @Test(arguments: [true, false])
        func primaryDeliveryNeedsMetadataOrConfirmedDeletionBeforeSync(deleted: Bool) throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("activate", "--approve", "--fixture-evidence", mailboxEvidence(relay).path)
            var changes: [JSONObject] = [
                ["id": "101", "messagesAdded": [["message": ["id": "late"]]]],
                ["id": "102", "labelsRemoved": [label("p-existing", "UNREAD")]]
            ]
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "102", "history": changes])
            try #expect(relay.run("sync").status != 0)
            try #expect(relay.success("status").contains("Checkpoint: 100"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
            if deleted {
                changes.append(["id": "103", "messagesDeleted": [["message": ["id": "late"]]]])
                mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "103", "history": changes])
                try relay.success("sync")
                try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]]])
            } else {
                mailbox.primary["late"] = message("late", "<existing@example.test>", "SPAM")
                try #expect(relay.success("sync").contains("Ambiguous Primary match: 1"))
                #expect(server.requests.allSatisfy { $0.method == "GET" })
            }
        }

        @Test
        func renewalRepairsAnOlderPrimaryIndexWithoutLosingPendingWork() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let relay = try RelayCLI(configuration)
            try relay.success("activate", "--approve", "--fixture-evidence", mailboxEvidence(relay).path)
            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]
            ])
            try #require(relay.success("sync").contains("Pending updates: 1"))

            // A new validation sees a pre-existing duplicate missed by the old installation.
            mailbox.primary["hidden"] = message("hidden", "<existing@example.test>", "TRASH")
            mailbox.primaryPages[0].append("hidden")
            configuration.fixture?["primary"] = ["accessToken": "renewed", "scopes": [scopePrefix + "gmail.metadata"]]
            try configuration.write(to: relay.config)
            let plan = relay.scratch.file("plan.json")
            let evidence = relay.scratch.file("mailboxes.json")
            try Data(relay.success("validate-mailboxes", plan.path).utf8).write(to: evidence)
            try #expect(relay.success("activate", "--approve", "--fixture-evidence", evidence.path).contains("Pending updates: 1"))
            mailbox.searches["existing@example.test"] = [["s-read"]]
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            try #expect(relay.success("sync").contains("Ambiguous Primary match: 1"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func renewedApprovalKeepsPendingUpdatesAndReplaysChangesSinceTheSavedCheckpoint() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let config = try RelayCLI(configuration)
            let evidence = try mailboxEvidence(config).path
            let activate = ["activate", "--approve", "--fixture-evidence", evidence]
            try config.success(activate)
            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #require(config.success("sync").contains("Pending updates: 1"))
            let before = try config.success("status")

            mailbox.currentHistoryID = "110"
            mailbox.history[HistoryPage("105")] = GmailResponse(
                200,
                ["historyId": "110", "history": [["id": "110", "labelsAdded": [label("p-unread", "UNREAD")]]]]
            )
            configuration.fixture?["primary"] = ["accessToken": "renewed", "scopes": [scopePrefix + "gmail.metadata"]]
            try configuration.write(to: config.config)
            try #expect(config.run(activate).status != 0)
            _ = try mailboxEvidence(config)
            server.clearRequests()
            try #expect(config.success(activate) == before)
            #expect(server.requests.map(\.path) == [profilePath, profilePath, profilePath])
            mailbox.searches["existing@example.test"] = [["s-read"]]
            try #expect(config.success("sync").contains("Checkpoint: 110"))
            try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]], ["addLabelIds": ["UNREAD"]]])
        }

        @Test
        func expiredValidationHistoryOnlyPausesWhenTheInitialCheckpointExpired() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            mailbox.currentHistoryID = "90"
            try relay.success("validation-checkpoint")
            mailbox.currentHistoryID = "100"
            mailbox.history[HistoryPage("90")] = GmailResponse(404)
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            try #expect(relay.run("validate-mailboxes", plan.path).stderr.contains("recovery-report"))
            try #expect(relay.success("status").contains("Health: History gap"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: [true, false])
        func expiredInventoryChecksTheEarlierInitialCheckpoint(initialExpired: Bool) throws {
            let mailbox = ActivationMailbox()
            mailbox.currentHistoryID = "90"
            let server = try FakeGmail { request in
                if request.token == primaryToken, request.path == messagesPath {
                    mailbox.currentHistoryID = "120"
                    mailbox.history[HistoryPage("100")] = GmailResponse(404)
                    mailbox.history[HistoryPage("90")] = initialExpired ? GmailResponse(404) : GmailResponse(200, ["historyId": "120"])
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("validation-checkpoint")
            mailbox.currentHistoryID = "100"
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let failed = try relay.run("validate-mailboxes", plan.path)
            try #require(failed.status != 0)
            #expect(failed.stderr.contains(initialExpired ? "recovery-report" : "Retry to rebuild"))
            let status = try relay.success("status")
            #expect(status.contains("Health: History gap") == initialExpired)
            #expect(status.contains(initialExpired ? "Checkpoint: 90" : "Checkpoint: none"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func historyExpiringDuringInitialScanStaysPausedAcrossInventoryRebuild() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail { request in
                if request.token == primaryToken, request.path == messagesPath {
                    mailbox.currentHistoryID = "120"
                    mailbox.history[HistoryPage("100")] = GmailResponse(404)
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let failed = try relay.run("validate-mailboxes", plan.path)
            #expect(failed.stderr.contains("recovery-report"))
            try #require(relay.success("status").contains("Health: History gap"))
            let evidence = try mailboxEvidence(relay)
            let activate = ["activate", "--approve", "--fixture-evidence", evidence.path]
            try #expect(relay.run(activate).stderr.contains("History gap"))
            try #expect(relay.success("recovery-report").contains("Checkpoint: 100"))
            try #expect(relay.run("recover").stderr.contains("--approve"))
            try #expect(relay.success("sync").contains("Health: History gap"))
            try relay.success("recover", "--approve")
            try #expect(relay.success("sync").contains("Activation: inactive"))
            try #expect(relay.run("activate", "--approve").status != 0)
            mailbox.history[HistoryPage("120")] = GmailResponse(200, ["historyId": "120"])
            try #expect(relay.success(activate).contains("Checkpoint: 120"))
            try #expect(relay.success("sync").contains("Pending updates: 0"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func expiredInitialHistoryBlocksActivationUntilRecovery() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            let activate = ["activate", "--approve", "--fixture-evidence", evidence.path]
            mailbox.currentHistoryID = "120"
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "120", "history": [["id": "120", "messages": [["id": "p-existing"]]]]
            ])
            _ = try mailboxEvidence(relay)
            mailbox.history[HistoryPage("100")] = GmailResponse(404)
            try #require(relay.run(activate).stderr.contains("History gap"))
            try #expect(relay.success("status").contains("Activation: inactive"))
            let skipped = try relay.run("recover", "--approve")
            try #require(skipped.stderr.contains("recovery-report"))
            try #expect(relay.success("recovery-report").contains("Checkpoint: 100"))
            try relay.success("recover", "--approve")
            mailbox.history[HistoryPage("120")] = GmailResponse(200, ["historyId": "120"])
            try #expect(relay.success(activate).contains("Checkpoint: 120"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func initialIndexingReplaysValidationAndGivesLateCopiesAnHourAfterFirstSync() throws {
            let mailbox = ActivationMailbox()
            mailbox.currentHistoryID = "90"
            let server = try FakeGmail { request in
                if request.token == secondaryToken, request.path == profilePath, mailbox.secondary["s-late"] != nil {
                    return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "55"])
                }
                return mailbox.response(to: request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-06-01T09:00:00Z"
            let relay = try RelayCLI(configuration)
            let checkpoint = try relay.run("validation-checkpoint")
            try #expect(checkpoint.successful() == "90\n")
            #expect(checkpoint.stderr.contains("already unread in both mailboxes"))
            #expect(checkpoint.stderr.contains("previously read Secondary copy unread"))
            mailbox.currentHistoryID = "100"
            mailbox.primary["p-forwarded"]?.labels = ["UNREAD"]
            mailbox.primary["late"] = message("late", "<late@example.test>", "UNREAD")
            mailbox.primaryPages[0].append("late")
            mailbox.history[HistoryPage("90")] = GmailResponse(200, ["historyId": "100", "history": [
                ["id": "91", "labelsRemoved": [label("p-forwarded", "UNREAD")]],
                ["id": "95", "labelsAdded": [label("p-forwarded", "UNREAD"), label("late", "UNREAD")]]
            ]])
            mailbox.inventoryAvailable = false
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            try #require(relay.run("validate-mailboxes", plan.path).status != 0)
            mailbox.inventoryAvailable = true
            _ = try mailboxEvidence(relay)
            let evidence = try mailboxEvidence(relay)
            try relay.success("sync")
            let declined = try RelayProcess(
                ["--config", relay.config.path, "activate", "--approve", "--fixture-evidence", evidence.path],
                input: "no\n"
            ).wait()
            #expect(declined.status != 0)
            #expect(declined.stdout.contains("Primary messages: 6"))
            #expect(declined.stdout.contains("Secondary messages: 6"))
            #expect(declined.stdout.contains("Unique Message pairs: 5"))
            #expect(declined.stdout.contains("Pending updates: 2"))
            #expect(declined.stdout.contains("Pre-existing mismatches left alone: 1"))
            #expect(declined.stdout.hasSuffix("Enable sync? Type yes to approve: "))
            try #expect(relay.success("status").contains("Activation: inactive"))
            configuration.fixture?["now"] = "2026-06-01T11:00:00Z"
            try configuration.write(to: relay.config)
            try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
            configuration.fixture?["now"] = "2026-06-01T12:00:00Z"
            try configuration.write(to: relay.config)
            let first = try relay.success("sync")
            #expect(first.contains("Retry until 2026-06-01T13:00:00"))
            #expect(server.requests.filter { $0.method == "POST" }.map(\.path) == ["\(messagesPath)/s-forwarded/modify"])
            try #expect(gmailWrites(server.requests) == [["addLabelIds": ["UNREAD"]]])
            configuration.fixture?["now"] = "2026-06-01T12:59:59Z"
            try configuration.write(to: relay.config)
            mailbox.secondary["s-late"] = message("s-late", "<late@example.test>")
            mailbox.searches["late@example.test"] = [["s-late"]]
            try #expect(relay.success("sync").contains("Pending updates: 0"))
            #expect(mailbox.secondary["s-late"]?.labels == ["UNREAD"])
            #expect(mailbox.secondary["s-read"]?.labels.contains("UNREAD") == true)
        }

        @Test
        func activationReplaysSetupHistoryIndependentlyOfPollAndLeavesExistingMismatchesAlone() throws {
            let mailbox = ActivationMailbox()

            let server = try FakeGmail(mailbox.response(to:))
            let config = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(config).path
            try config.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #expect(config.success("poll").contains("Pending updates: 1"))
            try #expect(config.success("sync").contains("Activation: inactive"))
            try #expect(config.run("activate", "--approve").status != 0)
            try #expect(config.run("activate", "--fixture-evidence", evidence).status != 0)

            mailbox.currentHistoryID = "110"
            let before = try config.success("status")
            mailbox.inventoryAvailable = false
            mailbox.history[HistoryPage("100")] = GmailResponse(503)
            let rejected = try config.run("activate", "--approve", "--fixture-evidence", evidence)
            #expect(rejected.stderr.contains("HTTP 503"))
            try #expect(config.success("status") == before)
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "110", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try config.success("activate", "--approve", "--fixture-evidence", evidence)
            let status = try config.success("status")
            #expect(status.contains("Activation: active"))
            #expect(status.contains("Checkpoint: 100"))
            #expect(status.contains("Pending updates: 0"))
            mailbox.history[HistoryPage("110")] = GmailResponse(200, ["historyId": "110"])
            try config.success("sync")
            try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]]])
            server.clearRequests()

            mailbox.history[HistoryPage("110")] = GmailResponse(
                200,
                ["historyId": "115", "history": [["id": "115", "labelsAdded": [label("p-unread", "UNREAD")]]]]
            )
            mailbox.currentHistoryID = "115"
            try #expect(
                config.success("activate", "--approve", "--fixture-evidence", evidence).contains("Checkpoint: 110")
            )
            try config.success("sync")
            let writes = server.requests.filter { request in request.method == "POST" }
            #expect(writes.map(\.path) == ["\(messagesPath)/s-unread/modify"])
            #expect(writes.map(\.token) == [secondaryToken])
            try #expect(gmailWrites(writes) == [["addLabelIds": ["UNREAD"]]])
        }

        @Test
        func liveActivationRejectsTheFixtureEvidenceOptionBeforeLoadingCredentials() throws {
            let mailbox = ActivationMailbox()

            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let config = try RelayCLI(configuration)
            let evidence = try mailboxEvidence(config).path
            configuration.fixture = nil
            try configuration.write(to: config.config)
            server.clearRequests()

            let rejected = try config.run("activate", "--approve", "--fixture-evidence", evidence)
            #expect(rejected.status != 0)
            #expect(rejected.stderr.contains("Fixture evidence cannot authorize live activation"))
            #expect(server.requests.isEmpty)
            try RelayConfiguration(server.baseURL).write(to: config.config)
            try #expect(config.success("status").contains("Activation: inactive"))
        }

        @Test(arguments: ["SPAM", "TRASH", "duplicate", "missing"])
        func secondaryDuplicatesCannotValidateAnIneligibleDirectWithFilterPrimary(fault: String) throws {
            let mailbox = ActivationMailbox()
            let identity = "<directWithFilter@example.test>"
            mailbox.secondary["duplicate"] = message("duplicate", identity)
            mailbox.secondaryPages = [mailbox.secondary.keys.sorted()]
            switch fault {
                case "duplicate": mailbox.primary["extra"] = message("extra", identity)

                case "missing": mailbox.primary["p-directWithFilter"] = nil

                default: mailbox.primary["p-directWithFilter"]?.labels = [fault]
            }
            mailbox.primaryPages = [mailbox.primary.keys.sorted()]
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let result = try relay.run("validate-mailboxes", plan.path)
            let report = try ValidationReport.decode(result.stdout)
            #expect(result.status != 0)
            #expect(!report.passed)
            let sample = try #require(report.samples["directWithFilter"])
            #expect(sample.secondaryMatches == 2)
            #expect(sample.outcome != "skippedAmbiguousSecondary")
        }

        @Test
        func verifiedDirectWithFilterSkipAllowsApprovalButNeverWritesToDuplicates() throws {
            let mailbox = ActivationMailbox()
            mailbox.secondary["duplicate"] = message("duplicate", "<directWithFilter@example.test>")
            mailbox.secondaryPages = [mailbox.secondary.keys.sorted()]
            mailbox.searches["directWithFilter@example.test"] = [["s-directWithFilter", "duplicate"]]
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            let report = try ValidationReport.decode(String(contentsOf: evidence, encoding: .utf8))
            #expect(report.passed)
            #expect(report.samples["directWithFilter"] == ValidationReport.Sample(
                outcome: "skippedAmbiguousSecondary", paired: false, primaryMatches: 1, secondaryMatches: 2
            ))
            try #expect(relay.run("activate", "--fixture-evidence", evidence.path).status != 0)
            try relay.success("activate", "--approve", "--fixture-evidence", evidence.path)
            mailbox.currentHistoryID = "105"
            mailbox.primary["p-directWithFilter"]?.labels = ["UNREAD"]
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [["id": "105", "labelsAdded": [label("p-directWithFilter", "UNREAD")]]]
            ])
            try relay.success("sync")
            try #expect(relay.success("status").contains("Skipped updates: 1"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test(arguments: ["forwarded", "directWithoutFilter", "legacy", "paired", "primary", "secondary", "preview", "failed"])
        func activationRejectsContradictorySkipEvidence(fault: String) throws {
            let mailbox = ActivationMailbox()
            mailbox.secondary["duplicate"] = message("duplicate", "<directWithFilter@example.test>")
            mailbox.secondaryPages = [mailbox.secondary.keys.sorted()]
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(relay)
            var report = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: evidence)) as? JSONObject)
            var samples = try #require(report["samples"] as? [String: JSONObject])
            switch fault {
                case "forwarded", "directWithoutFilter":
                    let skip = samples["directWithFilter"]
                    samples["directWithFilter"] = samples[fault]
                    samples[fault] = skip

                case "legacy": samples["directWithFilter"]?["outcome"] = "ambiguous"

                case "paired": samples["directWithFilter"]?["paired"] = true

                case "primary": samples["directWithFilter"]?["primaryMatches"] = 2

                case "secondary": samples["directWithFilter"]?["secondaryMatches"] = 1

                case "preview":
                    var preview = try #require(report["preview"] as? JSONObject)
                    preview["pairingExceptions"] = ["Primary messages with an ambiguous Secondary identity": 0]
                    report["preview"] = preview

                default: report["passed"] = false
            }
            report["samples"] = samples
            try writeJSON(report, to: evidence)
            server.clearRequests()
            let rejected = try relay.run("activate", "--approve", "--fixture-evidence", evidence.path)
            #expect(rejected.status != 0)
            #expect(rejected.stderr.contains("successful validation for this Gmail fixture and mailbox pair"))
            #expect(server.requests.isEmpty)
        }

        @Test
        func successfulFixtureEvidenceIsBoundToItsGmailOrigin() throws {
            let mailbox = ActivationMailbox()

            let validatedURLServer = try FakeGmail(mailbox.response(to:))
            let validatedURL = validatedURLServer.baseURL
            let otherURLServer = try FakeGmail(mailbox.response(to:))
            let otherURL = otherURLServer.baseURL
            let config = try RelayCLI(RelayConfiguration(validatedURL))
            let evidence = try mailboxEvidence(config).path
            try RelayConfiguration(otherURL).write(to: config.config)

            let rejected = try config.run("activate", "--approve", "--fixture-evidence", evidence)
            #expect(rejected.status != 0)
            #expect(rejected.stderr.contains("successful validation for this Gmail fixture and mailbox pair"))
            #expect(otherURLServer.requests.isEmpty)
            try RelayConfiguration(validatedURL).write(to: config.config)
            try #expect(config.success("status").contains("Activation: inactive"))
        }

        @Test
        func scheduledFailureSurvivesStatusUntilTheNextSuccess() throws {
            let mailbox = ActivationMailbox()

            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-06-01T12:00:00Z"
            let config = try RelayCLI(configuration)
            let evidence = try mailboxEvidence(config).path
            try config.success("activate", "--approve", "--fixture-evidence", evidence)
            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "100"])
            try #expect(config.success("sync").contains("Last successful run: 2026-06-01T12:00:00"))

            configuration.fixture?["now"] = "2026-06-01T12:05:00Z"
            try configuration.write(to: config.config)
            mailbox.history[HistoryPage("100")] = GmailResponse(503, ["error": "private mailbox details"])
            try #expect(config.run("sync").status != 0)
            var status = try config.success("status")
            #expect(status.contains("Health: Failed"))
            #expect(status.contains("Scheduled sync failure: Primary mailbox Gmail request returned HTTP 503."))
            #expect(status.contains("Last successful run: 2026-06-01T12:00:00"))
            #expect(!status.contains("private mailbox details"))

            mailbox.history[HistoryPage("100")] = GmailResponse(200, ["historyId": "100"])
            status = try config.success("sync")
            #expect(status.contains("Health: Ready"))
            #expect(status.contains("Last successful run: 2026-06-01T12:05:00"))
            try #expect(!config.success("status").contains("Scheduled sync failure:"))
        }

        @Test
        func scheduledSyncDefersIntentWhenPrimaryChangesDuringPairLookup() throws {
            final class ConcurrentChange: ActivationMailbox {
                var change: String?

                override func respond(_ request: GmailRequest) -> GmailResponse {
                    if let change, request.path == messagesPath, request.token == secondaryToken {
                        self.change = nil
                        currentHistoryID = "110"
                        var record: JSONObject = ["id": "110"]
                        if change == "duplicate" {
                            primary["p-duplicate"] = message("p-duplicate", "<existing@example.test>", "TRASH")
                            record["messagesAdded"] = [["message": ["id": "p-duplicate"]]]
                        } else {
                            record["labelsAdded"] = [label("p-existing", "UNREAD")]
                        }
                        history[HistoryPage("105")] = GmailResponse(200, ["historyId": "110", "history": [record]])
                    }
                    return super.respond(request)
                }
            }

            for change in ["duplicate", "superseding"] {
                let mailbox = ConcurrentChange()

                let server = try FakeGmail(mailbox.response(to:))
                let config = try RelayCLI(RelayConfiguration(server.baseURL))
                let evidence = try mailboxEvidence(config).path
                try config.success("activate", "--approve", "--fixture-evidence", evidence)
                mailbox.history[HistoryPage("100")] = GmailResponse(
                    200,
                    [
                        "historyId": "105",
                        "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]
                    ]
                )
                mailbox.change = change
                let deferred = try config.run("sync")
                #expect(deferred.status != 0)
                #expect(deferred.stderr.contains("Primary mailbox history advanced"))
                var status = try config.success("status")
                #expect(status.contains("Scheduled sync failure: Primary mailbox history advanced"))
                #expect(status.contains("Checkpoint: 105"))
                #expect(status.contains("Pending updates: 1"))
                #expect(status.contains("Last successful run: none"))
                #expect(server.requests.allSatisfy { request in request.method == "GET" })

                status = try config.success("sync")
                #expect(status.contains("Checkpoint: 110"))
                #expect(status.contains("Pending updates: 0"))
                #expect(status.contains("Health: Ready"))
                let writes = try gmailWrites(server.requests)
                if change == "duplicate" {
                    #expect(status.contains("Skipped updates: 1"))
                    #expect(writes.isEmpty)
                } else {
                    #expect(writes == [["addLabelIds": ["UNREAD"]]])
                }
            }
        }

        @Test
        func scheduledSyncWaitsForApprovedGapRecovery() throws {
            let mailbox = ActivationMailbox()

            let server = try FakeGmail(mailbox.response(to:))
            let config = try RelayCLI(RelayConfiguration(server.baseURL))
            let evidence = try mailboxEvidence(config).path
            try #expect(config.success("sync").contains("Activation: inactive"))
            try #expect(config.success("status").contains("Pending updates: 0"))
            let activation = ["activate", "--approve", "--fixture-evidence", evidence]
            try config.success(activation)

            mailbox.searches["existing@example.test"] = nil
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #expect(config.success("sync").contains("Pending updates: 1"))
            mailbox.history[HistoryPage("105")] = GmailResponse(503)
            try #expect(config.run("sync").status != 0)
            try #expect(config.success("status").contains("Health: Failed"))
            mailbox.history[HistoryPage("105")] = GmailResponse(404)
            try #expect(config.run("sync").stderr.contains("History gap"))
            var status = try config.success("status")
            #expect(status.contains("Health: History gap"))
            #expect(status.contains("Scheduled sync failure: Primary mailbox Gmail request returned HTTP 503."))

            mailbox.searches["existing@example.test"] = [["s-read"]]
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "120"])
            mailbox.currentHistoryID = "120"
            try Data("damaged inventory".utf8).write(to: config.state.appendingPathExtension("primary.inventory"))
            server.clearRequests()
            _ = try mailboxEvidence(config)
            #expect(server.requests.filter { $0.path == messagesPath }.map(\.token) == [primaryToken])
            try #expect(config.success("status") == status)
            try #expect(config.success("sync").contains("Health: History gap"))
            try #expect(config.run(activation).status != 0)
            try #expect(config.success("recovery-report").contains("Pending updates to retire: 1"))
            try #expect(config.run("recover").status != 0)
            try #expect(config.success("recover", "--approve").contains("Retired Pending updates: 1"))
            mailbox.history[HistoryPage("120")] = GmailResponse(
                200,
                ["historyId": "124", "history": [["id": "124", "labelsAdded": [label("p-unread", "UNREAD")]]]]
            )
            #expect(server.requests.allSatisfy { request in request.method == "GET" })
            status = try config.success("sync")
            #expect(status.contains("Activation: active"))
            #expect(status.contains("Checkpoint: 124"))
            #expect(status.contains("Pending updates: 0"))
            #expect(!status.contains("Scheduled sync failure:"))
            #expect(
                server.requests.filter { request in request.method == "POST" }.map { request in request.path } == [
                    "\(messagesPath)/s-unread/modify"
                ]
            )
        }

        @Test
        func linkedStateCannotRedirectStatusOrSyncToAnotherStore() throws {
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let original = try RelayCLI(RelayConfiguration(server.baseURL))
            let other = try RelayCLI(RelayConfiguration(server.baseURL))
            let before = try original.success("poll")
            try FileManager.default.createSymbolicLink(at: other.state, withDestinationURL: original.state)
            try #expect(other.run("status").status != 0)
            try #expect(other.run("sync").status != 0)
            try #expect(original.success("status") == before)
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["MBRELAY_PRODUCTION_BIN"] != nil))
        func productionRejectsDevelopmentApprovalAndState() throws {
            let binary = try #require(ProcessInfo.processInfo.environment["MBRELAY_PRODUCTION_BIN"])
            let mailbox = ActivationMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            let development = try RelayCLI(RelayConfiguration(server.baseURL))
            let production = try RelayCLI(RelayConfiguration(server.baseURL))
            func runProduction(_ relay: RelayCLI, _ arguments: [String]) throws -> CLIResult {
                try RelayProcess(["--config", relay.config.path] + arguments,
                                 executable: URL(fileURLWithPath: binary)).wait()
            }
            let oldLog = development.scratch.file("Logs-development/validation.2001-01-01.err")
            try FileManager.default.createDirectory(at: oldLog.deletingLastPathComponent(), withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try Data("development".utf8).write(to: oldLog)
            _ = try runProduction(development, ["sync"]).successful()
            try #expect(String(contentsOf: oldLog, encoding: .utf8) == "development")
            let evidence = try mailboxEvidence(development)
            #expect(!FileManager.default.fileExists(atPath: oldLog.path))
            let activate = ["activate", "--approve", "--fixture-evidence", evidence.path]
            try development.success(activate)
            let before = try development.success("status")
            #expect(before.contains("Environment: development"))
            try #expect(runProduction(production, activate).status != 0)
            try #expect(runProduction(development, ["status"]).status != 0)
            try #expect(runProduction(production, ["poll"]).successful().contains("Checkpoint: 100"))
            let status = try runProduction(production, ["sync"]).successful()
            #expect(status.contains("Environment: production"))
            #expect(status.contains("Activation: inactive"))
            try #expect(development.success("status") == before)
        }

        private func writePlan(to plan: URL) throws {
            try writeValidationPlan(
                to: plan,
                start: "90",
                identities: [
                    "forwarded": "forwarded",
                    "directWithoutFilter": "directWithoutFilter",
                    "directWithFilter": "directWithFilter"
                ]
            )
        }

        private func mailboxEvidence(_ relay: RelayCLI) throws -> URL {
            let plan = relay.scratch.file("plan.json")
            try writePlan(to: plan)
            let evidence = relay.scratch.file("mailboxes.json")
            let output = try relay.success("validate-mailboxes", plan.path)
            let report = try ValidationReport.decode(output)
            #expect(report.preview.primaryReadSecondaryUnread == 1)
            try Data(output.utf8).write(to: evidence)
            return evidence
        }
    }
}

private class CountedMailbox: ActivationMailbox {
    var excludesSpamTrash = false

    override func respond(_ request: GmailRequest) -> GmailResponse {
        let messages = request.token == primaryToken ? primary : secondary
        let total = messages.values.filter { !excludesSpamTrash || Set($0.labels).isDisjoint(with: ["SPAM", "TRASH"]) }.count
        if request.path == messagesPath, request.query["includeSpamTrash"] == ["true"],
           let label = request.query["labelIds"]?.first, ["SPAM", "TRASH"].contains(label) {
            let ids = messages.values.filter { $0.labels.contains(label) }.map { ["id": $0.id] }
            return GmailResponse(200, ["messages": ids, "resultSizeEstimate": ids.count])
        }
        if request.token == primaryToken, request.path == profilePath {
            return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": currentHistoryID, "messagesTotal": total])
        }
        if request.token == secondaryToken, request.path == profilePath {
            return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "50", "messagesTotal": total])
        }
        return super.respond(request)
    }
}

class ActivationMailbox: ApplyMailbox {
    var inventoryAvailable = true

    override init() {
        super.init()
        primary["p-existing"]?.labels = []
        for delivery in ["forwarded", "directWithoutFilter", "directWithFilter"] {
            let identity = "<\(delivery)@example.test>"
            let primaryID = "p-\(delivery)"
            let secondaryID = "s-\(delivery)"
            primary[primaryID] = message(primaryID, identity)
            secondary[secondaryID] = message(secondaryID, identity)
            primaryPages[0].append(primaryID)
            searches["\(delivery)@example.test"] = [[secondaryID]]
        }
        secondaryPages = [secondary.keys.sorted()]
        history[HistoryPage("100")] = GmailResponse(200, ["historyId": "100"])
        history[HistoryPage("90")] = GmailResponse(
            200,
            [
                "historyId": "100",
                "history": [
                    ["id": "91", "labelsRemoved": [label("p-forwarded", "UNREAD")]],
                    ["id": "95", "labelsAdded": [label("p-forwarded", "UNREAD")]]
                ]
            ]
        )
    }

    override func respond(_ request: GmailRequest) -> GmailResponse {
        if request.token == "renewed" {
            return respond(GmailRequest(request.method, request.target, "Bearer \(primaryToken)", body: request.body))
        }
        if !inventoryAvailable, request.path == messagesPath, request.token == primaryToken {
            return GmailResponse(503)
        }
        return super.respond(request)
    }
}

#if DEBUG && !MBRELAY_CONFIGURED
func refreshResponse(_ request: GmailRequest, failure: (String) -> GmailResponse?) -> GmailResponse {
    let body = String(decoding: request.body, as: UTF8.self).split(separator: "&")
    guard request.method == "POST", body.contains("grant_type=refresh_token"),
          let role = ["primary", "secondary"].first(where: { body.contains("refresh_token=fixture-refresh-\($0)") })
    else { return GmailResponse(400) }
    return failure(role) ?? GmailResponse(200, [
        "access_token": role == "primary" ? primaryToken : secondaryToken,
        "token_type": "Bearer", "scope": scopePrefix + (role == "primary" ? "gmail.metadata" : "gmail.modify")
    ])
}
#endif
