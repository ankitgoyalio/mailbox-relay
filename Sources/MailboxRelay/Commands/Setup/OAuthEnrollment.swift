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

    static func runAtLogin(callbackPort: UInt16, roles: [MailboxRole]? = nil, setup: Bool = false) async throws {
        print(grantNotice)
        guard let client = DesktopOAuthClient.configured else {
            throw RelayFailure("Install a configured Homebrew build. Contributors can supply one Desktop client for both mailboxes using Deployment/build.py.")
        }
        if setup { print("This build includes one Desktop client for both mailboxes.") }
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
        let status = try RelayState.readStatus(configuration: configuration, configPath: path)
        if setup, try await verifyExistingSetup(status, configuration: configuration, configPath: path) { return }
        if roles == nil, (try? GmailAccess.enrolledCredentialFingerprint()) != nil {
            let verified = try await GmailAccess.verify(configuration: configuration)
            print("Both login Keychain grants verified.")
            if setup {
                try await RelayState.withExclusiveAccess(configuration: configuration, configPath: path) { state in
                    try state.scheduleIndexing(at: verified.primaryProfile.historyId)
                }
                try reportSetup(configuration: configuration, configPath: path)
            }
            return
        }
        let (grants, checkpoint) = try await collectGrants(
            client, configuration: configuration, callbackPort: callbackPort, roles: roles ?? MailboxRole.allCases
        )
        let helper = relay.deletingLastPathComponent().appendingPathComponent(RelayBuild.helperName)
        try await RelayState.withEnrollment(configuration: configuration, configPath: path, roles: roles, setupCheckpoint: setup ? checkpoint : nil) {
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
        if setup {
            try reportSetup(configuration: configuration, configPath: path)
        } else {
            print(nextSteps)
        }
    }

    static let grantNotice = RelayBuild.allowsTemporaryGrants
        ? """
            Warning: External Testing Gmail authorizations expire seven days after each account consents, even if Google omits the lifetime.
            Testing grants cannot establish production durability. To approve temporary grants in development, set temporaryGrantsAccepted to true and durableGrantsVerified to false.
            """
        : "Before approving sync, verify grant durability independently. A missing refresh token lifetime does not prove durability."

    private static let saveFailure = RelayFailure("Mailbox Relay could not save both grants. Writes remain paused.")
    private static let backgroundNotice = "You can close this terminal. The login service will index both mailboxes in the background."
    private static let nextSteps = "Writes remain paused until scheduled authentication, live pairing validation and explicit activation approval."

    private static func reportSetup(configuration: RelayConfiguration, configPath: String) throws {
        let status = try ScheduledSync.status(configuration: configuration, configPath: configPath)
        if status.indexingID != nil, status.progress.historyGap == nil, !status.blocksSync {
            print(backgroundNotice)
            print(nextSteps)
        } else {
            printSetupStatus(status)
        }
    }

    private static func verifyExistingSetup(
        _ previous: RelayStatus, configuration: RelayConfiguration, configPath: String
    ) async throws -> Bool {
        guard !previous.blocksSync,
              previous.activation != nil || previous.indexingID != nil || !previous.indexingProgress.isEmpty ||
              previous.awaitingApproval || previous.progress.historyGap != nil else { return false }
        _ = try await GmailAccess.verify(configuration: configuration)
        // Verification may take long enough for the login service to finish indexing.
        print("Both Gmail accounts verified. Mailbox Relay is already configured.")
        try printSetupStatus(ScheduledSync.status(configuration: configuration, configPath: configPath))
        return true
    }

    private static func printSetupStatus(_ status: RelayStatus) {
        print(status.syncDescription)
        if status.progress.historyGap != nil {
            print(GapRecovery.guidance)
        } else if let role = status.rejectedGrant {
            print(RejectedGrant(role: role).localizedDescription)
        } else if status.indexingID != nil {
            print("You can close this terminal. Check progress with \(RelayBuild.command) status.")
        } else if let pause = status.pause, status.activation != nil || status.awaitingApproval || status.blocksSync {
            print(pause)
            if status.activation != nil, !status.awaitingApproval, !status.blocksSync {
                print("Repeat scheduled authentication and mailbox validation, then renew activation approval.")
            }
        }
    }

    #if DEBUG && !MBRELAY_CONFIGURED
    // Never use installed clients, the login Keychain or a real browser in fixture mode.
    static func runFixture(configuration: RelayConfiguration, configPath: String, roles: [MailboxRole]? = nil) async throws {
        guard let fixture = configuration.fixture, configuration.runAtLogin != true else {
            throw RelayFailure("Setup with --config requires a loopback fixture.")
        }
        print(grantNotice)
        let status = try RelayState.readStatus(configuration: configuration, configPath: configPath)
        if roles == nil, try await verifyExistingSetup(status, configuration: configuration, configPath: configPath) { return }
        let client = DesktopOAuthClient(projectID: "fixture", clientID: "fixture-client", clientSecret: "fixture-secret")
        let (grants, checkpoint) = try await collectGrants(client, configuration: configuration, callbackPort: 0, roles: roles ?? MailboxRole.allCases)
        let session = GmailAccess.makeSession()
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: fixture.baseURL.appendingPathComponent("enroll-login-pair"))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(grants)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try await RelayState.withEnrollment(configuration: configuration, configPath: configPath, roles: roles, setupCheckpoint: roles == nil ? checkpoint : nil) {
            let (_, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 204 else {
                throw saveFailure
            }
        }
        if roles == nil {
            try reportSetup(configuration: configuration, configPath: configPath)
        } else {
            print(nextSteps)
        }
    }
    #endif

    private static func collectGrants(
        _ client: DesktopOAuthClient,
        configuration: RelayConfiguration, callbackPort: UInt16, roles: [MailboxRole] = MailboxRole.allCases
    ) async throws -> ([String: Credential], String?) {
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
            var checkpoint: String?
            for role in roles {
                let (credential, profile) = try await authorize(
                    client, role: role,
                    email: role == .primary ? configuration.primaryEmail : configuration.secondaryEmail,
                    session: session, callbackPort: callbackPort, fixture: configuration.fixture
                )
                grants[role.rawValue] = credential
                if role == .primary { checkpoint = profile.historyId }
            }
            guard Set(grants.values.map(\.refreshToken)).count == roles.count else {
                throw RelayFailure("The Primary mailbox and Secondary mailbox require separate refresh tokens.")
            }
            return (grants, checkpoint)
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
    ) async throws -> (Credential, GmailProfile) {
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
        } else if callbackPort != 0 {
            // Print the consent URL for explicit SSH port forwarding.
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
        let profile = try await GmailAccess.verifyEnrollment(
            grant, role: role, email: email, session: session,
            baseURL: fixture?.baseURL ?? URL(string: "https://gmail.googleapis.com")!
        )
        print("  Verified the \(role.name) and its requested scope.")
        return (Credential(clientID: client.clientID, clientSecret: client.clientSecret, refreshToken: refresh), profile)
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
