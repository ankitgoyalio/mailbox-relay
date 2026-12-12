// OAuthEnrollment.swift

import CryptoKit
import Darwin
import Foundation

struct DesktopOAuthClient: Decodable {
    private struct Download: Decodable {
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

    static func runAtLogin(primaryPath: String, secondaryPath: String, callbackPort: UInt16) async throws {
        let path = LoginDeployment.configPath
        let configuration = try RelayConfiguration.load(from: path)
        guard configuration.runAtLogin == true, configuration.fixture == nil,
              isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
              let relay = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw RelayFailure("Run login enrollment in an interactive terminal for the installed Homebrew relay.")
        }
        _ = try LoginDeployment.capture(configuration: configuration, configPath: path)
        if (try? GmailAccess.enrolledCredentialFingerprint(login: true)) != nil {
            _ = try await GmailAccess.verify(configuration: configuration)
            print("Both login Keychain grants verified.")
            return
        }
        let primary = try DesktopOAuthClient.load(path: primaryPath, role: .primary)
        let secondary = try DesktopOAuthClient.load(path: secondaryPath, role: .secondary)
        guard primary.projectID != secondary.projectID, primary.clientID != secondary.clientID else {
            throw RelayFailure("Choose a separate Personal mode Desktop client JSON for each mailbox.")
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
        let helper = relay.deletingLastPathComponent().appendingPathComponent("mailbox-relay-keychain")
        try SetupCommand.run(helper.path, ["enroll-login-pair", relay.path], input: JSONEncoder().encode(grants))
        _ = try await GmailAccess.verify(configuration: configuration)
        print("Both login Keychain grants verified.")
    }

    static func run(
        primary: DesktopOAuthClient, primaryEmail: String, secondary: DesktopOAuthClient, secondaryEmail: String
    ) async throws {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            throw RelayFailure("Run setup in an interactive terminal to authorize the mailboxes.")
        }
        let configuration = try SetupInstallation.prepare(primaryEmail: primaryEmail, secondaryEmail: secondaryEmail)
        print("macOS may ask for your Mac administrator password to check grants in the System Keychain.")
        fflush(nil)
        try SetupCommand.run("/usr/bin/sudo", ["-v"])
        try SetupInstallation.checkSystemPreparation()
        if try SetupInstallation.hasEnrolledGrants() {
            print("Both grants are already enrolled. Verifying the mailboxes.")
            try SetupInstallation.verifyAndStart(configuration: configuration)
            return
        }

        var limits = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &limits) == 0 else {
            throw RelayFailure("Could not disable core dumps before requesting live credentials.")
        }
        let session = GmailAccess.makeSession()
        defer { session.finishTasksAndInvalidate() }
        let primary = try await authorize(primary, role: .primary, email: primaryEmail, session: session)
        let secondary = try await authorize(secondary, role: .secondary, email: secondaryEmail, session: session)

        print("macOS may ask again for administrator access to save both grants in the System Keychain.")
        fflush(nil)
        try SetupCommand.run("/usr/bin/sudo", ["-v"])
        let data = try JSONEncoder().encode(["primary": primary, "secondary": secondary])
        try SetupCommand.run("/usr/bin/sudo", ["-n", SetupInstallation.helper, "enroll-pair"], input: data)
        try SetupInstallation.verifyAndStart(configuration: configuration)
    }

    private static func authorize(
        _ client: DesktopOAuthClient, role: MailboxRole, email: String, session: URLSession, callbackPort: UInt16 = 0
    ) async throws -> Credential {
        let listener = try OAuthCallback(port: callbackPort)
        let state = randomURLToken()
        let verifier = randomURLToken()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let fields = [
            "client_id": client.clientID, "redirect_uri": listener.redirectURI, "response_type": "code",
            "scope": role.scope.rawValue, "access_type": "offline", "prompt": "consent",
            "state": state, "code_challenge": challenge, "code_challenge_method": "S256", "login_hint": email
        ]
        print()
        print("  Open the \(role.name) consent link")
        print("    https://accounts.google.com/o/oauth2/v2/auth?\(form(fields))")
        fflush(nil)
        let code = try listener.waitForCode(state: state, role: role)

        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form([
            "client_id": client.clientID, "client_secret": client.clientSecret, "redirect_uri": listener.redirectURI,
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier
        ]).utf8)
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
