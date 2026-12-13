// GmailClient.swift

import Foundation
import os
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct GmailHTTPError: LocalizedError {
    let role: MailboxRole
    let statusCode: Int
    let reason: GmailErrorResponse.Reason?
    let badRequestContext: [String]

    var errorDescription: String? {
        var details = reason.map { [$0.rawValue] } ?? []
        details.append(contentsOf: badRequestContext)
        let detail = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
        return "\(role.name) Gmail request returned HTTP \(statusCode)\(detail)."
    }
}

struct GmailErrorResponse: Decodable {
    enum Reason: String, Sendable {
        case badRequest, invalid, invalidArgument, invalidParameter, required
        case dailyLimitExceeded, rateLimitExceeded, userRateLimitExceeded
        case insufficientPermissions, accessNotConfigured, domainPolicy

        var isRateLimit: Bool { self == .rateLimitExceeded || self == .userRateLimitExceeded }
    }

    struct Details: Decodable {
        struct Entry: Decodable {
            let reason: String?
            let location: String?
            let locationType: String?
        }
        let errors: [Entry]?
        let status: String?
    }
    let error: Details

    var reason: Reason? {
        error.errors?.compactMap { $0.reason.flatMap(Reason.init(rawValue:)) }.first
    }

    var badRequestDetails: [String] {
        let knownParameters = ["fields", "format", "id", "labelIds", "maxResults", "metadataHeaders",
                               "metadataHeaders[]", "pageToken", "q", "startHistoryId"]
        var details: [String] = []
        if error.status == "INVALID_ARGUMENT" {
            details.append("INVALID_ARGUMENT")
        }
        if let location = error.errors?.first(where: { entry in
            entry.locationType == "parameter" && entry.location.map(knownParameters.contains) == true
        })?.location {
            details.append("parameter \(location)")
        }
        return details
    }
}

actor GmailReadPacer {
    private let clock = ContinuousClock()
    // A metadata read can cost 20 units against Gmail's 6,000-unit per-minute limit.
    private let spacing: Duration

    init(spacing: Duration = .milliseconds(250)) {
        self.spacing = spacing
    }
    private var next: ContinuousClock.Instant?
    private var pauseUntil: ContinuousClock.Instant?

    func waitForSlot() async throws {
        while true {
            try Task.checkCancellation()
            let now = clock.now
            let deadline = max(next ?? now, pauseUntil ?? now)
            if deadline <= now {
                next = now.advanced(by: spacing)
                return
            }
            try await clock.sleep(until: deadline)
        }
    }

    func pause(seconds: Int) {
        let requested = clock.now.advanced(by: .seconds(seconds))
        pauseUntil = max(pauseUntil ?? requested, requested)
    }
}

struct GmailProfile: Decodable, Sendable {
    let emailAddress: String
    let historyId: String
    let messagesTotal: Int?
}

private actor GmailAccessToken {
    private var value: String
    private let refresh: (@Sendable () async throws -> GmailGrant)?
    private var pending: Task<GmailGrant, Error>?

    init(_ initial: GmailGrant, refresh: (@Sendable () async throws -> GmailGrant)?) {
        value = initial.accessToken
        self.refresh = refresh
    }

    func current() async throws -> String {
        if let pending { return try await pending.value.accessToken }
        return value
    }

    func renew(rejected: String) async throws -> String? {
        guard let refresh else { return nil }
        if value != rejected { return value }
        if let pending { return try await pending.value.accessToken }
        let task = Task { try await refresh() }
        pending = task
        defer { pending = nil }
        value = try await task.value.accessToken
        return value
    }
}

struct GmailClient: Sendable {
    let role: MailboxRole
    var inventoryCache: InventoryCache?
    var indexingAttempts: OSAllocatedUnfairLock<IndexingMetrics.Attempts>?
    private let baseURL: URL
    private let accessToken: GmailAccessToken
    private let session: URLSession
    private let readPacer: GmailReadPacer?

    init(
        role: MailboxRole, baseURL: URL, grant: GmailGrant, session: URLSession,
        refresh: (@Sendable () async throws -> GmailGrant)? = nil, readPacer: GmailReadPacer? = nil
    ) {
        self.role = role
        self.baseURL = baseURL
        accessToken = GmailAccessToken(grant, refresh: refresh)
        self.session = session
        self.readPacer = readPacer
    }

    func get<Value: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> Value {
        try await send(path, query: query)
    }

    func setFixtureUnread(messageID: String, isUnread: Bool) async throws {
        guard role == .secondary, baseURL.scheme == "http",
              let host = baseURL.host, ["127.0.0.1", "[::1]", "::1"].contains(host),
              baseURL.port != nil else {
            throw RelayFailure("Apply requires a loopback Secondary mailbox fixture.")
        }
        try await setUnread(messageID: messageID, isUnread: isUnread)
    }

    func setLiveUnread(messageID: String, isUnread: Bool, approval: LiveApproval) async throws {
        guard role == .secondary, baseURL.absoluteString == "https://gmail.googleapis.com" else {
            throw RelayFailure("Live sync requires the live Secondary mailbox.")
        }
        try await setUnread(messageID: messageID, isUnread: isUnread, approval: approval)
    }

