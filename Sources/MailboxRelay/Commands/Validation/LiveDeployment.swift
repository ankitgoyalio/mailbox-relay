// LiveDeployment.swift

import Foundation
#if os(macOS)
import Darwin
import SystemConfiguration
#endif

enum LiveDeployment {
    static let serviceUser = "_mailboxrelay"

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
            throw RelayFailure(SystemKeychain.identityDenied)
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
            throw RelayFailure("Run live scheduled operations through launchd.")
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
        if configuration.runAtLogin == true {
            return try LoginDeployment.capture(configuration: configuration, configPath: configPath)
        }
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

enum LoginDeployment {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let directory = home.appendingPathComponent("Library/Application Support/MailboxRelay").path
    static let configPath = directory + "/relay.json"
    static let jobPath = home.appendingPathComponent("Library/LaunchAgents/sh.brew.mailbox-relay.plist").path

    static func requireDesktopUser() throws {
        var limits = rlimit(rlim_cur: 0, rlim_max: 0)
        guard getuid() != 0, getuid() == geteuid(),
              let user = SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String?,
              let account = getpwnam(user), account.pointee.pw_uid == getuid(),
              setrlimit(RLIMIT_CORE, &limits) == 0 else {
            throw RelayFailure("The login relay requires the signed-in desktop account.")
        }
    }

    static func capture(configuration: RelayConfiguration, configPath: String) throws -> DeploymentStamp {
        try requireDesktopUser()
        guard configPath == Self.configPath, configuration.statePath == nil,
              let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              let data = try? readPrivateFile(configPath),
              sha256(data) == configuration.sourceFingerprint,
              let job = try? readOwnedFile(jobPath, forbiddenMode: S_IWGRP | S_IWOTH),
              let plist = try? PropertyListSerialization.propertyList(from: job, options: [], format: nil),
              let arguments = (plist as? [String: Any])?["ProgramArguments"] as? [String],
              let program = arguments.first, Array(arguments.dropFirst()) == ["--config", configPath, "sync"],
              URL(fileURLWithPath: program).resolvingSymlinksInPath().path == executable else {
            throw RelayFailure("Could not verify the login relay configuration and Homebrew LaunchAgent.")
        }
        let stamp = try DeploymentStamp.capture(
            executable: executable, configuration: configPath, job: jobPath, loginUID: getuid()
        )
        guard stamp.configurationSHA256 == configuration.sourceFingerprint, stamp.launchDaemonSHA256 == sha256(job) else {
            throw RelayFailure("The login relay deployment changed during verification.")
        }
        return stamp
    }

    static func readPrivateFile(_ path: String) throws -> Data {
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
            throw RelayFailure("The login relay needs a private account-owned data directory.")
        }
        return try readOwnedFile(path, forbiddenMode: 0o077)
    }

    private static func readOwnedFile(_ path: String, forbiddenMode: mode_t) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw RelayFailure("Could not open a login relay deployment file.") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & forbiddenMode == 0,
              let data = try file.readToEnd() else {
            throw RelayFailure("A login relay deployment file has unsafe permissions.")
        }
        return data
    }
}
