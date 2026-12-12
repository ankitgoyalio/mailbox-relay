// OAuthEnrollment.swift

import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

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

    private struct Credential: Codable {
        let clientID: String
        let clientSecret: String
        let refreshToken: String
    }

    static func runAtLogin(paths: (String, String)?, callbackPort: UInt16, roles: [MailboxRole]? = nil, setup: Bool = false) async throws {
        if roles != nil, DesktopOAuthClient.configured == nil {
            throw RelayFailure("Reconnect requires a build configured with a Desktop client.")
        }
        print(grantNotice)
        let requirement = RelayFailure("Run login enrollment in an interactive terminal for the installed Homebrew relay.")
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            throw requirement
        }
        if setup { try SetupWizard.prepareInstallation(LoginDeployment.Homebrew()) }
        let path = LoginDeployment.configPath
        let configuration = try RelayConfiguration.load(from: path)
        guard configuration.runAtLogin == true, configuration.fixture == nil,
              let relay = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw requirement
        }
        _ = try LoginDeployment.capture(configuration: configuration, configPath: path)
        _ = try RelayState.readStatus(configuration: configuration, configPath: path)
        if roles == nil, (try? GmailAccess.enrolledCredentialFingerprint()) != nil {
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
        let grants = try await collectGrants(
            primary, secondary, configuration: configuration, callbackPort: callbackPort, roles: roles ?? MailboxRole.allCases
        )
        let helper = relay.deletingLastPathComponent().appendingPathComponent(RelayBuild.helperName)
        try await RelayState.withEnrollment(configuration: configuration, configPath: path, roles: roles) {
            _ = try LoginDeployment.capture(configuration: configuration, configPath: path)
            if roles != nil {
                try replaceGrants(grants, helper: helper, relay: relay)
            } else {
                try saveGrants(JSONEncoder().encode(grants), helper: helper, relay: relay)
            }
        }
        if roles != nil {
            print(nextSteps)
            return
        }
        _ = try await GmailAccess.verify(configuration: configuration)
        print("Both login Keychain grants verified.")
        print(nextSteps)
    }

    static let grantNotice = RelayBuild.allowsTemporaryGrants
        ? """
            Warning: External Testing Gmail authorizations expire seven days after each account consents, even if Google omits the lifetime.
            Testing grants cannot establish production durability. To approve temporary grants in development, set temporaryGrantsAccepted to true and durableGrantsVerified to false.
            """
        : "Before approving sync, verify grant durability independently. A missing refresh token lifetime does not prove durability."

    private static let saveFailure = RelayFailure("Mailbox Relay could not save both grants. Writes remain paused.")
    private static let nextSteps = "Writes remain paused until scheduled authentication, live pairing validation and explicit activation approval."

    #if DEBUG && !MBRELAY_CONFIGURED
    // Never use installed clients, the login Keychain or a real browser in fixture mode.
    static func runFixture(configuration: RelayConfiguration, configPath: String, roles: [MailboxRole]? = nil) async throws {
        guard let fixture = configuration.fixture, configuration.runAtLogin != true else {
            throw RelayFailure("Setup with --config requires a loopback fixture.")
        }
        print(grantNotice)
        if roles != nil { _ = try RelayState.readStatus(configuration: configuration, configPath: configPath) }
        let client = DesktopOAuthClient(projectID: "fixture", clientID: "fixture-client", clientSecret: "fixture-secret")
        let grants = try await collectGrants(client, client, configuration: configuration, callbackPort: 0, roles: roles ?? MailboxRole.allCases)
        let session = GmailAccess.makeSession()
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: fixture.baseURL.appendingPathComponent("enroll-login-pair"))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(grants)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try await RelayState.withEnrollment(configuration: configuration, configPath: configPath, roles: roles) {
            let (_, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 204 else {
                throw saveFailure
            }
        }
        print(nextSteps)
    }
    #endif

    private static func collectGrants(
        _ primary: DesktopOAuthClient, _ secondary: DesktopOAuthClient,
        configuration: RelayConfiguration, callbackPort: UInt16, roles: [MailboxRole] = MailboxRole.allCases
    ) async throws -> [String: Credential] {
        if roles.contains(.primary) {
            print("Primary mailbox (\(configuration.primaryEmail)): read message metadata and read status (gmail.metadata).")
        }
        if roles.contains(.secondary) {
            print("Secondary mailbox (\(configuration.secondaryEmail)): update read status on paired messages (gmail.modify).")
        }
        print("Confirm each account in your browser. Cancel consent to stop before saving.")
        let session = GmailAccess.makeSession()
        defer { session.finishTasksAndInvalidate() }
        do {
            var grants: [String: Credential] = [:]
            for role in roles {
                grants[role.rawValue] = try await authorize(
                    role == .primary ? primary : secondary, role: role,
                    email: role == .primary ? configuration.primaryEmail : configuration.secondaryEmail,
                    session: session, callbackPort: callbackPort, fixture: configuration.fixture
                )
            }
            guard Set(grants.values.map(\.refreshToken)).count == roles.count else {
                throw RelayFailure("The Primary mailbox and Secondary mailbox require separate refresh tokens.")
            }
            return grants
        } catch let failure as RelayFailure {
            throw RelayFailure("\(failure.message) No grants were saved.")
        } catch {
            throw RelayFailure("Could not complete authorization. No grants were saved.")
        }
    }

    // Only the signed relay can read existing items. Keep their ACLs intact and
    // use the separately signed helper only for items that need to be created.
    private static func replaceGrants(_ grants: [String: Credential], helper: URL, relay: URL) throws {
        let keychain = try LoginKeychain.openWithoutInteraction()
        var previous: [String: Data] = [:]
        var missing: [String: Credential] = [:]
        for role in MailboxRole.allCases {
            let account = role.rawValue
            do {
                let original = try LoginKeychain.read(account: account, in: keychain)
                if grants[account] != nil {
                    previous[account] = original
                } else {
                    let retained = try JSONDecoder().decode(Credential.self, from: original)
                    guard !grants.values.contains(where: { $0.refreshToken == retained.refreshToken }) else {
                        throw RelayFailure("The mailboxes require separate refresh tokens.")
                    }
                }
            } catch let error as LoginKeychain.Failure where error.status == errSecItemNotFound {
                missing[account] = grants[account]
            }
        }
        var updated: [String] = []
        do {
            for account in previous.keys {
                try LoginKeychain.update(account: account, data: JSONEncoder().encode(grants[account]), in: keychain)
                updated.append(account)
            }
            if !missing.isEmpty {
                try saveGrants(JSONEncoder().encode(missing), helper: helper, relay: relay)
            }
        } catch {
            for account in updated {
                if let original = previous[account] {
                    try LoginKeychain.update(account: account, data: original, in: keychain)
                }
            }
            throw saveFailure
        }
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
            throw saveFailure
        }
    }

    private static func authorize(
        _ client: DesktopOAuthClient, role: MailboxRole, email: String, session: URLSession,
        callbackPort: UInt16, fixture: FixtureConfiguration?
    ) async throws -> Credential {
        let listener = try OAuthCallback(port: callbackPort)
        let state = randomURLToken()
        let verifier = randomURLToken()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let url = authorizationURL(client, role: role, email: email, redirectURI: listener.redirectURI,
                                   state: state, challenge: challenge, origin: fixture?.baseURL)
        print("  Authorize the \(role.name) in your browser.")
        fflush(nil)
        if fixture != nil {
            #if DEBUG && !MBRELAY_CONFIGURED
            let (_, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw RelayFailure("Could not open fixture consent.")
            }
            #else
            throw RelayFailure("Fixture consent is unavailable.")
            #endif
        } else if callbackPort != 0 || DesktopOAuthClient.configured == nil {
            // Preserve manual enrollment and explicit SSH port forwarding.
            print("    \(url.absoluteString)")
            fflush(nil)
        } else {
            guard NSWorkspace.shared.open(url) else {
                throw RelayFailure("Could not open the system browser for the \(role.name).")
            }
        }
        let code = try listener.waitForCode(state: state, role: role)

        let request = exchangeRequest(client, redirectURI: listener.redirectURI, code: code, verifier: verifier,
                                      origin: fixture?.baseURL)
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
              let refresh = token.refresh_token, !refresh.isEmpty else {
            throw RelayFailure("Google did not return an offline grant for the \(role.name).")
        }
        if !RelayBuild.allowsTemporaryGrants, token.refresh_token_expires_in != nil {
            throw RelayFailure("Production cannot use a time-limited refresh token for the \(role.name).")
        }
        let grant = GmailGrant(accessToken: token.access_token, scopes: Set(token.scope.split(separator: " ").map(String.init)))
        try await GmailAccess.verifyEnrollment(
            grant, role: role, email: email, session: session,
            baseURL: fixture?.baseURL ?? URL(string: "https://gmail.googleapis.com")!
        )
        print("  Verified the \(role.name) and its requested scope.")
        return Credential(clientID: client.clientID, clientSecret: client.clientSecret, refreshToken: refresh)
    }

    private static func authorizationURL(
        _ client: DesktopOAuthClient, role: MailboxRole, email: String, redirectURI: String,
        state: String, challenge: String, origin: URL? = nil
    ) -> URL {
        let fields = [
            "client_id": client.clientID, "redirect_uri": redirectURI, "response_type": "code",
            "scope": role.scope.rawValue, "access_type": "offline", "prompt": "consent",
            "state": state, "code_challenge": challenge, "code_challenge_method": "S256", "login_hint": email
        ]
        let base = origin ?? URL(string: "https://accounts.google.com")!
        return URL(string: "/o/oauth2/v2/auth?\(form(fields))", relativeTo: base)!.absoluteURL
    }

    private static func exchangeRequest(
        _ client: DesktopOAuthClient, redirectURI: String, code: String, verifier: String, origin: URL? = nil
    ) -> URLRequest {
        var request = URLRequest(url: (origin ?? URL(string: "https://oauth2.googleapis.com")!).appendingPathComponent("token"))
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
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "client_id", value: expected.clientID)) == true,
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
