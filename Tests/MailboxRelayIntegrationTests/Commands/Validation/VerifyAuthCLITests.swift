// VerifyAuthCLITests.swift

import Foundation
import Testing

extension CLIIntegrationTests {
    struct VerifyAuthCLITests {
        @Test
        func verifiesBothMailboxesThroughReadOnlyProfileRequests() throws {
            let server = try FakeGmail(profiles)
            let result = try RelayCLI(RelayConfiguration(server.baseURL)).run("verify-auth")

            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stdout.contains(primaryEmail))
            #expect(result.stdout.contains(secondaryEmail))
            #expect(!(result.stdout + result.stderr).contains(primaryToken))
            #expect(!(result.stdout + result.stderr).contains(secondaryToken))
            #expect(
                server.requests == [
                    GmailRequest("GET", profilePath, "Bearer \(primaryToken)"),
                    GmailRequest("GET", profilePath, "Bearer \(secondaryToken)")
                ]
            )
        }

        @Test
        func reportsWhenBothGrantsAreSwapped() throws {
            func swappedProfiles(_ request: GmailRequest) -> GmailResponse {
                let email =
                    ["Bearer \(primaryToken)": secondaryEmail, "Bearer \(secondaryToken)": primaryEmail][
                        request.authorization ?? ""
                    ] ?? ""
                return GmailResponse(200, ["emailAddress": email, "historyId": "42"])
            }

            let server = try FakeGmail(swappedProfiles)
            let result = try RelayCLI(RelayConfiguration(server.baseURL)).run("verify-auth")

            #expect(result.status != 0)
            #expect(result.stdout == "")
            #expect(result.stderr.contains("Both Gmail grants are swapped"))
            #expect(server.requests.map { request in request.method } == ["GET", "GET"])
        }

        @Test
        func reportsTheAccountMismatchWithoutPrintingTheProfileResponse() throws {
            func mismatchedProfile(_ request: GmailRequest) -> GmailResponse {
                if request.authorization == "Bearer \(secondaryToken)" {
                    return GmailResponse(200, ["emailAddress": "another@example.test", "historyId": "50"])
                }
                return profiles(request)
            }

            let server = try FakeGmail(mismatchedProfile)
            let result = try RelayCLI(RelayConfiguration(server.baseURL)).run("verify-auth")

            #expect(result.status != 0)
            #expect(
                result.stderr.contains(
                    "Secondary mailbox grant does not match configured account \(secondaryEmail)"
                )
            )
            #expect(!(result.stdout + result.stderr).contains("another@example.test"))
            #expect(server.requests.map { request in request.method } == ["GET", "GET"])
        }

        @Test
        func requiresBothGrantsBeforeContactingGmail() throws {
            let server = try FakeGmail(profiles)
            var configuration = RelayConfiguration(server.baseURL)
            configuration.fixture?["secondary"] = nil
            let result = try RelayCLI(configuration).run("verify-auth")

            #expect(result.status != 0)
            #expect(result.stderr.contains("Missing grant for the Secondary mailbox"))
            #expect(server.requests.isEmpty)
        }

        @Test
        func requiresTheExactScopeForEachMailbox() throws {
            for (role, mailbox, incorrectScopes, requiredScope) in [
                ("primary", "Primary", ["gmail.metadata", "gmail.modify"], "gmail.metadata"),
                ("secondary", "Secondary", ["gmail.metadata"], "gmail.modify")
            ] {
                let server = try FakeGmail(profiles)
                var configuration = RelayConfiguration(server.baseURL)
                var grant = try #require(configuration.fixture?[role] as? JSONObject)
                grant["scopes"] = incorrectScopes.map { scopePrefix + $0 }
                configuration.fixture?[role] = grant
                let result = try RelayCLI(configuration).run("verify-auth")

                #expect(result.status != 0)
                #expect(
                    result.stderr.contains("\(mailbox) mailbox grant must have exactly the \(requiredScope) scope")
                )
                #expect(server.requests.isEmpty)
            }
        }

        @Test
        func reportsRejectedGrantWithoutEchoingTheHttpResponseBody() throws {
            let server = try FakeGmail({ _ in GmailResponse(401, ["error": primaryToken]) })
            let result = try RelayCLI(RelayConfiguration(server.baseURL)).run("verify-auth")

            #expect(result.status != 0)
            #expect(result.stderr.contains("Gmail rejected the Primary mailbox grant (HTTP 401)"))
            #expect(!(result.stdout + result.stderr).contains(primaryToken))
            #expect(server.requests.map { request in request.method } == ["GET"])
        }

        @Test
        func rejectsFixtureUrlsOutsideALoopbackHttpOrigin() throws {
            for url in [
                "https://gmail.googleapis.com", "http://localhost:8080", "http://127.0.0.1:8080@192.0.2.1:8080",
                "http://user@127.0.0.1:8080", "http://127.0.0.1", "http://127.0.0.1:8080/path",
                "http://127.0.0.1:8080?different=origin", "http://127.0.0.1:8080/#fragment"
            ] {
                let result = try RelayCLI(RelayConfiguration(url)).run("verify-auth")

                #expect(result.status != 0)
                #expect(result.stderr.contains("must be a loopback HTTP origin"))
            }
        }

        @Test
        func doesNotFollowAFixtureRedirect() throws {
            let redirectURLServer = try FakeGmail(profiles)
            let redirectURL = redirectURLServer.baseURL
            func redirect(_: GmailRequest) -> GmailResponse {
                return GmailResponse(307, [:], headers: ["Location": redirectURL + profilePath])
            }

            let server = try FakeGmail(redirect)
            let result = try RelayCLI(RelayConfiguration(server.baseURL)).run("verify-auth")

            #expect(result.status != 0)
            #expect(result.stderr.contains("HTTP 307"))
            #expect(server.requests.count == 1)
            #expect(redirectURLServer.requests.isEmpty)
        }
    }
}
