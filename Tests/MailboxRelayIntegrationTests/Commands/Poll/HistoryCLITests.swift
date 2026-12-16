// HistoryCLITests.swift

import Foundation
import Testing

extension CLIIntegrationTests {
    struct HistoryCLITests {
        @Test(arguments: ["absent", "listed", "moving", "incomplete", "trash", "extra"])
        func missingDeliveryRequiresStableCompleteInventory(scenario: String) throws {
            final class VanishedDelivery: HistoryMailbox {
                var fault = ""
                override func respond(_ request: GmailRequest) -> GmailResponse {
                    if request.path == profilePath, request.token == primaryToken {
                        let total = fault == "incomplete" ? 3 : 1
                        return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": currentHistoryID, "messagesTotal": total])
                    }
                    if request.path == messagesPath, let label = request.query["labelIds"]?.first {
                        if fault == "moving" { currentHistoryID = "106" }
                        let ids = label == "TRASH" ? [fault == "trash" ? "gone" : "new"] : []
                        return GmailResponse(200, ["messages": ids.map { ["id": $0] }])
                    }
                    return super.respond(request)
                }
            }
            let mailbox = VanishedDelivery()
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("poll")
            let original = try relay.success("status")
            mailbox.fault = scenario
            mailbox.currentHistoryID = "105"
            mailbox.primary["new"] = message("new", "<new@example.test>", "TRASH")
            mailbox.primaryPages = [["p-existing"], ["new"]]
            if scenario == "listed" { mailbox.primaryPages[1].append("gone") }
            if scenario == "extra" { mailbox.primaryPages[1].append("unknown") }
            mailbox.history[HistoryPage("100")] = GmailResponse(200, [
                "historyId": "105", "history": [
                    ["id": "101", "messagesAdded": [["message": ["id": "gone"]], ["message": ["id": "new"]]]],
                    ["id": "105", "labelsRemoved": [label("p-existing", "UNREAD"), label("gone", "UNREAD")]]
                ]
            ])
            if scenario != "absent" {
                try #expect(relay.run("poll").status != 0)
                try #expect(relay.success("status") == original)
                mailbox.fault = ""
                mailbox.currentHistoryID = "105"
                mailbox.primaryPages = [["p-existing"], ["new"]]
            }
            let result = try relay.success("poll")
            #expect(result.contains("Checkpoint: 105"))
            #expect(result.contains("Pending updates: 1"))
            #expect(result.contains("p-existing\tread"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func firstPollRecordsCheckpointBeforeInventoryWithoutQueuingSnapshot() throws {
            final class ConcurrentDelivery: HistoryMailbox {
                override func respond(_ request: GmailRequest) -> GmailResponse {
                    if request.path == messagesPath {
                        currentHistoryID = "104"
                        primary["p-delivered"] = message("p-delivered", "<delivered@example.test>", "UNREAD")
                        primaryPages = [["p-existing", "p-delivered"]]
                    }
                    return super.respond(request)
                }
            }

            let mailbox = ConcurrentDelivery()
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "104",
                    "history": [
                        [
                            "id": "102", "messagesAdded": [["message": ["id": "p-delivered"]]],
                            "labelsAdded": [label("p-delivered", "UNREAD")]
                        ], ["id": "104", "labelsRemoved": [label("p-existing", "UNREAD")]]
                    ]
                ]
            )
            let server = try FakeGmail(mailbox.response(to:))
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try #expect(relay.success("status").contains("Last successful run: none"))
            #expect(server.requests.isEmpty)
            try relay.success("poll")
            var status = try relay.success("status")
            #expect(status.contains("Checkpoint: 100"))
            #expect(status.contains("Pending updates: 0"))
            #expect(
                status.range(of: "Last successful run: \\d{4}-\\d\\d-\\d\\dT", options: .regularExpression) != nil
            )
            let paths = server.requests.map { request in request.path }
            let profile = try #require(paths.firstIndex(of: profilePath))
            let inventory = try #require(paths.firstIndex(of: messagesPath))
            #expect(profile < inventory)
            #expect(!paths.contains(historyPath))

            status = try relay.success("poll")
            #expect(status.contains("Checkpoint: 104"))
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("p-existing\tread"))
            #expect(!status.contains("p-delivered"))
        }

        @Test
        func failedPagePreservesProgressThenRetryQueuesLatestTypedChanges() throws {
            let mailbox = HistoryMailbox()
            mailbox.primaryPages = [["p-existing", "p-unread"]]
            mailbox.primary["p-unread"] = message("p-unread", "<mark-unread@example.test>")
            let server = try FakeGmail(mailbox.response(to:))
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("poll")
            let initialStatus = try relay.success("status")
            // These metadata snapshots conflict with the target states in history.
            mailbox.primary["p-new"] = message("p-new", "<new@example.test>", "UNREAD")
            mailbox.currentHistoryID = "110"
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "109", "nextPageToken": "second",
                    "history": [
                        [
                            "id": "101", "messagesAdded": [["message": ["id": "p-new"]]],
                            "labelsAdded": [label("p-new", "UNREAD"), label("p-unread", "UNREAD")]
                        ], ["id": "102", "labelsAdded": [label("p-existing", "UNREAD")]]
                    ]
                ]
            )
            mailbox.history[HistoryPage("100", "second")] = GmailResponse(503)
            let failed = try relay.run("poll")
            #expect(failed.status != 0)
            #expect(failed.stderr.contains("HTTP 503"))
            try #expect(relay.success("status") == initialStatus)

            mailbox.history[HistoryPage("100", "second")] = GmailResponse(
                200,
                [
                    "historyId": "110",
                    "history": [
                        ["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]],
                        [
                            "id": "109", "messages": [["id": "p-existing", "labelIds": ["UNREAD"]]],
                            "labelsAdded": [label("p-existing", "STARRED")]
                        ]
                    ]
                ]
            )
            try relay.success("poll")
            var status = try relay.success("status")
            #expect(status.contains("Checkpoint: 110"))
            #expect(status.contains("Pending updates: 2"))
            #expect(status.contains("p-existing\tread"))
            #expect(status.contains("p-unread\tunread"))
            #expect(!status.contains("p-new"))

            mailbox.history[HistoryPage("110")] = GmailResponse(
                200,
                [
                    "historyId": "114",
                    "history": [
                        ["id": "111", "labelsRemoved": [label("p-new", "UNREAD")]],
                        ["id": "113", "labelsRemoved": [label("p-unread", "UNREAD")]]
                    ]
                ]
            )
            try relay.success("poll")
            status = try relay.success("status")
            #expect(status.contains("Checkpoint: 114"))
            #expect(status.contains("Pending updates: 3"))
            #expect(status.contains("p-new\tread"))
            #expect(status.contains("p-unread\tread"))
            #expect(!status.contains("p-unread\tunread"))

            let historyQueries = server.requests.filter { request in request.path == historyPath }.map { request in
                request.query
            }
            let pages = try historyQueries.map {
                try HistoryPage(#require($0["startHistoryId"]?.first), $0["pageToken"]?.first)
            }
            #expect(
                pages == [
                    HistoryPage("100"), HistoryPage("100", "second"), HistoryPage("100"),
                    HistoryPage("100", "second"), HistoryPage("110")
                ]
            )
        }

        @Test
        func deletionRetiresPendingChangeAndRemovesMessageFromIndex() throws {
            let mailbox = HistoryMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "104", "history": [["id": "104", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try #expect(relay.success("poll").contains("Pending updates: 1"))
            mailbox.primary["p-existing"] = nil
            mailbox.history[HistoryPage("104")] = GmailResponse(
                200,
                [
                    "historyId": "115",
                    "history": [
                        ["id": "112", "messagesDeleted": [["message": ["id": "p-existing"]]]],
                        ["id": "115", "labelsAdded": [label("p-existing", "UNREAD")]]
                    ]
                ]
            )
            let status = try relay.success("poll")
            #expect(status.contains("Checkpoint: 115"))
            #expect(status.contains("Pending updates: 0"))
            #expect(!status.contains("p-existing"))
        }

        @Test
        func expiredCheckpointLatchesGapWithPendingUpdates() throws {
            let mailbox = HistoryMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                ["historyId": "107", "history": [["id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]]]]
            )
            try relay.success("poll")
            let beforeGap = try relay.success("status")
            mailbox.history[HistoryPage("107")] = GmailResponse(404)

            let failed = try relay.run("poll")
            #expect(failed.status != 0)
            #expect(failed.stderr.contains("History gap"))
            let status = try relay.success("status")
            #expect(status.contains("Health: History gap"))
            #expect(status.contains("Checkpoint: 107"))
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("p-existing\tread"))
            let lastRun = try #require(
                beforeGap.components(separatedBy: "\n").first { line in line.hasPrefix("Last successful run:") }
            )
            #expect(status.contains(lastRun))

            server.clearRequests()
            mailbox.history[HistoryPage("107")] = GmailResponse(200, ["historyId": "120"])
            let stillPaused = try relay.run("poll")
            #expect(stillPaused.status != 0)
            #expect(stillPaused.stderr.contains("History gap"))
            try #expect(relay.success("status") == status)
            #expect(server.requests.isEmpty)
        }

        @Test
        func secondProcessWaitsAndReplaysAfterInterruptedPoll() throws {
            let waitingOnPage = TestSignal()
            let competingRequest = TestSignal()
            let releaseFirstResponse = TestSignal()
            let mailbox = HistoryMailbox()
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "108",
                    "nextPageToken": "blocked",
                    "history": [["id": "102", "labelsRemoved": [label("p-existing", "UNREAD")]]]
                ]
            )
            mailbox.history[HistoryPage("100", "blocked")] = GmailResponse(200, ["historyId": "110"])
            let server = try FakeGmail { request in
                if request.path == historyPath {
                    let token = request.query["pageToken"]?.first
                    if token == nil, waitingOnPage.isSet { competingRequest.signal() }
                    if token == "blocked", !waitingOnPage.isSet {
                        waitingOnPage.signal()
                        releaseFirstResponse.wait(10)
                    }
                }
                return mailbox.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            try relay.success("poll")
            let initialStatus = try relay.success("status")

            let first = try relay.start(["poll"])
            defer {
                first.stop()
                releaseFirstResponse.signal()
            }
            try #require(waitingOnPage.wait(5), "First poll never reached the second history page")
            let second = try relay.start(["poll"])
            defer { second.stop() }
            #expect(!competingRequest.wait(0.5), "The second process bypassed the active poll")
            try #expect(relay.success("status") == initialStatus)

            first.stop()
            releaseFirstResponse.signal()
            _ = try second.wait(seconds: 5).successful()

            let status = try relay.success("status")
            #expect(status.contains("Checkpoint: 110"))
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("p-existing\tread"))
            #expect(competingRequest.isSet)
            #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty })
        }

        @Test
        func statePathRejectsAccountOrEnvironmentChanges() throws {
            let mailbox = HistoryMailbox()
            let server = try FakeGmail(mailbox.response(to:))
            var configuration = RelayConfiguration(server.baseURL)
            configuration.statePath = "shared.sqlite3"
            let relay = try RelayCLI(configuration)
            try relay.success("poll")
            #expect(FileManager.default.fileExists(atPath: relay.scratch.file("shared.sqlite3").path))
            server.clearRequests()

            var differentMailbox = configuration
            differentMailbox.secondaryMailbox = "different@example.test"
            var live = configuration
            live.fixture = nil
            var differentOrigin = configuration
            differentOrigin.fixture?["baseURL"] = "http://127.0.0.1:1"
            for changed in [differentMailbox, live, differentOrigin] {
                try changed.write(to: relay.config)
                for command in ["status", "poll"] {
                    let result = try relay.run(command)
                    #expect(result.status != 0)
                    #expect(result.stderr.contains(changed.fixture == nil ? "installed Homebrew configuration" : "different mailbox pair or Gmail environment"))
                }
                #expect(server.requests.isEmpty)
            }
        }

    }
}
