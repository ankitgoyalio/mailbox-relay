// OAuthEnrollment.swift

import CryptoKit
import Darwin
import Foundation

struct DesktopOAuthClient: Decodable {
    #if !MBRELAY_CONFIGURED
    static let configured: Self? = nil
    #endif

    struct Download: Decodable {
        let installed: DesktopOAuthClient
    }

    let projectID: String
    let clientID: String
    let clientSecret: String

    private enum CodingKeys: String, CodingKey {
        case projectID = "project_id", clientID = "client_id", clientSecret = "client_secret"
    }

    static func load(path: String, role: MailboxRole) throws -> Self {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: expanded)),
              let client = (try? JSONDecoder().decode(Download.self, from: data))?.installed,
              client.projectID.wholeMatch(of: /[a-z][a-z0-9-]{4,28}[a-z0-9]/) != nil,
              !client.clientID.isEmpty, !client.clientSecret.isEmpty else {
            throw RelayFailure("Enter the path to the downloaded Google Desktop client JSON for the \(role.name).")
        }
        return client
    }
}

enum OAuthEnrollment {
    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let refresh_token_expires_in: Int?
        let token_type: String
        let scope: String
    }

    private struct Credential: Encodable {
        let clientID: String
        let clientSecret: String
        let refreshToken: String
    }

    static func runAtLogin(paths: (String, String)?, callbackPort: UInt16) async throws {
        let path = LoginDeployment.configPath
        let configuration = try RelayConfiguration.load(from: path)
        guard configuration.runAtLogin == true, configuration.fixture == nil,
              isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
              let relay = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw RelayFailure("Run login enrollment in an interactive terminal for the installed Homebrew relay.")
        }
        _ = try LoginDeployment.capture(configuration: configuration, configPath: path)
        if (try? GmailAccess.enrolledCredentialFingerprint()) != nil {
            _ = try await GmailAccess.verify(configuration: configuration)
            print("Both login Keychain grants verified.")
            return
        }
        let primary: DesktopOAuthClient
        let secondary: DesktopOAuthClient
        if let client = DesktopOAuthClient.configured {
            primary = client
            secondary = client
        } else {
            guard let paths else { throw RelayFailure("Missing Desktop clients.") }
            primary = try DesktopOAuthClient.load(path: paths.0, role: .primary)
            secondary = try DesktopOAuthClient.load(path: paths.1, role: .secondary)
            guard primary.projectID != secondary.projectID, primary.clientID != secondary.clientID else {
                throw RelayFailure("Choose a separate Personal mode Desktop client JSON for each mailbox.")
            }
        }
        let session = GmailAccess.makeSession()
        defer { session.finishTasksAndInvalidate() }
        let primaryGrant = try await authorize(
            primary, role: .primary, email: configuration.primaryEmail, session: session, callbackPort: callbackPort
        )
        let secondaryGrant = try await authorize(
            secondary, role: .secondary, email: configuration.secondaryEmail, session: session, callbackPort: callbackPort
        )
        let grants = ["primary": primaryGrant, "secondary": secondaryGrant]
        let helper = relay.deletingLastPathComponent().appendingPathComponent(RelayBuild.helperName)
        try saveGrants(JSONEncoder().encode(grants), helper: helper, relay: relay)
        _ = try await GmailAccess.verify(configuration: configuration)
        print("Both login Keychain grants verified.")
    }

    private static func saveGrants(_ data: Data, helper: URL, relay: URL) throws {
        let process = Process()
        process.executableURL = helper
        process.arguments = ["enroll-login-pair", relay.path, RelayBuild.environment]
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw RelayFailure("Could not prepare the login Keychain enrollment pipe.")
        }
        process.standardInput = pipe
        try process.run()
        do {
            try writer.write(contentsOf: data)
            try writer.close()
        } catch {
            try? writer.close()
            process.waitUntilExit()
            throw RelayFailure("Could not send enrollment data to the login Keychain helper.")
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw RelayFailure("The login Keychain helper could not save both grants.")
        }
    }

    private static func authorize(
        _ client: DesktopOAuthClient, role: MailboxRole, email: String, session: URLSession, callbackPort: UInt16 = 0
    ) async throws -> Credential {
        let listener = try OAuthCallback(port: callbackPort)
        let state = randomURLToken()
        let verifier = randomURLToken()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let url = authorizationURL(client, role: role, email: email, redirectURI: listener.redirectURI,
                                   state: state, challenge: challenge)
        print()
        print("  Open the \(role.name) consent link")
        print("    \(url)")
        fflush(nil)
        let code = try listener.waitForCode(state: state, role: role)

        let request = exchangeRequest(client, redirectURI: listener.redirectURI, code: code, verifier: verifier)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RelayFailure("Could not exchange the \(role.name) consent with Google.")
        }
        guard let http = response as? HTTPURLResponse else {
            throw RelayFailure("Google returned an invalid \(role.name) authorization response.")
        }
        guard http.statusCode == 200 else {
            throw RelayFailure("Google rejected the \(role.name) authorization (HTTP \(http.statusCode)).")
        }
        guard let token = try? JSONDecoder().decode(TokenResponse.self, from: data),
              token.token_type.caseInsensitiveCompare("Bearer") == .orderedSame,
              token.refresh_token_expires_in == nil,
              let refresh = token.refresh_token, !refresh.isEmpty else {
            throw RelayFailure("Google did not return a durable offline grant for the \(role.name).")
        }
        let grant = GmailGrant(accessToken: token.access_token, scopes: Set(token.scope.split(separator: " ").map(String.init)))
        try await GmailAccess.verifyEnrollment(grant, role: role, email: email, session: session)
        print("  Verified the \(role.name) and its requested scope.")
        return Credential(clientID: client.clientID, clientSecret: client.clientSecret, refreshToken: refresh)
    }

    private static func authorizationURL(
        _ client: DesktopOAuthClient, role: MailboxRole, email: String, redirectURI: String,
        state: String, challenge: String
    ) -> String {
        let fields = [
            "client_id": client.clientID, "redirect_uri": redirectURI, "response_type": "code",
            "scope": role.scope.rawValue, "access_type": "offline", "prompt": "consent",
            "state": state, "code_challenge": challenge, "code_challenge_method": "S256", "login_hint": email
        ]
        return "https://accounts.google.com/o/oauth2/v2/auth?\(form(fields))"
    }

    private static func exchangeRequest(
        _ client: DesktopOAuthClient, redirectURI: String, code: String, verifier: String
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form([
            "client_id": client.clientID, "client_secret": client.clientSecret, "redirect_uri": redirectURI,
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier
        ]).utf8)
        return request
    }

    // Offline release check. Never print the request or send it to Google.
    static func verifyClient(_ data: Data) throws {
        let failure = RelayFailure("The build does not match the supplied Desktop client.")
        guard let client = DesktopOAuthClient.configured,
              let expected = (try? JSONDecoder().decode(DesktopOAuthClient.Download.self, from: data))?.installed,
              expected.projectID == client.projectID else { throw failure }
        let redirect = "http://127.0.0.1:1234"
        for role in [MailboxRole.primary, .secondary] {
            let url = authorizationURL(client, role: role, email: "test@example.invalid", redirectURI: redirect,
                                       state: "test", challenge: "test")
            let request = exchangeRequest(client, redirectURI: redirect, code: "test", verifier: "test")
            var body = URLComponents()
            body.percentEncodedQuery = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
            guard URLComponents(string: url)?.queryItems?.contains(URLQueryItem(name: "client_id", value: expected.clientID)) == true,
                  body.queryItems?.contains(URLQueryItem(name: "client_id", value: expected.clientID)) == true,
                  body.queryItems?.contains(URLQueryItem(name: "client_secret", value: expected.clientSecret)) == true else {
                throw failure
            }
        }
    }

    private static func randomURLToken() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func form(_ fields: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted(by: { $0.key < $1.key }).map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
        }.joined(separator: "&")
    }

}
