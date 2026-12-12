// SetupInstallation.swift

import Darwin
import Foundation

enum SetupInstallation {
    static let helper = DeploymentStamp.directory + "/mailbox-relay-keychain"
    private static let daemonName = "io.ankitgoyal.mailbox-relay"
    private static let statePath = "/var/db/mailbox-relay/relay.sqlite3"
    private static let approvalPath = DeploymentStamp.directory + "/sync-approval.json"

    private struct LiveConfiguration: Encodable {
        let primaryEmail: String
        let secondaryEmail: String
        let statePath: String
    }

    static func prepare(primaryEmail: String, secondaryEmail: String) throws -> RelayConfiguration {
        let manager = FileManager.default
        let paths = [DeploymentStamp.executablePath, helper, DeploymentStamp.configPath, DeploymentStamp.daemonPath]
        // Check a pre-existing configuration before creating any missing files.
        if manager.fileExists(atPath: DeploymentStamp.configPath) {
            _ = try installedConfiguration(primaryEmail: primaryEmail, secondaryEmail: secondaryEmail)
        }
        if paths.contains(where: { !manager.fileExists(atPath: $0) }) {
            let configuration = LiveConfiguration(
                primaryEmail: primaryEmail, secondaryEmail: secondaryEmail, statePath: statePath
            )
            try install(configuration: configuration)
        }
        guard (try? ProtectedDeploymentFile.read(DeploymentStamp.executablePath)) != nil,
              (try? ProtectedDeploymentFile.read(helper)) != nil,
              (try? ProtectedDeploymentFile.read(DeploymentStamp.daemonPath)) != nil else {
            throw RelayFailure("Could not verify the installed relay, Keychain helper, and LaunchDaemon. Review the deployment guide.")
        }
        return try installedConfiguration(primaryEmail: primaryEmail, secondaryEmail: secondaryEmail)
    }

    static func checkSystemPreparation() throws {
        let installer = try installerURL(in: checkoutURL())
        try SetupCommand.run("/usr/bin/sudo", ["-n", "/bin/bash", installer.path, "--check"])
    }

    private static func installedConfiguration(primaryEmail: String, secondaryEmail: String) throws -> RelayConfiguration {
        guard let data = try? ProtectedDeploymentFile.read(DeploymentStamp.configPath),
              let configuration = try? JSONDecoder().decode(RelayConfiguration.self, from: data),
              configuration.fixture == nil,
              configuration.email(for: .primary).caseInsensitiveCompare(primaryEmail) == .orderedSame,
              configuration.email(for: .secondary).caseInsensitiveCompare(secondaryEmail) == .orderedSame else {
            throw RelayFailure("The installed relay configuration is unsafe or uses different mailbox addresses. Review it before enrolling.")
        }
        return configuration
    }

