// ValidationCLITests.swift

import Foundation
import Testing

struct ValidationReport: Decodable {
    struct Sample: Decodable, Equatable {
        let outcome: String
        let paired: Bool
        let primaryMatches: Int
        let secondaryMatches: Int
    }

    struct Preview: Decodable {
        let primaryUnreadSecondaryRead: Int
        let primaryReadSecondaryUnread: Int
    }

    let environment: String
    let passed: Bool
    let forwardedTransitions: [String]
    let forwardedExampleChangedMembership: Bool
    let samples: [String: Sample]
    let preview: Preview

    static func decode(_ output: String) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(output.utf8))
    }
}

func writeValidationPlan(to file: URL, start: String, identities: [String: String]) throws {
    try writeJSON(
        [
            "startHistoryId": start,
            "samples": identities.mapValues { identity in
                let header = "<\(identity)@example.test>"
                return ["primaryMessageID": header, "secondaryMessageID": header]
            }
        ],
        to: file
    )
}

extension CLIIntegrationTests {
    struct ValidationCLITests {
        @Test
        func reportsRedactedCountsAndBothHistoryTransitions() throws {
            let result = try validate([event(101, "labelsRemoved"), event(108, "labelsAdded")])
            let report = try ValidationReport.decode(result.successful())
            #expect(report.environment == "fixture")
            #expect(report.passed)
            #expect(report.forwardedTransitions == ["read", "unread"])
            #expect(report.preview.primaryUnreadSecondaryRead == 2)
            #expect(
                report.samples.values.allSatisfy {
                    $0.primaryMatches == 1 && $0.secondaryMatches == 1 && $0.paired
                }
            )
            for secret in ["example.test", "primary-forwarded", "secondary-forwarded", "fixture-token"] {
                #expect(!(result.stdout + result.stderr).contains(secret))
            }
        }

        @Test
        func doesNotPassAmbiguousDeliveryOrTreatInitialLabelsAsATransition() throws {
            var delivery = event(101, "labelsRemoved")
            delivery["messagesAdded"] = [["message": ["id": "primary-forwarded"]]]
            let result = try validate([delivery, event(108, "labelsAdded")], ambiguous: true)

            #expect(result.status != 0)
            let report = try ValidationReport.decode(result.stdout)
            #expect(!report.passed)
            #expect(
                report.samples["directWithoutFilter"]
                    == ValidationReport.Sample(
                        outcome: "ambiguous",
                        paired: false,
                        primaryMatches: 1,
                        secondaryMatches: 2
                    )
            )
            #expect(report.forwardedTransitions == ["unread"])
            #expect(report.forwardedExampleChangedMembership)
        }

        @Test
        func rejectsASecondaryMessageWithADifferentHeader() throws {
            let result = try validate(
                [event(101, "labelsRemoved"), event(108, "labelsAdded")],
                thirdMatch: "<Direct-with-filter@example.test>"
            )

            #expect(result.status != 0)
            let report = try ValidationReport.decode(result.stdout)
            let match = try #require(report.samples["directWithFilter"])
            #expect(match.outcome == "noExactSecondaryMatch")
            #expect(match.secondaryMatches == 0)
        }

        @Test
        func deploymentVerificationRejectsFixturesWithoutNetworkRequests() throws {
            let server = try FakeGmail { _ in GmailResponse(500) }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let result = try relay.run("verify-deployment")
            #expect(result.status != 0)
            #expect(result.stderr.contains("requires live Gmail configuration"))
            #expect(server.requests.isEmpty)
        }

        @Test
        func livePollChecksTheInstalledIdentityBeforeCreatingState() throws {
            var configuration = RelayConfiguration("http://127.0.0.1:8080")
            configuration.fixture = nil
            let relay = try RelayCLI(configuration)

            let result = try relay.run("poll")

            #expect(result.status != 0)
            #expect(result.stderr.contains("installed Homebrew configuration"))
            try #expect(relay.scratch.contents() == ["relay.json"])
        }

        @Test
        func rejectsUninstalledLiveConfigurationBeforeKeychainLookup() throws {
            var configuration = RelayConfiguration("http://127.0.0.1:8080")
            configuration.fixture = nil
            let relay = try RelayCLI(configuration)
            let result = try relay.run("verify-auth")
            #expect(result.status != 0)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains("installed Homebrew configuration"))
        }

        private func validate(
            _ history: [JSONObject],
            ambiguous: Bool = false,
            thirdMatch: String = "<direct-with-filter@example.test>"
        ) throws -> CLIResult {
            let identities = [
                "forwarded": "forwarded",
                "directWithoutFilter": "direct",
                "directWithFilter": "direct-with-filter"
            ]
            let primary = identities.sorted { $0.key < $1.key }.map { delivery, identity in
                message("primary-\(delivery)", "<\(identity)@example.test>", "UNREAD")
            }
            var secondary = [
                message("secondary-forwarded", "<forwarded@example.test>"),
                message("secondary-directWithoutFilter", "<direct@example.test>", "UNREAD"),
                message("secondary-directWithFilter", thirdMatch)
            ]
            if ambiguous {
                secondary.append(message("secondary-duplicate", "<direct@example.test>", "TRASH"))
            }

            let mailboxes = Mailboxes(
                primary: primary,
                secondary: secondary,
                primaryPages: [primary.map(\.id)],
                searches: [:],
                secondaryPages: [secondary.map(\.id)]
            )
            let server = try FakeGmail { request in
                if request.method == "GET", request.path == historyPath {
                    #expect(request.query["startHistoryId"] == ["100"])
                    return GmailResponse(200, ["history": history, "historyId": "108"])
                }
                return mailboxes.response(to: request)
            }
            let relay = try RelayCLI(RelayConfiguration(server.baseURL))
            let samples = relay.scratch.file("samples.json")
            try writeValidationPlan(to: samples, start: "100", identities: identities)
            let result = try relay.run("validate-mailboxes", samples.path)
            let inventories = [
                "relay.json.sqlite3.primary.inventory", "relay.json.sqlite3.primary.inventory.lock",
                "relay.json.sqlite3.secondary.inventory", "relay.json.sqlite3.secondary.inventory.lock"
            ]
            let files = try relay.scratch.contents()
            #expect(files.filter { !inventories.contains($0) } == ["relay.json", "samples.json"])
            for name in files where inventories.contains(name) {
                let attributes = try FileManager.default.attributesOfItem(atPath: relay.scratch.file(name).path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
            }
            #expect(server.requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty && $0.query["q"] == nil })
            return result
        }

        private func event(_ record: Int, _ kind: String) -> JSONObject {
            ["id": String(record), kind: [label("primary-forwarded", "UNREAD")]]
        }
    }
}
