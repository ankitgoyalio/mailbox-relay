// ApplyCLITests.swift

import Foundation
import Testing

extension CLIIntegrationTests {
    struct ApplyCLITests {
        @Test
        func appliesLatestChangesToIndividualSecondaryMessages() throws {
            let mailbox = ApplyMailbox()

            let server = try FakeGmail(mailbox.response(to:))
            let config = try RelayCLI(RelayConfiguration(server.baseURL))
            try #expect(config.success("apply").contains("Pending updates: 0"))
            #expect(!(server.requests.contains { request in request.method == "POST" }))

            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "105",
                    "history": [
                        ["id": "101", "labelsAdded": [label("p-existing", "UNREAD")]],
                        [
                            "id": "105", "labelsRemoved": [label("p-existing", "UNREAD")],
                            "labelsAdded": [label("p-unread", "UNREAD")]
                        ]
                    ]
                ]
            )
            try #expect(config.success("apply").contains("Pending updates: 0"))
            try #expect(config.success("status").contains("Checkpoint: 105"))
            let writes = server.requests.filter { request in request.method != "GET" }
            #expect(writes.map(\.method) == ["POST", "POST"])
            #expect(writes.map(\.path) == ["\(messagesPath)/s-read/modify", "\(messagesPath)/s-unread/modify"])
            #expect(writes.map(\.token) == [secondaryToken, secondaryToken])
            try #expect(gmailWrites(writes) == [["removeLabelIds": ["UNREAD"]], ["addLabelIds": ["UNREAD"]]])
            #expect(mailbox.secondary["s-read"]?.labels == ["STARRED"])
            #expect(mailbox.secondary["s-other"]?.labels == ["UNREAD"])

