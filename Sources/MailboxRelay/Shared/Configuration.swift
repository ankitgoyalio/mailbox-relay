// Configuration.swift

import Foundation

struct RelayFailure: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

enum MailboxRole: String, CaseIterable, Codable, Sendable {
    case primary
    case secondary

    var name: String {
        switch self {
            case .primary: "Primary mailbox"

            case .secondary: "Secondary mailbox"
        }
    }

    var scope: GmailScope {
        switch self {
            case .primary: .metadata

            case .secondary: .modify
        }
    }
}

enum GmailScope: String, Sendable {
    case metadata = "https://www.googleapis.com/auth/gmail.metadata"
    case modify = "https://www.googleapis.com/auth/gmail.modify"

    var name: String {
        switch self {
            case .metadata: "gmail.metadata"

            case .modify: "gmail.modify"
        }
    }
}

struct GmailGrant: Decodable, Sendable {
    let accessToken: String
    let scopes: Set<String>
}

protocol GmailGrantProvider: Sendable {
    // Report scopes granted by OAuth, so verification can enforce least privilege.
    func grant(for role: MailboxRole) async throws -> GmailGrant
}

struct FixtureConfiguration: Decodable, GmailGrantProvider {
    let baseURL: URL
    let primary: GmailGrant?
    let secondary: GmailGrant?
    let now: Date?
    #if DEBUG && !MBRELAY_CONFIGURED
    let inventoryDeployment: DeploymentStamp?
    let refresh: Bool
    #endif

    private enum CodingKeys: String, CodingKey {
        case baseURL, primary, secondary, now, refresh, inventoryDeployment
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let address = try values.decode(String.self, forKey: .baseURL)
        guard let url = URLComponents(string: address),
              url.scheme == "http",
              url.host == "127.0.0.1" || url.host == "[::1]" || url.host == "::1",
              let port = url.port, (1...65535).contains(port),
              url.user == nil, url.password == nil,
              url.percentEncodedPath.isEmpty || url.percentEncodedPath == "/",
              url.query == nil, url.fragment == nil,
              let baseURL = url.url else {
            throw RelayFailure("Fixture Gmail baseURL must be a loopback HTTP origin with an explicit port (127.0.0.1 or [::1]).")
        }
        self.baseURL = baseURL
        #if DEBUG && !MBRELAY_CONFIGURED
        inventoryDeployment = try values.decodeIfPresent(DeploymentStamp.self, forKey: .inventoryDeployment)
        refresh = try values.decodeIfPresent(Bool.self, forKey: .refresh) ?? false
        #endif
        primary = try values.decodeIfPresent(GmailGrant.self, forKey: .primary)
        secondary = try values.decodeIfPresent(GmailGrant.self, forKey: .secondary)
        if let value = try values.decodeIfPresent(String.self, forKey: .now) {
            guard let date = (try? Date(value, strategy: .iso8601))
                ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) else {
                throw RelayFailure("Fixture now must be an ISO 8601 timestamp.")
            }
            now = date
        } else {
            now = nil
        }
    }

    func grant(for role: MailboxRole) async throws -> GmailGrant {
        let grant = switch role {
            case .primary: primary

            case .secondary: secondary
        }
        guard let grant else {
            throw RelayFailure("Missing grant for the \(role.name).")
        }
        return grant
    }
}

struct RelayConfiguration: Decodable, Sendable {
    let primaryEmail: String
    let secondaryEmail: String
    let fixture: FixtureConfiguration?
    let statePath: String?
    let runAtLogin: Bool?
    let environment: String?
    private(set) var sourceFingerprint: String? = nil

    private enum CodingKeys: String, CodingKey {
        case primaryEmail, secondaryEmail, fixture, statePath, runAtLogin, environment
    }

    func email(for role: MailboxRole) -> String {
        switch role {
            case .primary: primaryEmail

            case .secondary: secondaryEmail
        }
    }

    static func load(from path: String) throws -> Self {
        let url = URL(fileURLWithPath: path)
        let installed = path == LoginDeployment.configPath
        guard installed || !LoginDeployment.isInstalledPath(url) else {
            throw RelayFailure("Choose the installed Homebrew configuration for this environment.")
        }
        let data: Data
        do {
            data = try installed ? LoginDeployment.readPrivateFile(path) : Data(contentsOf: url)
        } catch {
            throw RelayFailure("Could not read the configuration file. Check its path and permissions.")
        }

        var configuration: Self
        do {
            configuration = try JSONDecoder().decode(Self.self, from: data)
        } catch let failure as RelayFailure {
            throw failure
        } catch {
            throw RelayFailure("Invalid configuration. Check primaryEmail, secondaryEmail, statePath, and the fixture grant fields.")
        }

        if installed {
            guard configuration.fixture == nil else {
                throw RelayFailure("The installed deployment configuration requires live Gmail.")
            }
            try LoginDeployment.requireConfiguration(configuration, path: path)
        }
        if let environment = configuration.environment, environment != RelayBuild.environment {
            throw RelayFailure("This configuration belongs to a different relay environment.")
        }
        try validateMailboxAddresses(primary: configuration.primaryEmail, secondary: configuration.secondaryEmail)

        if let path = configuration.statePath, path.isEmpty || path.utf8.contains(0) {
            throw RelayFailure("Configure a valid relay statePath.")
        }
        configuration.sourceFingerprint = sha256(data)
        return configuration
    }

    static func validateMailboxAddresses(primary: String, secondary: String) throws {
        for (role, email) in [(MailboxRole.primary, primary), (.secondary, secondary)] {
            let parts = email.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
                  email.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw RelayFailure("Configure a valid email address for the \(role.name).")
            }
        }
        guard primary.caseInsensitiveCompare(secondary) != .orderedSame else {
            throw RelayFailure("Configure distinct email addresses for the Primary mailbox and Secondary mailbox.")
        }
    }
}
