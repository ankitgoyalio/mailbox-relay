// PreviewCLITests.swift

import Foundation
import Testing

extension CLIIntegrationTests {
    struct PreviewCLITests {
        @Test
        func reportsBothReadStatusMismatchDirectionsIncludingArchivedMessages() throws {
            let mailboxes = Mailboxes(
                primary: [
                    message("p-read", "<read+1=test@example.test>"),
                    message("p-unread", "<unread@example.test>", "UNREAD", "INBOX"),
                    message("p-agree", "<agree@example.test>", "UNREAD")
                ],
                secondary: [
                    message("s-unread", "<read+1=test@example.test>", "UNREAD", headerName: "message-id"),
                    message("s-read", "<unread@example.test>"),
                    message("s-agree", "<agree@example.test>", "UNREAD")
                ],
                primaryPages: [["p-read", "p-unread", "p-agree"]],
                searches: ["unread@example.test": [["s-read"]], "agree@example.test": [["s-agree"]]],
                secondaryPages: [["s-unread", "s-read", "s-agree"]]
            )

            let (result, _) = try preview(mailboxes)

            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stdout.contains("Primary read, Secondary unread (1)"))
            #expect(result.stdout.contains("p-read\ts-unread"))
            #expect(result.stdout.contains("Primary unread, Secondary read (1)"))
            #expect(result.stdout.contains("p-unread\ts-read"))
            #expect(!result.stdout.contains("p-agree"))
            #expect(!result.stdout.contains("@example.test"))
        }

