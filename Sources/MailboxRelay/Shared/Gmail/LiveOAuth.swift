// LiveOAuth.swift

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(macOS)
import Security
#endif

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

    init(session: URLSession, login: Bool = false) throws {
        if login {
            try LoginDeployment.requireDesktopUser()
        } else {
            try LiveDeployment.requireServiceIdentity()
        }
        #if os(macOS)
        let keychainName = login ? "login Keychain" : "System Keychain"
        let keychain: SecKeychain
        do {
            keychain = try SystemKeychain.openWithoutInteraction(login: login)
        } catch let failure as SystemKeychain.Failure {
            throw RelayFailure("Could not open the \(keychainName) noninteractively (Security status \(failure.status)).")
        }
        primary = try Self.load(.primary, from: keychain, login: login, keychainName: keychainName)
        secondary = try Self.load(.secondary, from: keychain, login: login, keychainName: keychainName)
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
        _ role: MailboxRole, from keychain: SecKeychain, login: Bool, keychainName: String
    ) throws -> Credential {
        let data: Data
        do {
            data = try SystemKeychain.read(account: role.rawValue, in: keychain, login: login)
        } catch let failure as SystemKeychain.Failure {
            throw RelayFailure("Could not read the \(keychainName) item for the \(role.name) (Security status \(failure.status)).")
        }
        guard let credential = try? JSONDecoder().decode(Credential.self, from: data),
              !credential.clientID.isEmpty, !credential.clientSecret.isEmpty, !credential.refreshToken.isEmpty else {
            throw RelayFailure("Invalid \(keychainName) credential for the \(role.name).")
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
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.httpBody = Data(body.joined(separator: "&").utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RelayFailure("Could not reach Google OAuth for the \(role.name).")
        }
        guard let http = response as? HTTPURLResponse else {
            throw RelayFailure("Invalid Google OAuth response for the \(role.name).")
        }
        guard http.statusCode == 200 else {
            throw RelayFailure("Google OAuth refresh for the \(role.name) returned HTTP \(http.statusCode).")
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
}