            mailbox.secondary["s-read"]?.labels.append("UNREAD")
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            server.clearRequests()
            try config.success("apply")
            #expect(server.requests.allSatisfy { request in request.method == "GET" })
            #expect(mailbox.secondary["s-read"]?.labels.contains("UNREAD") == true)
        }

        @Test
        func firstLookupAfterInterruptedIntakeGetsAFullHour() throws {
            let mailbox = ApplyMailbox()
            mailbox.searches.removeAll()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-06-01T10:00:00Z"
            let relay = try RelayCLI(configuration)
            try relay.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #require(relay.success("poll").contains("Pending updates: 1"))
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            configuration.fixture?["now"] = "2026-06-01T12:00:00Z"
            try configuration.write(to: relay.config)
            try #expect(relay.success("apply").contains("Retry until 2026-06-01T13:00:00"))
            configuration.fixture?["now"] = "2026-06-01T12:59:59Z"
            try configuration.write(to: relay.config)
            mailbox.searches["existing@example.test"] = [["s-read"]]
            try relay.success("apply")
            try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]]])
        }

        @Test
        func retriesEmptySearchForAnHourAndLaterChangeReopensLookup() throws {
            final class DelayedMailbox: ApplyMailbox {
                var searchFailure = false

                override func respond(_ request: GmailRequest) -> GmailResponse {
                    guard request.path == messagesPath, request.token == secondaryToken else {
                        return super.respond(request)
                    }
                    if searchFailure { return GmailResponse(503) }
                    let response = super.respond(request)
                    if let matches = response.body["messages"] as? [JSONObject], matches.isEmpty {
                        // Gmail can omit the messages field when the search finds no matches.
                        if request.query["fields"]?.first?.split(separator: ",").contains("resultSizeEstimate")
                            == true
                        {
                            return GmailResponse(200, ["resultSizeEstimate": 0])
                        }
                        return GmailResponse(204)
                    }
                    return response
                }
            }

            let mailbox = DelayedMailbox()
            mailbox.searches.removeAll()

            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            let config = try RelayCLI(configuration)

            func setTime(_ timestamp: String) throws {
                configuration.fixture?["now"] = timestamp
                try configuration.write(to: config.config)
            }

            try setTime("2026-06-01T12:00:00Z")
            try config.success("apply")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            var status = try config.success("apply")
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("Unmatched updates: 0"))

            #expect(status.contains("Current queue"))
            #expect(status.contains("Waiting for a Secondary copy: 1"))
            #expect(status.contains("p-existing\tread"))
            #expect(status.contains("Retry until 2026-06-01T13:00:00"))
            try setTime("2026-06-01T12:59:59Z")
            try #expect(config.success("apply").contains("Pending updates: 1"))
            try setTime("2026-06-01T13:00:00Z")
            mailbox.searchFailure = true
            let failed = try config.run("apply")
            #expect(failed.status != 0)
            #expect(failed.stderr.contains("HTTP 503"))
            status = try config.success("status")
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("Unmatched updates: 0"))

            mailbox.searchFailure = false
            mailbox.searches["existing@example.test"] = [["s-read"]]
            try config.success("apply")
            status = try config.success("status")
            #expect(status.contains("Pending updates: 0"))
            #expect(status.contains("Unmatched updates: 1"))
            #expect(server.requests.allSatisfy { request in request.method == "GET" })

            mailbox.searches.removeAll()
            try setTime("2026-06-01T13:05:00Z")
            mailbox.history[HistoryPage("105")] = GmailResponse(
                200,
                ["historyId": "110", "history": [["id": "110", "labelsAdded": [label("p-existing", "UNREAD")]]]]
            )
            mailbox.history[HistoryPage("110")] = GmailResponse(200, ["historyId": "110"])
            try #expect(config.success("apply").contains("Pending updates: 1"))
            mailbox.searches["existing@example.test"] = [["s-read"]]
            try setTime("2026-06-01T13:10:00Z")
            try #expect(config.success("apply").contains("Pending updates: 0"))
            try #expect(gmailWrites(server.requests) == [["addLabelIds": ["UNREAD"]]])
        }

        @Test(arguments: [false, true])
        func skipsRepeatSearchOnlyWhileSecondaryInventoryIsCurrent(atDeadline: Bool) throws {
            final class IndexedMailbox: ApplyMailbox {
                var secondaryHistory = "50"

                override func respond(_ request: GmailRequest) -> GmailResponse {
                    if request.token == secondaryToken, request.path == profilePath {
                        return GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": secondaryHistory])
                    }
                    return super.respond(request)
                }
            }
            let mailbox = IndexedMailbox()
            mailbox.primary["p-unread"] = message("p-unread", "<local@[x>@y:123]>")
            mailbox.secondary["s-unread"] = message("s-unread", "<local@[x>@y:123]>")
            mailbox.secondaryPages = [["s-unread"]]
            mailbox.searches.removeAll()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-06-01T12:00:00Z"
            let config = try RelayCLI(configuration)
            try config.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [["id": "105", "labelsRemoved": [
                    label("p-existing", "UNREAD"), label("p-unread", "UNREAD")
                ]]]
            ])
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            try #require(config.success("apply").contains("Waiting for a Secondary copy: 1"))
            server.clearRequests()
            try #expect(config.success("apply").contains("Waiting for a Secondary copy: 1"))
            #expect(!server.requests.contains { $0.token == secondaryToken && $0.path == messagesPath })
            if atDeadline {
                configuration.fixture?["now"] = "2026-06-01T13:00:00Z"
                try configuration.write(to: config.config)
                try #expect(config.success("apply").contains("Unmatched updates: 1"))
                #expect(server.requests.contains { $0.token == secondaryToken && $0.path == messagesPath })
                #expect(!server.requests.contains { $0.method == "POST" })
                return
            }
            mailbox.secondaryHistory = "51"
            mailbox.searches["existing@example.test"] = [["s-read"]]
            try #expect(config.success("apply").contains("Pending updates: 0"))
            #expect(server.requests.contains { $0.path == "\(messagesPath)/s-read/modify" })
        }

        @Test
        func retriesFailedWriteAfterDelayedMatchCrossesLookupDeadline() throws {
            let mailbox = ApplyMailbox()
            var failed = false
            let server = try FakeGmail { request in
                if request.method == "POST", !failed {
                    failed = true
                    return GmailResponse(503)
                }
                return mailbox.response(to: request)
            }
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-06-01T12:00:00Z"
            let config = try RelayCLI(configuration)
            try config.success("apply")
            mailbox.searches.removeAll()
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            try #require(config.success("apply").contains("Pending updates: 1"))
            mailbox.searches["existing@example.test"] = [["s-read"]]
            configuration.fixture?["now"] = "2026-06-01T12:59:00Z"
            try configuration.write(to: config.config)
            try #require(config.run("apply").stderr.contains("HTTP 503"))
            configuration.fixture?["now"] = "2026-06-01T13:01:00Z"
            try configuration.write(to: config.config)
            let status = try config.success("apply")
            #expect(status.contains("Pending updates: 0"))
            #expect(status.contains("Unmatched updates: 0"))
            #expect(mailbox.secondary["s-read"]?.labels == ["STARRED"])
        }

        @Test(arguments: [true, false])
        func unresolvedSecondaryCandidateDefersPairingUntilNextCompleteLookup(duplicate: Bool) throws {
            let mailbox = ApplyMailbox()
            mailbox.searches["existing@example.test"] = [["s-read"], ["unavailable"]]
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200, ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            let failure = try relay.run("apply")
            #expect(failure.status != 0)
            #expect(server.requests.allSatisfy { $0.method == "GET" })
            let pending = try relay.success("status")
            #expect(pending.contains("Pending updates: 1"))
            #expect(pending.contains("Waiting for a Secondary copy: 0"))

            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            if duplicate {
                mailbox.secondary["unavailable"] = message("unavailable", "<existing@example.test>", "TRASH")
            } else {
                mailbox.searches["existing@example.test"] = [["s-read"]]
            }
            let recovered = try relay.success("apply")
            #expect(recovered.contains("Pending updates: 0"))
            if duplicate {
                #expect(recovered.contains("Ambiguous Secondary match: 1"))
                #expect(server.requests.allSatisfy { $0.method == "GET" })
            } else {
                try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]]])
            }
        }

        @Test
        func transientLookupFailureDoesNotMarkACounterpartMissing() throws {
            let mailbox = ApplyMailbox()
            var searchFailure = true

            func respond(_ request: GmailRequest) -> GmailResponse {
                if searchFailure && request.path == messagesPath
                    && request.authorization == "Bearer \(secondaryToken)"
                {
                    return GmailResponse(503)
                }
                return mailbox.response(to: request)
            }

            let server = try FakeGmail(respond)
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-06-01T12:00:00Z"
            let config = try RelayCLI(configuration)
            try config.success("apply")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #expect(config.run("apply").stderr.contains("HTTP 503"))
            try #expect(config.success("status").contains("Pending updates: 1"))

            searchFailure = false
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            configuration.fixture?["now"] = "2026-06-01T13:05:00Z"
            try configuration.write(to: config.config)
            let status = try config.success("apply")
            #expect(status.contains("Pending updates: 0"))
            #expect(status.contains("Unmatched updates: 0"))
            try #expect(gmailWrites(server.requests) == [["removeLabelIds": ["UNREAD"]]])
        }

        @Test
        func retriesSameLabelStateAfterUnusableSuccessResponse() throws {
            final class InterruptedMailbox: ApplyMailbox {
                var interrupt = true

                override func respond(_ request: GmailRequest) -> GmailResponse {
                    let response = super.respond(request)
                    if request.method == "POST", interrupt {
                        interrupt = false
                        // Gmail accepted the change, but the relay cannot confirm the response.
                        return GmailResponse(200)
                    }
                    return response
                }
            }

            let mailbox = InterruptedMailbox()

            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["now"] = "2026-06-01T12:00:00Z"
            let config = try RelayCLI(configuration)
            let initial = try config.success("apply")
            let lastSuccess = try #require(
                initial.components(separatedBy: "\n").first { line in line.hasPrefix("Last successful run:") }
            )
            configuration.fixture?["now"] = "2026-06-01T12:05:00Z"
            try configuration.write(to: config.config)
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "105",
                    "history": [
                        [
                            "id": "105", "labelsRemoved": [label("p-existing", "UNREAD")],
                            "labelsAdded": [label("p-unread", "UNREAD")]
                        ]
                    ]
                ]
            )
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])

            let failed = try config.run("apply")
            #expect(failed.status != 0)
            #expect(failed.stderr.contains("Invalid Gmail response"))
            var status = try config.success("status")
            #expect(status.contains("Checkpoint: 105"))
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains(lastSuccess))
            #expect(mailbox.secondary["s-read"]?.labels == ["STARRED"])

            status = try config.success("apply")
            #expect(status.contains("Pending updates: 0"))
            #expect(!status.contains(lastSuccess))
            try #expect(
                gmailWrites(server.requests) == [
                    ["removeLabelIds": ["UNREAD"]], ["addLabelIds": ["UNREAD"]], ["removeLabelIds": ["UNREAD"]]
                ]
            )
            #expect(mailbox.secondary["s-read"]?.labels == ["STARRED"])
        }

        @Test
        func skipsUnusableAndNonuniquePairsIncludingSpamAndTrash() throws {
            let mailbox = ApplyMailbox()
            for item in [
                message("p-duplicate", "<existing@example.test>", "TRASH"),
                message("p-unusable", "not-a-message-id"), message("p-spam", "<spam@example.test>", "SPAM"),
                message("p-trash-pair", "<trash-pair@example.test>")
            ] {
                mailbox.primary[item.id] = item
            }
            mailbox.primaryPages = [mailbox.primary.keys.sorted()]
            mailbox.secondary["s-duplicate"] = message("s-duplicate", "<unread@example.test>", "SPAM")
            mailbox.secondary["s-trash"] = message("s-trash", "<trash-pair@example.test>", "TRASH")
            mailbox.searches["unread@example.test"]?.append(["s-duplicate"])
            mailbox.searches["trash-pair@example.test"] = [["s-trash"]]

            let server = try FakeGmail(mailbox.response(to:))
            let config = try RelayCLI(RelayConfiguration(server.baseURL))
            try config.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "105",
                    "history": [
                        [
                            "id": "105",
                            "labelsRemoved": ["p-existing", "p-unread", "p-unusable", "p-spam", "p-trash-pair"].map
                                { item in label(item, "UNREAD") }
                        ]
                    ]
                ]
            )
            try config.success("apply")
            let status = try config.success("status")
            #expect(status.contains("Pending updates: 0"))
            #expect(status.contains("Cumulative outcomes"))
            #expect(status.contains("Skipped updates: 5"))
            #expect(status.contains("Ambiguous Primary match: 1"))
            #expect(status.contains("Ambiguous Secondary match: 1"))
            #expect(status.contains("Unusable Message-ID: 1"))
            #expect(status.contains("Primary in Spam or Trash: 1"))
            #expect(status.contains("Secondary in Spam or Trash: 1"))
            #expect(status.contains("Waiting for a Secondary copy: 0"))
            #expect(status.contains("Unmatched updates: 0"))
            #expect(server.requests.allSatisfy { request in request.method == "GET" })
        }

        @Test
        func historyGapPreservesAlreadyQueuedUpdates() throws {
            let mailbox = ApplyMailbox()

            let server = try FakeGmail(mailbox.response(to:))
            let config = try RelayCLI(RelayConfiguration(server.baseURL))
            try config.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "105", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #expect(config.success("poll").contains("Pending updates: 1"))
            mailbox.history[HistoryPage("105")] = GmailResponse(404)

            let failed = try config.run("apply")
            #expect(failed.status != 0)
            #expect(failed.stderr.contains("History gap"))
            let status = try config.success("status")
            #expect(status.contains("Health: History gap"))
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("p-existing\tread"))
            #expect(server.requests.allSatisfy { request in request.method == "GET" })

            server.clearRequests()
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])
            try #expect(config.run("apply").status != 0)
            try #expect(config.success("status") == status)
            #expect(server.requests.isEmpty)
        }

        @Test
        func applyLockCoversSecondaryModify() throws {
            let modifying = TestSignal()
            let release = TestSignal()
            let competingProfile = TestSignal()
            let mailbox = ApplyMailbox()
            let server = try FakeGmail { request in
                if request.method == "POST" {
                    modifying.signal()
                    release.wait(10)
                } else if request.path == profilePath, modifying.isSet {
                    competingProfile.signal()
                }
                return mailbox.response(to: request)
            }
            let config = try RelayCLI(RelayConfiguration(server.baseURL))
            try config.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "105",
                    "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]
                ]
            )
            mailbox.history[HistoryPage("105")] = GmailResponse(200, ["historyId": "105"])

            let first = try config.start(["apply"])
            defer {
                release.signal()
                first.stop()
            }
            try #require(modifying.wait(5), "First apply never reached modify")
            let second = try config.start(["apply"])
            defer { second.stop() }
            #expect(!competingProfile.wait(0.5), "Second apply bypassed the active lock")
            try #expect(config.success("status").contains("Pending updates: 1"))

            release.signal()
            _ = try second.wait(seconds: 5).successful()
            _ = try first.wait(seconds: 5).successful()
            #expect(competingProfile.isSet)
            #expect(server.requests.filter { $0.method == "POST" }.count == 1)
            try #expect(config.success("status").contains("Pending updates: 0"))
        }

        @Test
        func applyRequiresALoopbackFixture() throws {

            var configuration = RelayConfiguration("https://gmail.googleapis.com")
            let config = try RelayCLI(configuration)
            var result = try config.run("apply")
            #expect(result.status != 0)
            #expect(result.stderr.contains("loopback"))

            configuration.fixture = nil
            try configuration.write(to: config.config)
            result = try config.run("apply")
            #expect(result.status != 0)
            #expect(result.stderr.contains("loopback"))
            try #expect(config.scratch.contents() == ["relay.json"])
        }
    }
}