        @Test
        func checksAllPagesAndCountsDuplicatesInSpamAndTrash() throws {
            let mailboxes = Mailboxes(
                primary: [
                    message("p-primary-duplicate", "<duplicate@example.test>"),
                    message("p-trash-duplicate", " (copy) <duplicate@example.test> ", "TRASH"),
                    message("p-secondary-duplicate", "<secondary-duplicate@example.test>"),
                    message("p-unique", "<unique@example.test>"), message("p-spam", "<spam@example.test>", "SPAM"),
                    message("p-excluded-match", "<excluded-match@example.test>")
                ],
                secondary: [
                    message("s-duplicate", "<duplicate@example.test>", "UNREAD"),
                    message("s-live", "<secondary-duplicate@example.test>", "UNREAD"),
                    message("s-spam-duplicate", "<secondary-duplicate@example.test>", "SPAM"),
                    message("s-case-difference", "<Unique@example.test>", "UNREAD"),
                    message("s-unique", "<unique@example.test>", "UNREAD"),
                    message("s-trash", "<excluded-match@example.test>", "TRASH", "UNREAD")
                ],
                primaryPages: [
                    ["p-primary-duplicate", "p-secondary-duplicate", "p-unique"],
                    ["p-trash-duplicate", "p-spam", "p-excluded-match"]
                ],
                searches: [
                    "duplicate@example.test": [["s-duplicate"]],
                    "secondary-duplicate@example.test": [["s-live"], ["s-spam-duplicate"]],
                    "unique@example.test": [["s-case-difference"], ["s-unique"]],
                    "excluded-match@example.test": [["s-trash"]]
                ]
            )

            let (result, requests) = try preview(mailboxes)

            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stdout.contains("Primary read, Secondary unread (1)"))
            #expect(result.stdout.contains("p-unique\ts-unique"))
            #expect(result.stdout.contains("Primary messages with an ambiguous Primary identity: 1"))
            #expect(result.stdout.contains("Primary messages with an ambiguous Secondary identity: 1"))
            #expect(result.stdout.contains("Primary messages excluded for Spam or Trash: 2"))
            #expect(result.stdout.contains("Exact Secondary matches excluded for Spam or Trash: 1"))
            #expect(!result.stdout.contains("s-duplicate"))
            #expect(!result.stdout.contains("s-live"))
            #expect(!result.stdout.contains("s-trash"))
            let secondarySearches = requests.filter { request in request.authorization == "Bearer \(secondaryToken)"
            }.map { request in (request.query["q"] ?? []) }
            #expect(!secondarySearches.contains(["rfc822msgid:<duplicate@example.test>"]))
        }

        @Test(arguments: ["primary", "secondary", "search"], ["repeat", "empty"])
        func incompletePageCannotEstablishUniquePreview(source: String, fault: String) throws {
            let identity = source == "secondary" ? "<read+copy@example.test>" : "<read@example.test>"
            func pages(_ id: String, for path: String) -> [[String]] {
                guard path == source else { return [[id]] }
                return [[id], fault == "repeat" ? [id] : []]
            }
            let mailboxes = Mailboxes(
                primary: [message("p-read", identity)],
                secondary: [message("s-unread", identity, "UNREAD")],
                primaryPages: pages("p-read", for: "primary"),
                searches: ["read@example.test": pages("s-unread", for: "search")],
                secondaryPages: pages("s-unread", for: "secondary")
            )
            let (result, _) = try preview(mailboxes)
            #expect(result.status != 0)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains(source == "primary" ? "Primary mailbox" : "Secondary mailbox"))
        }

        @Test
        func summarizesMissingAndUnusableIdsAndSearchResultsWithoutExactHeaders() throws {
            let malformed = message("p-malformed", "<two words@example.test>")
            var repeated = message("p-repeated", "<one@example.test>")
            repeated.headers.append(["name": "Message-Id", "value": "<two@example.test>"])
            let mailboxes = Mailboxes(
                primary: [
                    message("p-missing", nil), malformed, repeated,
                    message("p-none", "<no-candidate@example.test>"),
                    message("p-no-exact", "<no-exact@example.test>")
                ],
                secondary: [
                    message("s-missing", nil, "UNREAD"),
                    message("s-other", "<somewhere-else@example.test>", "UNREAD")
                ],
                primaryPages: [["p-missing", "p-malformed", "p-repeated", "p-none", "p-no-exact"]],
                searches: ["no-exact@example.test": [["s-missing"], ["s-other"]]]
            )

            let (result, requests) = try preview(mailboxes)

            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stdout.contains("Primary messages missing a Message-ID header: 1"))
            #expect(result.stdout.contains("Primary messages with an unusable Message-ID: 2"))
            #expect(result.stdout.contains("Primary messages without an exact Secondary match: 2"))
            #expect(result.stdout.contains("Primary read, Secondary unread (0)"))
            #expect(result.stdout.contains("Primary unread, Secondary read (0)"))
            #expect(!(requests.contains { request in request.target.contains("two%20words") }))
        }

        @Test
        func matchesModernMessageIdsThatRequireMetadataInventory() throws {
            let mailboxes = Mailboxes(
                primary: [
                    message("p-atom", "<part|other{tag}@example.test>"),
                    message("p-literal", "(source) <local@[x>@y:123]>"),
                    message("p-invalid", "<local@[folded literal]>")
                ],
                secondary: [
                    message("s-near", "<local@[X>@y:123]>", "UNREAD"),
                    message("s-literal", "<local@[x>@y:123]>", "UNREAD"),
                    message("s-atom", "<part|other{tag}@example.test>", "UNREAD"),
                    message("s-invalid", "<local@[folded literal]>", "UNREAD")
                ],
                primaryPages: [["p-atom", "p-literal", "p-invalid"]],
                searches: [:],
                secondaryPages: [["s-near", "s-invalid"], ["s-literal", "s-atom"]]
            )

            let (result, requests) = try preview(mailboxes)

            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stdout.contains("Primary read, Secondary unread (2)"))
            #expect(result.stdout.contains("p-atom\ts-atom"))
            #expect(result.stdout.contains("p-literal\ts-literal"))
            #expect(result.stdout.contains("Primary messages with an unusable Message-ID: 1"))
            let secondaryLists = requests.filter { request in
                request.authorization == "Bearer \(secondaryToken)" && request.path == messagesPath
            }.map { request in request.query }
            #expect(secondaryLists.count == 2)
            #expect(secondaryLists.allSatisfy { query in query["q"] == nil })
        }

        @Test(arguments: ["<read@example.test>", "<read+copy@example.test>"])
        func unresolvedSecondaryCandidatePreventsMismatchPreview(identity: String) throws {
            let mailboxes = Mailboxes(
                primary: [message("p-read", identity)],
                secondary: [message("s-unread", identity, "UNREAD")],
                primaryPages: [["p-read"]],
                searches: ["read@example.test": [["s-unread"], ["unavailable"]]],
                secondaryPages: [["s-unread"], ["unavailable"]]
            )
            let (result, _) = try preview(mailboxes)
            #expect(result.status != 0)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains("Secondary mailbox"))
        }

        @Test
        func failsInsteadOfReportingAMissingMatchWhenSearchIsUnavailable() throws {
            final class FailedSearch: Mailboxes {
                override func respond(_ request: GmailRequest) -> GmailResponse {
                    if request.token == secondaryToken, request.query["q"] != nil {
                        return GmailResponse(503, ["error": "fixture authentication detail"])
                    }
                    return super.respond(request)
                }
            }

            let mailboxes = FailedSearch(
                primary: [message("p-read", "<read@example.test>")],
                secondary: [],
                primaryPages: [["p-read"]],
                searches: [:]
            )

            let (result, _) = try preview(mailboxes)

            #expect(result.status != 0)
            #expect(result.stdout == "")
            #expect(result.stderr.contains("Secondary mailbox Gmail request returned HTTP 503"))
            #expect(!result.stderr.contains("fixture authentication detail"))
        }

        private func preview(_ mailboxes: Mailboxes) throws -> (CLIResult, [GmailRequest]) {
            let server = try FakeGmail(mailboxes.response(to:))
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let result = try relay.run("preview")
            try #expect(relay.scratch.contents() == ["relay.json"])
            let requests = server.requests
            #expect(requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty })
            return (result, requests)
        }
    }
}
