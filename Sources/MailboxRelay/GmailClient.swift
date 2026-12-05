import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct GmailHTTPError: LocalizedError {
    let role: MailboxRole
    let statusCode: Int

    var errorDescription: String? { "\(role.name) Gmail request returned HTTP \(statusCode)." }
}

struct GmailProfile: Decodable, Sendable {
    let emailAddress: String
    let historyId: String
}

struct GmailClient: Sendable {
    let role: MailboxRole
    private let baseURL: URL
    private let accessToken: String
    private let session: URLSession

    fileprivate init(role: MailboxRole, baseURL: URL, grant: GmailGrant, session: URLSession) {
        self.role = role
        self.baseURL = baseURL
        accessToken = grant.accessToken
        self.session = session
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
        try approval.requireUnchanged()
        try await setUnread(messageID: messageID, isUnread: isUnread)
    }

    private func setUnread(messageID: String, isUnread: Bool) async throws {
        guard !messageID.contains("/") else { throw RelayFailure("Invalid Gmail message identifier.") }
        let key = isUnread ? "addLabelIds" : "removeLabelIds"
        let body = try JSONEncoder().encode([key: ["UNREAD"]])
        let message: GmailMessageMetadata = try await send(
            "messages/\(messageID)/modify", query: [URLQueryItem(name: "fields", value: "id")], body: body
        )
        guard message.id == messageID else {
            throw RelayFailure("Gmail returned a label update for an unexpected Secondary mailbox message.")
        }
    }

    private func send<Value: Decodable>(
        _ path: String, query: [URLQueryItem], body: Data? = nil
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
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RelayFailure("Could not reach Gmail for the \(role.name). Check the connection and try again.")
        }
        guard let http = response as? HTTPURLResponse else {
            throw RelayFailure("Invalid Gmail response for the \(role.name).")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw GmailHTTPError(role: role, statusCode: http.statusCode)
        }
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch {
            throw RelayFailure("Invalid Gmail response for the \(role.name).")
        }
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
        configuration: RelayConfiguration, expectedCredentialFingerprint: String? = nil
    ) async throws -> VerifiedMailboxes {
        let provider: any GmailGrantProvider
        let baseURL: URL
        let session = makeSession()
        let credentialFingerprint: String?
        if let fixture = configuration.fixture {
            provider = fixture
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

        let primary = GmailClient(role: .primary, baseURL: baseURL, grant: primaryGrant, session: session)
        let secondary = GmailClient(role: .secondary, baseURL: baseURL, grant: secondaryGrant, session: session)
        let primaryProfile = try await profile(for: primary)
        let secondaryProfile = try await profile(for: secondary)
        if matches(primaryProfile, email: configuration.secondaryEmail),
           matches(secondaryProfile, email: configuration.primaryEmail) {
            throw RelayFailure("Both Gmail grants are swapped. Check the Primary mailbox and Secondary mailbox grant assignments.")
        }
        try checkProfile(primaryProfile, role: .primary, configuration: configuration)
        try checkProfile(secondaryProfile, role: .secondary, configuration: configuration)
        return VerifiedMailboxes(
            primary: primary, secondary: secondary,
            primaryProfile: primaryProfile, secondaryProfile: secondaryProfile,
            credentialFingerprint: credentialFingerprint
        )
    }

    static func enrolledCredentialFingerprint() throws -> String {
        try GoogleRefresh(session: makeSession()).credentialFingerprint
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        return URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    private static func checkedGrant(from provider: any GmailGrantProvider, for role: MailboxRole) async throws -> GmailGrant {
        let grant = try await provider.grant(for: role)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~+/=")
        guard !grant.accessToken.isEmpty, grant.accessToken.unicodeScalars.allSatisfy(allowed.contains) else {
            throw RelayFailure("Missing or invalid access token for the \(role.name).")
        }
        guard grant.scopes == [role.scope.rawValue] else {
            throw RelayFailure("The \(role.name) grant must have exactly the \(role.scope.name) scope.")
        }
        return grant
    }

    private static func profile(for client: GmailClient) async throws -> GmailProfile {
        do {
            return try await client.get("profile")
        } catch let error as GmailHTTPError where error.statusCode == 401 || error.statusCode == 403 {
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
