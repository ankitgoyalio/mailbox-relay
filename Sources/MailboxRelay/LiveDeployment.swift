import Foundation
#if os(macOS)
import Darwin
import SystemConfiguration
#endif

enum LiveDeployment {
    static let serviceUser = "_mailboxrelay"
    static let identityDenied = "Live credentials require the dedicated relay service identity. System Keychain lookup was not attempted."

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
        guard getppid() == 1 else {
            throw RelayFailure("Run deployment verification through the system LaunchDaemon.")
        }
        let headlessAtStart = atLoginWindow()
        _ = try await GmailAccess.verify(configuration: configuration)
        let headless = headlessAtStart && atLoginWindow()
        struct Evidence: Encodable {
            let schemaVersion = 1
            let environment = "live"
            let observedAt = Date()
            let deployment: DeploymentStamp
            let processID = getpid()
            let serviceUID = getuid()
            let consoleAtLoginWindow: Bool
            let verifiedScopes = [MailboxRole.primary.rawValue: GmailScope.metadata.rawValue,
                                  MailboxRole.secondary.rawValue: GmailScope.modify.rawValue]
            let profilesVerified = true
        }
        try printEvidence(Evidence(deployment: stamp, consoleAtLoginWindow: headless))
        #endif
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
        do {
            return try capture()
        } catch {
            throw RelayFailure("Could not fingerprint the installed relay deployment and boot session.")
        }
    }
}
