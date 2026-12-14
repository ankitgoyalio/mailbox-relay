// LiveDeployment.swift

import Foundation
#if os(macOS)
import Darwin
import SystemConfiguration
#endif

enum LiveDeployment {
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
        let reconnectEvidence: String?
        let credentialFingerprint: String
    }

    static let scopes = [MailboxRole.primary.rawValue: GmailScope.metadata.rawValue,
                         MailboxRole.secondary.rawValue: GmailScope.modify.rawValue]

    @discardableResult
    static func verify(configuration: RelayConfiguration, configPath: String, log: OperationalLog? = nil, reconnectEvidence: String? = nil) async throws -> VerifiedMailboxes {
        guard let stamp = try DeploymentStamp.captureIfLive(configuration: configuration, configPath: configPath) else {
            throw RelayFailure("Deployment verification requires live Gmail configuration.")
        }
        #if os(macOS)
        try requireLaunchdParent()
        let mailboxes = try await GmailAccess.verify(configuration: configuration, inventoryConfigPath: configPath)
        guard let fingerprint = mailboxes.credentialFingerprint else {
            throw RelayFailure("Deployment verification requires live Gmail grants.")
        }
        try LoginDeployment.requireDesktopUser()
        try printEvidence(Evidence(
            schemaVersion: 2, environment: "live", observedAt: Date(), deployment: stamp,
            processID: getpid(), serviceUID: getuid(), consoleAtLoginWindow: false,
            verifiedScopes: scopes, profilesVerified: true, reconnectEvidence: reconnectEvidence, credentialFingerprint: fingerprint
        ), log: log)
        return mailboxes
        #endif
    }

    static func requireLaunchdParent() throws {
        guard getppid() == 1 else {
            throw RelayFailure("Run live scheduled operations through launchd.")
        }
    }
}

extension DeploymentStamp {
    static func captureIfLive(configuration: RelayConfiguration, configPath: String) throws -> Self? {
        guard configuration.fixture == nil else { return nil }
        return try LoginDeployment.capture(configuration: configuration, configPath: configPath)
    }
}

enum LoginDeployment {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let baseDirectory = home.appendingPathComponent("Library/Application Support/MailboxRelay").path
    static let directory = baseDirectory + RelayBuild.resourceSuffix
    static let configPath = directory + "/relay.json"
    static let label = "sh.brew.mbrelay" + RelayBuild.suffix
    static let jobPath = home.appendingPathComponent("Library/LaunchAgents/\(label).plist").path

    static func isInstalledPath(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
        return [baseDirectory, baseDirectory + "-dev", baseDirectory + "-production"].contains { directory in
            path == directory.lowercased() || path.hasPrefix(directory.lowercased() + "/")
        }
    }

    static func requireConfiguration(_ configuration: RelayConfiguration, path: String) throws {
        guard configuration.runAtLogin == true, path == configPath, configuration.statePath == nil,
              configuration.environment == RelayBuild.environment else {
            throw RelayFailure("Live Gmail requires the installed Homebrew configuration for this environment.")
        }
    }

    static func verifyInstallation() throws {
        guard let relay = RelayBuild.verifiedRelay(),
              Bundle.main.executableURL?.resolvingSymlinksInPath().path == relay.path else {
            throw RelayFailure("Expected a matching signed relay and Keychain helper for this environment.")
        }
    }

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
        try requireConfiguration(configuration, path: configPath)
        try requireDesktopUser()
        try verifyInstallation()
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              let data = try? readPrivateFile(configPath),
              sha256(data) == configuration.sourceFingerprint,
              let job = try? verifiedJob(at: jobPath, executable: executable, configuration: configPath) else {
            throw RelayFailure("Could not verify the login relay configuration and Homebrew LaunchAgent.")
        }
        return try DeploymentStamp.capture(executable: executable, configuration: data, job: job)
    }

    private static func verifiedJob(at path: String, executable: String, configuration: String) throws -> Data {
        guard let job = try? readOwnedFile(path, forbiddenMode: S_IWGRP | S_IWOTH),
              let plist = try? PropertyListSerialization.propertyList(from: job, options: [], format: nil),
              let jobInfo = plist as? [String: Any], jobInfo["Label"] as? String == label,
              jobInfo["Program"] == nil,
              jobInfo["StandardOutPath"] == nil,
              jobInfo["StandardErrorPath"] == nil,
              let arguments = jobInfo["ProgramArguments"] as? [String],
              let program = arguments.first, Array(arguments.dropFirst()) == ["--config", configuration, "sync"],
              URL(fileURLWithPath: program).resolvingSymlinksInPath().path == executable else {
            throw RelayFailure("Could not verify the Homebrew LaunchAgent.")
        }
        return job
    }

    static func readPrivateFile(_ path: String) throws -> Data {
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
            throw RelayFailure("The login relay needs a private account-owned data directory.")
        }
        return try readOwnedFile(path, forbiddenMode: 0o077)
    }

    static func readOwnedFile(_ path: String, forbiddenMode: mode_t) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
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

