import Foundation
#if os(macOS)
import Darwin
import SystemConfiguration
#endif

enum LiveDeployment {
    static let serviceUser = "_mailboxrelay"
    static let identityDenied = "Live credentials require the dedicated relay service identity. System Keychain lookup was not attempted."

    struct Evidence: Codable {
        let schemaVersion: Int
        let environment: String
        let observedAt: Date
        let deployment: DeploymentStamp
        let processID: Int32
        let serviceUID: UInt32
        let consoleAtLoginWindow: Bool
        let verifiedScopes: [String: String]
        let profilesVerified: Bool
        let credentialFingerprint: String
    }

    static let scopes = [MailboxRole.primary.rawValue: GmailScope.metadata.rawValue,
                         MailboxRole.secondary.rawValue: GmailScope.modify.rawValue]

    static func requireServiceIdentity() throws {
        #if os(macOS)
        let uid = getuid()
        guard uid != 0, uid == geteuid(),
              let service = getpwnam(serviceUser), service.pointee.pw_uid == uid else {
            throw RelayFailure(identityDenied)
        }
        var limits = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &limits) == 0 else {
            throw RelayFailure("Could not disable core dumps before loading live credentials.")
        }
        #else
        throw RelayFailure("Live Gmail authentication requires macOS.")
        #endif
    }

    static func verify(configuration: RelayConfiguration, configPath: String) async throws {
        guard let stamp = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath) else {
            throw RelayFailure("Deployment verification requires live Gmail configuration.")
        }
        #if os(macOS)
        try requireDaemon()
        let headlessAtStart = atLoginWindow()
        let mailboxes = try await GmailAccess.verify(configuration: configuration)
        guard let fingerprint = mailboxes.credentialFingerprint else {
            throw RelayFailure("Deployment verification requires live Gmail grants.")
        }
        let headless = headlessAtStart && atLoginWindow()
        try printEvidence(Evidence(
            schemaVersion: 2, environment: "live", observedAt: Date(), deployment: stamp,
            processID: getpid(), serviceUID: getuid(), consoleAtLoginWindow: headless,
            verifiedScopes: scopes, profilesVerified: true, credentialFingerprint: fingerprint
        ))
        #endif
    }

    static func requireDaemon() throws {
        guard getppid() == 1 else {
            throw RelayFailure("Run live scheduled operations through the system LaunchDaemon.")
        }
    }

    #if os(macOS)
    private static func atLoginWindow() -> Bool {
        var owner = stat()
        guard lstat("/dev/console", &owner) == 0, owner.st_uid == 0 else { return false }
        let user = SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String?
        return user == nil || user == "loginwindow"
    }
    #endif
}

extension DeploymentStamp {
    static func captureIfLive(configuration: RelayConfiguration, configPath: String) throws -> Self? {
        guard configuration.fixture == nil else { return nil }
        try LiveDeployment.requireServiceIdentity()
        guard configPath == Self.configPath,
              Bundle.main.executableURL?.path == Self.executablePath else {
            throw RelayFailure("Live evidence requires the installed relay executable and configuration.")
        }
        guard let stamp = try? capture(), stamp.configurationSHA256 == configuration.sourceFingerprint else {
            throw RelayFailure("Could not verify the protected relay executable, configuration, LaunchDaemon and boot session.")
        }
        return stamp
    }
}
