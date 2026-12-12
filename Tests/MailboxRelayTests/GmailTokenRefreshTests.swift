// GmailTokenRefreshTests.swift

import Foundation
import Testing
@testable import MailboxRelay

struct GmailTokenRefreshTests {
    @Test
    func concurrentReadsRetryWithOneRefreshedToken() async throws {
        let calls = RefreshCalls()
        let client = makeClient {
            await calls.record()
            return GmailGrant(accessToken: "fresh", scopes: [])
        }

        let profiles = try await mapGmailReads(Array(0..<12)) { _ in
            try await client.get("profile") as GmailProfile
        }
        #expect(profiles.count == 12)
        #expect(profiles.allSatisfy { $0.historyId == "100" })
        #expect(await calls.count == 1)
    }

    @Test
    func aReadRejectedAfterRefreshFailsWithoutAnotherRetry() async {
        let calls = RefreshCalls()
        let client = makeClient {
            await calls.record()
            return GmailGrant(accessToken: "also-expired", scopes: [])
        }

        do {
            let _: GmailProfile = try await client.get("profile")
            Issue.record("Expected a rejected Gmail request.")
        } catch let error as GmailHTTPError {
            #expect(error.statusCode == 401)
        } catch {
            Issue.record(error)
        }
        #expect(await calls.count == 1)
    }

    @Test
    func rateLimitedReadWaitsAndRetries() async throws {
        let client = makeClient(pacer: GmailReadPacer()) {
            Issue.record("Quota errors should not refresh the token.")
            return GmailGrant(accessToken: "fresh", scopes: [])
        }
        let clock = ContinuousClock()
        let started = clock.now
        let profile: GmailProfile = try await client.get("rate-limited")
        #expect(profile.historyId == "100")
        #expect(started.duration(to: clock.now) >= .seconds(1))
    }

    @Test
    func accessDeniedReportsReasonWithoutRetrying() async {
        let client = makeClient(pacer: GmailReadPacer()) {
            Issue.record("Permission errors should not refresh the token.")
            return GmailGrant(accessToken: "fresh", scopes: [])
        }
        do {
            let _: GmailProfile = try await client.get("denied")
            Issue.record("Expected a denied Gmail request.")
        } catch let error as GmailHTTPError {
            #expect(error.statusCode == 403)
            #expect(error.reason == .insufficientPermissions)
        } catch {
            Issue.record(error)
        }
    }

    @Test
    func noContentReadWaitsAndRetries() async throws {
        let client = makeClient(pacer: GmailReadPacer()) {
            Issue.record("An empty response should not refresh the token.")
            return GmailGrant(accessToken: "fresh", scopes: [])
        }
        let profile: GmailProfile = try await client.get("no-content")
        #expect(profile.historyId == "100")
    }

    @Test
    func badMetadataRequestReportsAllowlistedDetailsAndFailsClosed() async {
        let client = makeClient(pacer: GmailReadPacer()) {
            Issue.record("A bad request should not refresh the token.")
            return GmailGrant(accessToken: "fresh", scopes: [])
        }
        do {
            _ = try await client.messageMetadata(id: "private-message")
            Issue.record("An unverified message should fail the inventory.")
        } catch let error as GmailHTTPError {
            #expect(error.statusCode == 400)
            #expect(error.localizedDescription == "Primary mailbox Gmail request returned HTTP 400 (badRequest, messages.get, INVALID_ARGUMENT, parameter fields).")
        } catch {
            Issue.record(error)
        }
    }

    @Test
    func badMetadataRequestRedactsUnknownProviderDetails() async {
        let client = makeClient {
            Issue.record("A bad request should not refresh the token.")
            return GmailGrant(accessToken: "fresh", scopes: [])
        }
        do {
            _ = try await client.messageMetadata(id: "unknown-diagnostic")
            Issue.record("An unverified message should fail the inventory.")
        } catch let error as GmailHTTPError {
            #expect(error.localizedDescription == "Primary mailbox Gmail request returned HTTP 400 (messages.get).")
        } catch {
            Issue.record(error)
        }
    }

    private func makeClient(
        pacer: GmailReadPacer? = nil, refresh: @escaping @Sendable () async throws -> GmailGrant
    ) -> GmailClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GmailProfileStub.self]
        return GmailClient(
            role: .primary, baseURL: URL(string: "https://gmail.googleapis.com")!,
            grant: GmailGrant(accessToken: "expired", scopes: []), session: URLSession(configuration: config),
            refresh: refresh, readPacer: pacer
        )
    }
}

private actor RefreshCalls {
    private(set) var count = 0

    @discardableResult
    func record() -> Int {
        count += 1
        return count
    }
}

private final class QuotaRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func isFirst() -> Bool {
        lock.withLock {
            count += 1
            return count == 1
        }
    }
}

private final class GmailProfileStub: URLProtocol, @unchecked Sendable {
    private static let quotaRequests = QuotaRequests()
    private static let emptyRequests = QuotaRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        switch request.url?.lastPathComponent {
            case "rate-limited":
                if Self.quotaRequests.isFirst() {
                    reply(403, body: #"{"error":{"errors":[{"reason":"userRateLimitExceeded"}]}}"#)
                } else {
                    reply(200, body: #"{"emailAddress":"test@example.test","historyId":"100"}"#)
                }

            case "denied":
                reply(403, body: #"{"error":{"errors":[{"reason":"insufficientPermissions"}]}}"#)

            case "private-message":
                reply(400, body: #"{"error":{"status":"INVALID_ARGUMENT","message":"private-message test@example.test","errors":[{"reason":"badRequest","locationType":"parameter","location":"fields"}]}}"#)

            case "unknown-diagnostic":
                reply(400, body: #"{"error":{"status":"secret@example.test","message":"sensitive snippet","errors":[{"reason":"private-reason","locationType":"parameter","location":"private-location"}]}}"#)

            case "no-content":
                if Self.emptyRequests.isFirst() {
                    reply(204, body: "")
                } else {
                    reply(200, body: #"{"emailAddress":"test@example.test","historyId":"100"}"#)
                }

            default:
                let fresh = request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh"
                reply(fresh ? 200 : 401, body: fresh ? #"{"emailAddress":"test@example.test","historyId":"100"}"# : "")
        }
    }

    private func reply(_ status: Int, body: String) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