extension LoginDeployment {
    struct Homebrew {
        private let unsafe = RelayFailure("Unsafe Homebrew installation path.")
        let directory: URL
        let brew: URL
        let fixtureRoot: URL?
        let relay: URL

        init(fixtureRoot: URL? = nil) throws {
            self.fixtureRoot = fixtureRoot
            if let fixtureRoot {
                guard let resolved = realpath(fixtureRoot.path, nil) else { throw unsafe }
                defer { free(resolved) }
                let root = URL(fileURLWithPath: String(cString: resolved))
                guard root.deletingLastPathComponent().resolvingSymlinksInPath().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
                      UUID(uuidString: root.lastPathComponent) != nil else { throw unsafe }
                directory = root.appendingPathComponent("MailboxRelay" + RelayBuild.resourceSuffix)
                relay = root.appendingPathComponent("mbrelay")
                brew = root.appendingPathComponent("brew")
                var info = stat()
                guard lstat(brew.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_nlink == 1, info.st_uid == getuid() else { throw unsafe }
            } else {
                try LoginDeployment.requireDesktopUser()
                try LoginDeployment.verifyInstallation()
                directory = URL(fileURLWithPath: LoginDeployment.directory)
                guard let relay = Bundle.main.executableURL?.resolvingSymlinksInPath() else { throw unsafe }
                self.relay = relay
                let rack = relay.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                let cellar = rack.deletingLastPathComponent()
                guard relay.deletingLastPathComponent().lastPathComponent == "libexec",
                      rack.lastPathComponent == RelayBuild.command, cellar.lastPathComponent == "Cellar" else {
                    throw RelayFailure("Run this command from the installed Homebrew command.")
                }
                brew = cellar.deletingLastPathComponent().appendingPathComponent("bin/brew")
            }
        }

        func prepare(addresses: () throws -> (String, String)) throws {
            if try jobExists() {
                try verifyJob()
            } else if try isRegistered() {
                throw unsafe
            }
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw unsafe }
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw unsafe }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw unsafe }
            if fstatat(fd, "relay.json", &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT, try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
                    throw RelayFailure("Restore the missing relay configuration or finish uninstall before setup.")
                }
                let (primary, secondary) = try addresses()
                var config: [String: Any] = [
                    "primaryEmail": primary, "secondaryEmail": secondary,
                    "environment": RelayBuild.environment, "runAtLogin": true
                ]
                #if DEBUG && !MBRELAY_CONFIGURED
                if fixtureRoot != nil {
                    guard let origin = ProcessInfo.processInfo.environment["MBRELAY_FIXTURE_URL"] else { throw unsafe }
                    config["fixture"] = ["baseURL": origin]
                    config.removeValue(forKey: "runAtLogin")
                }
                #endif
                let data = try JSONSerialization.data(withJSONObject: config)
                let file = openat(fd, "relay.json", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard file >= 0 else { throw unsafe }
                let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
                try handle.write(contentsOf: data)
                try handle.close()
            }
            let path = directory.appendingPathComponent("relay.json").path
            let configuration = try RelayConfiguration.load(from: path)
            guard (configuration.fixture != nil) == (fixtureRoot != nil) else { throw unsafe }
            if try !isRegistered() { try run(["services", "start"]) }
            try verifyJob()
            guard try isRegistered() else { throw RelayFailure("Homebrew did not register the login service. Retry setup.") }
        }

        private var serviceTarget: String { "gui/\(getuid())/\(LoginDeployment.label)" }

        func requestInitialIndexing() {
            do {
                try requestSync(indexingOnly: true)
            } catch {
                print("Could not start indexing immediately. The login service will retry on its regular schedule.")
            }
        }

        func requestSync(indexingOnly: Bool = false) throws {
            let path = directory.appendingPathComponent("relay.json").path
            let configuration = try RelayConfiguration.load(from: path)
            guard (configuration.fixture != nil) == (fixtureRoot != nil) else { throw unsafe }
            if indexingOnly {
                let status = try RelayState.readStatus(configuration: configuration, configPath: path)
                guard status.indexingID != nil, !status.blocksSync, status.progress.historyGap == nil else { return }
            }
            try RelayState.withIdleRelay(configuration: configuration, configPath: path) {
                try verifyJob()
                let status = try ScheduledSync.status(configuration: configuration, configPath: path)
                if indexingOnly, status.indexingID == nil { return }
                if status.blocksSync { throw RelayFailure(status.pause ?? "Finish reconnect or disconnect before syncing.") }
                if status.progress.historyGap != nil { throw RelayFailure("Sync paused. Review the history gap before recovery.") }
                try kickstart()
                if indexingOnly { return }
                print("Requested a LaunchAgent run. Check progress with \(RelayBuild.command) status.")
                if status.activation == nil || status.pause != nil || status.rejectedGrant != nil {
                    print("Writes remain paused. \(status.pause ?? "Check mailbox authentication and activation approval.")")
                }
            }
        }

        private func kickstart() throws {
            let task = Process()
            task.executableURL = fixtureRoot?.appendingPathComponent("launchctl") ?? URL(fileURLWithPath: "/bin/launchctl")
            task.currentDirectoryURL = fixtureRoot ?? LoginDeployment.home
            task.arguments = ["kickstart", serviceTarget]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            let failure = RelayFailure("Could not request sync. Check the Homebrew service for \(RelayBuild.command).")
            do { try task.run() } catch { throw failure }
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw failure }
        }

        func isRegistered() throws -> Bool {
            if fixtureRoot != nil { return try jobExists() }
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            check.arguments = ["print", serviceTarget]
            check.standardOutput = FileHandle.nullDevice
            check.standardError = FileHandle.nullDevice
            try check.run()
            check.waitUntilExit()
            return check.terminationStatus == 0
        }

        func run(_ arguments: [String]) throws {
            let task = Process()
            task.executableURL = brew
            let command = arguments + [RelayBuild.command]
            task.arguments = command
            task.currentDirectoryURL = fixtureRoot ?? LoginDeployment.home
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            task.environment = ProcessInfo.processInfo.environment.merging([
                "HOMEBREW_NO_ANALYTICS": "1", "HOMEBREW_NO_AUTOREMOVE": "1", "HOMEBREW_NO_AUTO_UPDATE": "1"
            ]) { _, new in new }
            let retry = arguments.last == "start" ? "setup" : "uninstall"
            let failure = RelayFailure("Homebrew could not complete \(command.joined(separator: " ")). Retry \(retry).")
            do { try task.run() } catch { throw failure }
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw failure }
        }

        var job: String {
            if fixtureRoot == nil { return LoginDeployment.jobPath }
            return directory.deletingLastPathComponent().appendingPathComponent(LoginDeployment.label + ".plist").path
        }

        func jobExists() throws -> Bool {
            var info = stat()
            if lstat(job, &info) == 0 { return true }
            guard errno == ENOENT else { throw unsafe }
            return false
        }

        func verifyJob() throws {
            _ = try LoginDeployment.verifiedJob(at: job, executable: relay.resolvingSymlinksInPath().path,
                                                configuration: directory.resolvingSymlinksInPath().appendingPathComponent("relay.json").path)
        }
    }
}
