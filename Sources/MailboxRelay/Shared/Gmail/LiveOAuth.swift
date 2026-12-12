// LiveOAuth.swift

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(macOS)
import Security
#endif

struct RejectedGrant: LocalizedError {
    let role: MailboxRole

    var errorDescription: String? {
        "The \(role.name) grant expired or was revoked. Run \(RelayBuild.command) reconnect \(role.rawValue)."
    }
}

enum GoogleRequestFailure: LocalizedError {
    case unreachable(String, MailboxRole)
    case refresh(MailboxRole, Int)

    var errorDescription: String? {
        switch self {
            case .unreachable(let service, let role):
                "Could not reach \(service) for the \(role.name). Check the connection and try again."

            case .refresh(let role, let code):
                "Google OAuth refresh for the \(role.name) returned HTTP \(code)."
        }
    }
}

struct GoogleRefresh: GmailGrantProvider {
    private struct Credential: Codable {
        let clientID: String
        let clientSecret: String
        let refreshToken: String
    }

    private struct RefreshResponse: Decodable {
        let access_token: String
        let token_type: String
        let scope: String
    }

    private let primary: Credential
    private let secondary: Credential
    private let session: URLSession
    let credentialFingerprint: String
    private let endpoint: URL

    #if DEBUG && !MBRELAY_CONFIGURED
    init(fixture: FixtureConfiguration, session: URLSession) {
        primary = Credential(clientID: "fixture", clientSecret: "fixture", refreshToken: "fixture-refresh-primary")
        secondary = Credential(clientID: "fixture", clientSecret: "fixture", refreshToken: "fixture-refresh-secondary")
        endpoint = fixture.baseURL.appendingPathComponent("token")
        credentialFingerprint = ""
        self.session = session
    }
    #endif

    init(session: URLSession) throws {
        endpoint = URL(string: "https://oauth2.googleapis.com/token")!
        try LoginDeployment.requireDesktopUser()
        #if os(macOS)
        let keychain: SecKeychain
        do {
            keychain = try LoginKeychain.openWithoutInteraction()
        } catch let failure as LoginKeychain.Failure {
            throw RelayFailure("Could not open the login Keychain noninteractively (Security status \(failure.status)).")
        }
        primary = try Self.load(.primary, from: keychain)
        secondary = try Self.load(.secondary, from: keychain)
        guard primary.refreshToken != secondary.refreshToken else {
            throw RelayFailure("The Primary mailbox and Secondary mailbox require separate refresh tokens.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        credentialFingerprint = try sha256(encoder.encode([primary, secondary]))
        self.session = session
        #else
        throw RelayFailure("Live Gmail authentication requires macOS.")
        #endif
    }

    #if os(macOS)
    private static func load(
        _ role: MailboxRole, from keychain: SecKeychain
    ) throws -> Credential {
        let data: Data
        do {
            data = try LoginKeychain.read(account: role.rawValue, in: keychain)
        } catch let failure as LoginKeychain.Failure {
            throw RelayFailure("Could not read the login Keychain item for the \(role.name) (Security status \(failure.status)).")
        }
        guard let credential = try? JSONDecoder().decode(Credential.self, from: data),
              !credential.clientID.isEmpty, !credential.clientSecret.isEmpty, !credential.refreshToken.isEmpty else {
            throw RelayFailure("Invalid login Keychain credential for the \(role.name).")
        }
        return credential
    }
    #endif

    func grant(for role: MailboxRole) async throws -> GmailGrant {
        let credential = role == .primary ? primary : secondary
        // Do not request a narrower scope during refresh. Verify the scope Google
        // returns for the enrolled grant, failing closed if it is absent.
        let fields = [
            ("grant_type", "refresh_token"),
            ("client_id", credential.clientID),
            ("client_secret", credential.clientSecret),
            ("refresh_token", credential.refreshToken)
        ]
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = fields.compactMap { key, value in
            value.addingPercentEncoding(withAllowedCharacters: allowed).map { "\(key)=\($0)" }
        }
        guard body.count == fields.count else {
            throw RelayFailure("Invalid OAuth credential encoding for the \(role.name).")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = Data(body.joined(separator: "&").utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let (data, http) = try await refreshResponse(for: request, role: role)
        struct OAuthError: Decodable { let error: String }
        if http.statusCode == 400,
           (try? JSONDecoder().decode(OAuthError.self, from: data))?.error == "invalid_grant" {
            throw RejectedGrant(role: role)
        }
        guard http.statusCode == 200 else {
            throw GoogleRequestFailure.refresh(role, http.statusCode)
        }
        guard let issued = try? JSONDecoder().decode(RefreshResponse.self, from: data),
              issued.token_type.caseInsensitiveCompare("Bearer") == .orderedSame else {
            throw RelayFailure("Google OAuth did not return a bearer grant with explicit scopes for the \(role.name).")
        }
        return GmailGrant(
            accessToken: issued.access_token,
            scopes: Set(issued.scope.split(separator: " ").map(String.init))
        )
    }

    private func refreshResponse(for request: URLRequest, role: MailboxRole) async throws -> (Data, HTTPURLResponse) {
        var retries = 0
        while true {
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                try Task.checkCancellation()
                guard retries < 2 else { throw GoogleRequestFailure.unreachable("Google OAuth", role) }
                try await Task.sleep(for: .seconds(1 << retries))
                retries += 1
                continue
            }
            guard let http = response as? HTTPURLResponse else {
                throw RelayFailure("Invalid Google OAuth response for the \(role.name).")
            }
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? 0
            guard retries < 2, retryAfter <= 60,
                  [408, 429, 500, 502, 503, 504].contains(http.statusCode) else { return (data, http) }
            try await Task.sleep(for: .seconds(max(1 << retries, retryAfter)))
            retries += 1
        }
    }
}