    private static func install(configuration: LiveConfiguration) throws {
        let manager = FileManager.default
        let checkout = checkoutURL()
        let installer = try installerURL(in: checkout)
        let deployment = checkout.appendingPathComponent("Deployment", isDirectory: true)
        let plistName = daemonName + ".plist"
        let plist = deployment.appendingPathComponent(plistName)
        let helperSource = deployment.appendingPathComponent("KeychainTool.swift")
        guard [plist, helperSource].allSatisfy({ manager.fileExists(atPath: $0.path) }) else {
            throw RelayFailure("The checkout is missing the Keychain helper source or LaunchDaemon plist.")
        }

        let stage = manager.temporaryDirectory.appendingPathComponent("mailbox-relay-setup-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }

        print("Building the relay and Keychain helper.")
        fflush(nil)
        let build = stage.appendingPathComponent("build", isDirectory: true)
        try SetupCommand.run("/usr/bin/xcrun", [
            "swift", "build", "--package-path", checkout.path, "--scratch-path", build.path,
            "-c", "release", "--product", "mailbox-relay"
        ])
        let relay = stage.appendingPathComponent("mailbox-relay")
        try manager.copyItem(at: build.appendingPathComponent("release/mailbox-relay"), to: relay)
        let stagedHelper = stage.appendingPathComponent("mailbox-relay-keychain")
        let deploymentSources = checkout.appendingPathComponent("Sources/MailboxRelay/Shared/Deployment", isDirectory: true)
        try SetupCommand.run("/usr/bin/xcrun", [
            "swiftc", "-O", "-o", stagedHelper.path, helperSource.path,
            deploymentSources.appendingPathComponent("SystemKeychain.swift").path,
            deploymentSources.appendingPathComponent("DeploymentStamp.swift").path
        ])
        for binary in [relay, stagedHelper] {
            try SetupCommand.run("/usr/bin/codesign", ["--force", "--options", "runtime", "--sign", "-", binary.path])
        }
        try manager.copyItem(at: plist, to: stage.appendingPathComponent(plistName))
        try JSONEncoder().encode(configuration).write(to: stage.appendingPathComponent("relay.json"), options: .withoutOverwriting)

        print("macOS may ask for your Mac administrator password to install the service account and system files.")
        fflush(nil)
        try SetupCommand.run("/usr/bin/sudo", ["/bin/bash", installer.path, stage.path])
        print("Installed the relay service and Keychain helper.")
    }

    private static func checkoutURL() -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    private static func installerURL(in checkout: URL) throws -> URL {
        let installer = checkout.appendingPathComponent("Deployment/prepare-mac.sh")
        guard FileManager.default.fileExists(atPath: installer.path) else {
            throw RelayFailure("Run swift run mailbox-relay setup from the root of the Mailbox Relay checkout to prepare the service.")
        }
        return installer
    }

    static func hasEnrolledGrants() throws -> Bool {
        let states = try KeychainProbe.accounts.map { role in
            try SetupCommand.status("/usr/bin/sudo", [
                "-n", "/usr/bin/security", "find-generic-password",
                "-a", role, "-s", SystemKeychain.service, SystemKeychain.path
            ], quiet: true)
        }
        // The security tool returns the low byte of errSecItemNotFound.
        let missing: Int32 = 44
        if states.allSatisfy({ $0 == 0 }) { return true }
        if states.allSatisfy({ $0 == missing }) { return false }
        if states.allSatisfy({ $0 == 0 || $0 == missing }) {
            throw RelayFailure("Only one mailbox is enrolled. Review the existing System Keychain item before continuing.")
        }
        throw RelayFailure("Could not check the existing System Keychain items. Check your Mac administrator access.")
    }

    static func verifyAndStart(configuration: RelayConfiguration) throws {
        try SetupCommand.run("/usr/bin/sudo", [
            "-n", "-u", LiveDeployment.serviceUser, DeploymentStamp.executablePath,
            "--config", DeploymentStamp.configPath, "verify-auth"
        ])
        let launch = ["/bin/launchctl", "print", "system/\(daemonName)"]
        if try SetupCommand.status("/usr/bin/sudo", ["-n"] + launch, quiet: true) == 0 {
            print("Both grants verified. The LaunchDaemon is already loaded.")
            return
        }

        // Restarting a previously configured daemon can resume writes. Setup
        // starts the job only at a fresh deployment with no prior approval or state.
        guard configuration.statePath == statePath else {
            print("Both grants verified. Review the custom relay state path before starting the LaunchDaemon.")
            return
        }
        for path in [approvalPath, statePath] {
            let absent = try SetupCommand.status("/usr/bin/sudo", ["-n", "/bin/test", "!", "-e", path, "-a", "!", "-L", path], quiet: true)
            guard absent == 0 else {
                print("Both grants verified. Review the existing relay state or approval before starting the LaunchDaemon.")
                return
            }
        }
        try SetupCommand.run("/usr/bin/sudo", ["-n", "/bin/launchctl", "bootstrap", "system", DeploymentStamp.daemonPath])
        print("Both grants verified. The LaunchDaemon is loaded for read-only validation.")
    }
}

enum SetupCommand {
    static func run(_ executable: String, _ arguments: [String], input: Data? = nil) throws {
        guard try status(executable, arguments, input: input) == 0 else {
            throw RelayFailure("Setup could not complete \(URL(fileURLWithPath: executable).lastPathComponent). Check the output above.")
        }
    }

    static func status(_ executable: String, _ arguments: [String], input: Data? = nil, quiet: Bool = false) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = input.map { _ in Pipe() }
        if let pipe {
            guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw RelayFailure("Could not prepare the System Keychain enrollment pipe.")
            }
            process.standardInput = pipe
        }
        if quiet {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        try process.run()
        if let pipe, let input {
            do {
                try pipe.fileHandleForWriting.write(contentsOf: input)
            } catch {
                try? pipe.fileHandleForWriting.close()
                process.waitUntilExit()
                throw RelayFailure("Could not send enrollment data to the System Keychain helper.")
            }
            try pipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        return process.terminationReason == .exit ? process.terminationStatus : 128 + process.terminationStatus
    }
}