    private func setUnread(messageID: String, isUnread: Bool, approval: LiveApproval? = nil) async throws {
        guard !messageID.contains("/") else { throw RelayFailure("Invalid Gmail message identifier.") }
        let key = isUnread ? "addLabelIds" : "removeLabelIds"
        let body = try JSONEncoder().encode([key: ["UNREAD"]])
        let message: GmailMessageMetadata = try await send(
            "messages/\(messageID)/modify", query: [URLQueryItem(name: "fields", value: "id")], body: body, approval: approval
        )
        guard message.id == messageID else {
            throw RelayFailure("Gmail returned a label update for an unexpected Secondary mailbox message.")
        }
    }

    private func send<Value: Decodable>(
        _ path: String, query: [URLQueryItem], body: Data? = nil, approval: LiveApproval? = nil
    ) async throws -> Value {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              segments.allSatisfy({ $0.unicodeScalars.allSatisfy(allowed.contains) }),
              var endpoint = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw RelayFailure("Invalid Gmail endpoint path.")
        }

        endpoint.path = "/gmail/v1/users/me/\(path)"
        endpoint.queryItems = query.isEmpty ? nil : query
        // Preserve literal plus signs when Gmail decodes query values.
        endpoint.percentEncodedQuery = endpoint.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = endpoint.url else {
            throw RelayFailure("Invalid Gmail request URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Use a fixed operation name so error details never include message IDs or search terms.
        let operation: String? = switch segments {
            case ["messages"]: "messages.list"

            case ["history"]: "history.list"

            case ["profile"]: "getProfile"

            default:
                if segments.first == "messages" && segments.count == 2 { "messages.get" }
                else if segments.first == "messages" && segments.count == 3 && segments.last == "modify" {
                    "messages.modify"
                } else { nil }
        }
        let data = try await authorizedResponse(for: request, operation: operation, approval: approval)
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch {
            throw RelayFailure("Invalid Gmail response for the \(role.name).")
        }
    }

    private func authorizedResponse(for request: URLRequest, operation: String?, approval: LiveApproval?) async throws -> Data {
        var request = request
        let read = request.httpMethod == "GET"
        let pacer = read ? readPacer : nil
        var refreshed = false
        var retries = 0
        while true {
            try await pacer?.waitForSlot()
            let token = try await accessToken.current()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            try approval?.requireUnchanged()
            let data: Data
            let http: HTTPURLResponse
            do {
                indexingAttempts?.withLock { [retries, refreshed] in
                    $0.requests += 1
                    if retries > 0 || refreshed { $0.retries += 1 }
                }
                (data, http) = try await response(for: request)
            } catch let failure as GoogleRequestFailure {
                guard let pacer, retries < 2 else { throw failure }
                await pacer.pause(seconds: 1 << retries)
                retries += 1
                continue
            }
            if (200..<300).contains(http.statusCode), http.statusCode != 204 { return data }
            if http.statusCode == 401, !refreshed,
               try await accessToken.renew(rejected: token) != nil {
                refreshed = true
                continue
            }
            let failure = try? JSONDecoder().decode(GmailErrorResponse.self, from: data)
            let reason = failure?.reason
            let rateLimited = http.statusCode == 429 || (http.statusCode == 403 && reason?.isRateLimit == true)
            // Gmail reads should return JSON. Retry an empty success or transient server
            // error without treating missing data as proof that a message does not exist.
            let transientFailure = http.statusCode == 204 || [500, 502, 503, 504].contains(http.statusCode)
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? 0
            if let pacer, (rateLimited || transientFailure), retries < 5, retryAfter <= 60 {
                let delay = max(1 << retries, retryAfter)
                await pacer.pause(seconds: delay)
                retries += 1
                continue
            }
            let context = http.statusCode == 400
                ? (operation.map { [$0] } ?? []) + (failure?.badRequestDetails ?? [])
                : []
            throw GmailHTTPError(role: role, statusCode: http.statusCode, reason: reason, badRequestContext: context)
        }
    }

    private func response(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw GoogleRequestFailure.unreachable("Gmail", role)
        }
        guard let http = response as? HTTPURLResponse else {
            throw RelayFailure("Invalid Gmail response for the \(role.name).")
        }
        return (data, http)
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct VerifiedMailboxes: Sendable {
    let primary: GmailClient
    let secondary: GmailClient
    let primaryProfile: GmailProfile
    let secondaryProfile: GmailProfile
    let credentialFingerprint: String?
}

enum GmailAccess {
    static func verify(
        configuration: RelayConfiguration, expectedCredentialFingerprint: String? = nil, inventoryConfigPath: String? = nil
    ) async throws -> VerifiedMailboxes {
        let provider: any GmailGrantProvider
        let baseURL: URL
        let session = makeSession()
        let credentialFingerprint: String?
        if let fixture = configuration.fixture {
            #if DEBUG && !MBRELAY_CONFIGURED
            if fixture.refresh {
                provider = GoogleRefresh(fixture: fixture, session: session)
            } else {
                provider = fixture
            }
            #else
            provider = fixture
            #endif
            baseURL = fixture.baseURL
            credentialFingerprint = nil
        } else {
            let refresh = try GoogleRefresh(session: session)
            provider = refresh
            credentialFingerprint = refresh.credentialFingerprint
            baseURL = URL(string: "https://gmail.googleapis.com")!
        }
        if let expectedCredentialFingerprint, expectedCredentialFingerprint != credentialFingerprint {
            throw RelayFailure("The enrolled Gmail grants changed. Review new live validation before syncing.")
        }

        let primaryGrant = try await checkedGrant(from: provider, for: .primary)
        let secondaryGrant = try await checkedGrant(from: provider, for: .secondary)
        guard primaryGrant.accessToken != secondaryGrant.accessToken else {
            throw RelayFailure("The Primary mailbox and Secondary mailbox require separate Gmail grants.")
        }

        func accountPacer() -> GmailReadPacer? {
            guard provider is GoogleRefresh else { return nil }
            return GmailReadPacer(spacing: configuration.fixture == nil ? .milliseconds(250) : .zero)
        }
        var primary = client(
            .primary, grant: primaryGrant, baseURL: baseURL, session: session, provider: provider, pacer: accountPacer()
        )
        var secondary = client(
            .secondary, grant: secondaryGrant, baseURL: baseURL, session: session, provider: provider, pacer: accountPacer()
        )
        let primaryProfile = try await profile(for: primary)
        let secondaryProfile = try await profile(for: secondary)
        if matches(primaryProfile, email: configuration.secondaryEmail),
           matches(secondaryProfile, email: configuration.primaryEmail) {
            throw RelayFailure("Both Gmail grants are swapped. Check the Primary mailbox and Secondary mailbox grant assignments.")
        }
        try checkProfile(primaryProfile, role: .primary, configuration: configuration)
        try checkProfile(secondaryProfile, role: .secondary, configuration: configuration)
        if let inventoryConfigPath {
            let cache = try InventoryCache(configuration: configuration, configPath: inventoryConfigPath, credentials: credentialFingerprint)
            primary.inventoryCache = cache
            secondary.inventoryCache = cache
        }
        return VerifiedMailboxes(
            primary: primary, secondary: secondary,
            primaryProfile: primaryProfile, secondaryProfile: secondaryProfile,
            credentialFingerprint: credentialFingerprint
        )
    }

    private static func client(
        _ role: MailboxRole, grant: GmailGrant, baseURL: URL, session: URLSession,
        provider: any GmailGrantProvider, pacer: GmailReadPacer?
    ) -> GmailClient {
        let refresh: (@Sendable () async throws -> GmailGrant)?
        if provider is GoogleRefresh {
            refresh = { try await checkedGrant(from: provider, for: role) }
        } else {
            refresh = nil
        }
        return GmailClient(
            role: role, baseURL: baseURL, grant: grant, session: session, refresh: refresh, readPacer: pacer
        )
    }

    static func enrolledCredentialFingerprint() throws -> String {
        try GoogleRefresh(session: makeSession()).credentialFingerprint
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        return URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    private static func checkedGrant(from provider: any GmailGrantProvider, for role: MailboxRole) async throws -> GmailGrant {
        let grant = try await provider.grant(for: role)
        try checkGrant(grant, for: role)
        return grant
    }

    static func verifyEnrollment(_ grant: GmailGrant, role: MailboxRole, email: String, session: URLSession, baseURL: URL) async throws {
        try checkGrant(grant, for: role)
        let client = GmailClient(role: role, baseURL: baseURL, grant: grant, session: session)
        guard matches(try await profile(for: client), email: email) else {
            throw RelayFailure("The \(role.name) grant does not match the account entered in setup.")
        }
    }

    private static func checkGrant(_ grant: GmailGrant, for role: MailboxRole) throws {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~+/=")
        guard !grant.accessToken.isEmpty, grant.accessToken.unicodeScalars.allSatisfy(allowed.contains) else {
            throw RelayFailure("Missing or invalid access token for the \(role.name).")
        }
        guard grant.scopes == [role.scope.rawValue] else {
            throw RelayFailure("The \(role.name) grant must have exactly the \(role.scope.name) scope.")
        }
    }

    private static func profile(for client: GmailClient) async throws -> GmailProfile {
        do {
            return try await client.get("profile")
        } catch let error as GmailHTTPError where error.statusCode == 401 {
            throw RelayFailure("Gmail rejected the \(client.role.name) grant (HTTP \(error.statusCode)). Check its authorization and \(client.role.scope.name) scope.")
        }
    }

    private static func matches(_ profile: GmailProfile, email: String) -> Bool {
        profile.emailAddress.caseInsensitiveCompare(email) == .orderedSame
    }

    private static func checkProfile(_ profile: GmailProfile, role: MailboxRole, configuration: RelayConfiguration) throws {
        let expectedEmail = configuration.email(for: role)
        guard matches(profile, email: expectedEmail) else {
            let account = configuration.fixture == nil ? "" : " \(expectedEmail)"
            throw RelayFailure("The \(role.name) grant does not match configured account\(account). Check which account authorized this grant.")
        }
    }
}
