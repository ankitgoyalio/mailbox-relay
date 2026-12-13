// GmailPacingTests.swift

import Foundation
import Testing
@testable import MailboxRelay

struct GmailPacingTests {
    @Test(arguments: [true, false])
    func queuedSyncTakesTheNextSlotEvenWhenTheScanWakesFirst(independent: Bool) async throws {
        enum Event: Sendable {
            case waiting(Duration, CheckedContinuation<Void, Never>)
            case completed(String)
        }
        let (events, sender) = AsyncStream<Event>.makeStream()
        var iterator = events.makeAsyncIterator()
        let time = SimulatedTime()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func independentClient() -> GmailClient {
            let pacer = GmailReadPacer(now: { time.now }, sleep: { deadline in
                await withCheckedContinuation { sender.yield(.waiting(deadline, $0)) }
            }, sharedPath: directory.appendingPathComponent("pacing").path)
            return time.client(.primary, pacer: pacer)
        }
        let client = independentClient()
        let syncClient = independent ? independentClient() : client
        _ = try await client.messageMetadata(id: "healthy")
        let scan = Task {
            defer { sender.yield(.completed("scan")) }
            _ = try await client.mailboxInventory()
        }
        guard case let .waiting(deadline, scanWake) = await iterator.next() else {
            Issue.record("Expected a queued inventory request.")
            return
        }
        let sync = Task {
            defer { sender.yield(.completed("sync")) }
            _ = try await syncClient.messageMetadata(id: "healthy")
        }
        guard case let .waiting(_, syncWake) = await iterator.next() else {
            scanWake.resume()
            Issue.record("Expected a queued sync request.")
            return
        }
        time.advance(to: deadline)
        scanWake.resume()
        let nextEvent = await iterator.next()
        syncWake.resume()
        guard case let .waiting(_, deferredScan) = nextEvent else {
            Issue.record("Inventory used the slot reserved for sync.")
            return
        }
        guard case .completed("sync") = await iterator.next() else {
            deferredScan.resume()
            Issue.record("Expected sync to finish before the scan.")
            return
        }
        time.advance(to: deadline + .seconds(1))
        deferredScan.resume()
        try await sync.value
        try await scan.value
    }

    @Test
    func projectThrottleDefersBothMailboxesIncludingSyncWrites() async throws {
        let time = SimulatedTime()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func independentClient(_ role: MailboxRole) -> GmailClient {
            let pacer = GmailReadPacer(
                now: { time.now }, sleep: { time.advance(to: $0) }, sharedPath: directory.appendingPathComponent("pacing").path
            )
            return time.client(role, pacer: pacer)
        }
        let primary = independentClient(.primary)
        let secondary = independentClient(.secondary)
        await #expect(throws: GmailHTTPError.self) {
            try await primary.messageMetadata(id: "rateLimitExceeded")
        }
        try await secondary.setFixtureUnread(messageID: "healthy", isUnread: true)
        #expect(time.now >= .seconds(90))
        let resumed = time.now
        _ = try await primary.messageMetadata(id: "healthy")
        #expect(time.now - resumed >= .milliseconds(200))
    }

    @Test
    func userThrottleSlowsOnlyPrimaryThenRecovers() async throws {
        let time = SimulatedTime()
        let primary = time.client(.primary)
        let secondary = time.client(.secondary)
        await #expect(throws: GmailHTTPError.self) {
            try await primary.messageMetadata(id: "userRateLimitExceeded")
        }
        _ = try await secondary.messageMetadata(id: "healthy")
        #expect(time.now < .seconds(1))
        _ = try await primary.messageMetadata(id: "healthy")
        #expect(time.now >= .seconds(90))
        let resumed = time.now
        _ = try await primary.messageMetadata(id: "healthy")
        #expect(time.now - resumed > .milliseconds(250))
        for _ in 0..<65 {
            _ = try await primary.messageMetadata(id: "healthy")
        }
        let recovered = time.now
        _ = try await primary.messageMetadata(id: "healthy")
        #expect(time.now - recovered < .milliseconds(250))
    }

    @Test
    func healthyScanAcceleratesWithinTheMailboxBudget() async throws {
        let time = SimulatedTime()
        let client = time.client(.primary)
        var starts: [Duration] = []
        for _ in 0...300 {
            _ = try await client.messageMetadata(id: "healthy")
            starts.append(time.now)
        }
        #expect(starts[300] >= .seconds(60))
        #expect(starts[300] < .seconds(70))
        #expect(starts[300] - starts[299] < starts[1] - starts[0])
    }
}

struct SimulatedTime: Sendable {
    private let clock = Clock()
    let automatic: GmailReadPacer

    init() {
        automatic = GmailReadPacer(now: { [clock] in clock.now }, sleep: { [clock] in clock.advance(to: $0) })
    }

    var now: Duration { clock.now }
    func advance(to deadline: Duration) { clock.advance(to: deadline) }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var elapsed = Duration.zero
        var now: Duration { lock.withLock { elapsed } }

        func advance(to deadline: Duration) {
            lock.withLock { elapsed = max(elapsed, deadline) }
        }
    }

    func client(_ role: MailboxRole, pacer: GmailReadPacer? = nil) -> GmailClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PacingStub.self]
        return GmailClient(
            role: role, baseURL: URL(string: "http://127.0.0.1:12345")!,
            grant: GmailGrant(accessToken: role.rawValue, scopes: []),
            session: URLSession(configuration: config), readPacer: pacer ?? automatic
        )
    }
}

private final class PacingStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let id = request.httpMethod == "POST" ? url.deletingLastPathComponent().lastPathComponent : url.lastPathComponent
        let throttle = id.hasSuffix("Exceeded")
        let response = HTTPURLResponse(
            url: url, statusCode: throttle ? 403 : 200, httpVersion: nil,
            headerFields: throttle ? ["Retry-After": "90"] : nil
        )!
        let body: String
        if id == "messages" {
            body = #"{"messages":[],"resultSizeEstimate":0}"#
        } else if throttle {
            body = #"{"error":{"errors":[{"reason":"\#(id)"}]}}"#
        } else {
            body = #"{"id":"\#(id)"}"#
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
