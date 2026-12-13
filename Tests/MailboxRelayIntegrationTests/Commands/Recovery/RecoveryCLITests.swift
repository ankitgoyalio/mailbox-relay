// RecoveryCLITests.swift

import Foundation
import Testing

extension CLIIntegrationTests {
    struct RecoveryCLITests {
        @Test
        func recoveryReportShowsPendingRetirementAndMismatchWithoutResuming() throws {
            let (relay, _, server) = try relayWithGap()
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            let before = try relay.success("status")
            #expect(before.contains("Health: History gap"))

            let report = try relay.success("recovery-report")
            #expect(report.contains("Checkpoint: 107"))
            #expect(
                report.range(of: "History gap detected: \\d{4}-\\d\\d-\\d\\dT", options: .regularExpression) != nil
            )
            #expect(report.contains("Pending updates to retire: 1"))
            #expect(
                report.range(of: "p-existing\\tread\\t\\d{4}-\\d\\d-\\d\\dT", options: .regularExpression) != nil
            )
            #expect(report.contains("Primary read, Secondary unread (1)\np-existing\ts-existing"))

            server.clearRequests()
            let paused = try relay.run("poll")
            #expect(paused.status != 0)
            #expect(paused.stderr.contains("History gap"))
            try #expect(relay.success("status") == before)
            #expect(server.requests.isEmpty)
        }

        @Test
        func initialGapExplainsLostChangesAndRetiresStaleIntentWithoutCleanup() throws {
            let (relay, mailbox, server) = try relayWithGap(initial: true)
            let report = try relay.success("recovery-report")
            #expect(report.contains("Primary read-status changes since the checkpoint may be lost"))
            #expect(report.contains("recover --approve"))
            #expect(report.contains("Pending updates to retire: 1"))
            #expect(report.contains("p-existing\tread"))
            #expect(report.contains("Primary read, Secondary unread (1)"))
            try #expect(relay.success("sync").contains("Pending updates: 1"))
            try #expect(relay.success("recover", "--approve").contains("Retired Pending updates: 1"))
            mailbox.history[HistoryPage("200")] = GmailResponse(200, ["historyId": "200"])
            try #expect(relay.success("sync").contains("Activation: inactive"))
            try #expect(relay.success("status").contains("Pending updates: 0"))
            #expect(server.requests.allSatisfy { $0.method == "GET" })
        }

        @Test
        func approvedRecoveryRetiresOldUpdatesAndOnlyQueuesLaterChanges() throws {
            let (relay, mailbox, server) = try relayWithGap()
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            let before = try relay.success("status")
            server.clearRequests()
            let refused = try relay.run("recover")
            #expect(refused.status != 0)
            #expect(refused.stderr.contains("--approve"))
            try #expect(relay.success("status") == before)
            #expect(server.requests.isEmpty)

            // This message arrived during the History gap and must enter the rebuilt index.
            mailbox.primary["p-during-gap"] = message("p-during-gap", "<during-gap@example.test>", "UNREAD")
            mailbox.primaryPages[0].append("p-during-gap")

            let recovered = try relay.success("recover", "--approve")
            #expect(recovered.contains("Retired Pending updates: 1"))
            var status = try relay.success("status")
            #expect(status.contains("Health: Ready"))
            #expect(status.contains("Checkpoint: 200"))
            #expect(status.contains("Pending updates: 0"))

            mailbox.history[HistoryPage("200")] = GmailResponse(
                200,
                [
                    "historyId": "205",
                    "history": [["id": "205", "labelsRemoved": [label("p-during-gap", "UNREAD")]]]
                ]
            )
            status = try relay.success("poll")
            #expect(status.contains("Checkpoint: 205"))
            #expect(status.contains("Pending updates: 1"))
            #expect(status.contains("p-during-gap\tread"))
            #expect(!status.contains("p-existing"))
        }

        @Test
        func failedInventoryLeavesTheGapAndPendingUpdatesIntact() throws {
            final class UnavailableInventory: HistoryMailbox {
                override func respond(_ request: GmailRequest) -> GmailResponse {
                    if currentHistoryID == "200", request.path == messagesPath {
                        return GmailResponse(503)
                    }
                    return super.respond(request)
                }
            }

            let (relay, mailbox, server) = try relayWithGap(UnavailableInventory())
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            let before = try relay.success("status")
            let failed = try relay.run("recover", "--approve")
            #expect(failed.status != 0)
            #expect(failed.stderr.contains("HTTP 503"))
            try #expect(relay.success("status") == before)

            mailbox.currentHistoryID = "201"
            let recovered = try relay.success("recover", "--approve")
            #expect(recovered.contains("Fresh checkpoint: 201"))
            #expect(recovered.contains("Retired Pending updates: 1"))
        }

        @Test
        func pollWaitsForRecoveryThenUsesFreshCheckpoint() throws {
            let inventoryRequested = TestSignal()
            let releaseInventory = TestSignal()

            final class SlowInventory: HistoryMailbox {
                let requested: TestSignal
                let release: TestSignal

                init(requested: TestSignal, release: TestSignal) {
                    self.requested = requested
                    self.release = release
                    super.init()
                }

                override func respond(_ request: GmailRequest) -> GmailResponse {
                    if currentHistoryID == "200", request.path == messagesPath {
                        requested.signal()
                        release.wait(5)
                    }
                    return super.respond(request)
                }
            }

            let (relay, mailbox, server) = try relayWithGap(
                SlowInventory(requested: inventoryRequested, release: releaseInventory)
            )
            defer { #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty }) }
            mailbox.history[HistoryPage("200")] = GmailResponse(200, ["historyId": "205"])
            let recovery = try relay.start(["recover", "--approve"])
            defer {
                releaseInventory.signal()
                recovery.stop()
            }
            try #require(inventoryRequested.wait(5), "Recovery did not reach inventory")
            let count = server.requests.count
            let poll = try relay.start(["poll"])
            defer { poll.stop() }

            #expect(!poll.hasExited(within: 0.5))
            #expect(server.requests.count == count)
            try #expect(relay.success("status").contains("Health: History gap"))

            releaseInventory.signal()
            _ = try recovery.wait(seconds: 5).successful()
            let status = try poll.wait(seconds: 5).successful()
            #expect(status.contains("Checkpoint: 205"))
        }

        private func relayWithGap(
            _ mailbox: HistoryMailbox = HistoryMailbox(), initial: Bool = false
        ) throws -> (RelayCLI, HistoryMailbox, FakeGmail) {
            mailbox.secondary["s-existing"] = message("s-existing", "<existing@example.test>", "UNREAD")
            mailbox.searches["existing@example.test"] = [["s-existing"]]
            let server = try FakeGmail(mailbox.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            if initial { try relay.success("validation-checkpoint") }
            try relay.success("poll")
            mailbox.history[HistoryPage("100")] = GmailResponse(
                200,
                [
                    "historyId": "107",
                    "history": [["id": "107", "labelsRemoved": [label("p-existing", "UNREAD")]]]
                ]
            )
            try relay.success("poll")
            mailbox.history[HistoryPage("107")] = GmailResponse(404)
            let failed = try relay.run("poll")
            #expect(failed.status != 0)
            #expect(failed.stderr.contains("History gap"))
            mailbox.currentHistoryID = "200"
            mailbox.primary["p-existing"]?.labels = []
            return (relay, mailbox, server)
        }
    }
}
