// Uninstall.swift

import Darwin
import Foundation

enum Uninstall {
    static func run(fixtureRoot: URL? = nil) async throws {
        print("""
            Uninstall \(RelayBuild.command) (\(RelayBuild.environment))?
            Stop and unregister the service, revoke both grants, delete both Keychain credentials,
            configuration, database, logs, approvals and validation files, and remove the Homebrew package.
            Revocation can affect other installations using the same Google account and project.
            Gmail messages and labels will be unchanged.
            Type uninstall to confirm:
            """)
        fflush(stdout)
        guard readLine() == "uninstall" else {
            print("Canceled.")
            return
        }
        let directory: URL
        let brew: URL
        if let fixtureRoot {
            guard let resolved = realpath(fixtureRoot.path, nil) else { throw unsafe }
            defer { free(resolved) }
            let root = URL(fileURLWithPath: String(cString: resolved))
            guard root.deletingLastPathComponent().resolvingSymlinksInPath().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
                  UUID(uuidString: root.lastPathComponent) != nil else { throw unsafe }
            directory = root.appendingPathComponent("MailboxRelay" + RelayBuild.suffix)
            brew = root.appendingPathComponent("brew")
            var info = stat()
            guard lstat(brew.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == getuid() else { throw unsafe }
        } else {
            try LoginDeployment.requireDesktopUser()
            try LoginDeployment.verifyInstallation()
            directory = URL(fileURLWithPath: LoginDeployment.directory)
            guard let relay = Bundle.main.executableURL?.resolvingSymlinksInPath() else { throw unsafe }
            let rack = relay.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let cellar = rack.deletingLastPathComponent()
            guard rack.lastPathComponent == RelayBuild.command, cellar.lastPathComponent == "Cellar" else {
                throw RelayFailure("Run uninstall from the installed Homebrew command.")
            }
            brew = cellar.deletingLastPathComponent().appendingPathComponent("bin/brew")
        }
        func homebrew(_ arguments: [String]) throws {
            let task = Process()
            task.executableURL = brew
            let command = arguments + [RelayBuild.command]
            task.arguments = command
            task.currentDirectoryURL = fixtureRoot ?? LoginDeployment.home
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            task.environment = ProcessInfo.processInfo.environment.merging([
                "HOMEBREW_NO_AUTOREMOVE": "1", "HOMEBREW_NO_AUTO_UPDATE": "1"
            ]) { _, new in new }
            let failure = RelayFailure("Homebrew could not complete \(command.joined(separator: " ")). Retry uninstall.")
            do { try task.run() } catch { throw failure }
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw failure }
        }

        let lockName = "relay.json.sqlite3.lock"
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 || errno == ENOENT else { throw unsafe }
        defer { if fd >= 0 { close(fd) } }
        var lock: Int32 = -1
        defer { if lock >= 0 { close(lock) } }
        if fd >= 0 {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw unsafe }
            lock = openat(fd, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard lock >= 0 else { throw unsafe }
            try RelayState.acquireLock(lock)
        }
        try stopService(fixtureRoot: fixtureRoot, homebrew: homebrew)
        let removedCredentials = try await removeCredentials(fixtureRoot: fixtureRoot)
        if fd >= 0 { try removeFiles(directory, fd: fd) }
        guard removedCredentials else { throw RelayFailure("Unlock the login Keychain and retry uninstall.") }
        if fd >= 0 {
            guard unlinkat(fd, lockName, 0) == 0 else { throw unsafe }
            rmdir(directory.path)
        }
        try homebrew(["uninstall", "--formula"])
        print("Local uninstall complete.")
    }

    private static func stopService(fixtureRoot: URL?, homebrew: ([String]) throws -> Void) throws {
        let job = fixtureRoot?.appendingPathComponent(LoginDeployment.label + ".plist").path ?? LoginDeployment.jobPath
        var jobInfo = stat()
        if lstat(job, &jobInfo) == 0 {
            guard jobInfo.st_mode & S_IFMT == S_IFREG, jobInfo.st_uid == getuid(), jobInfo.st_nlink == 1 else { throw unsafe }
            if fixtureRoot == nil {
                let data = try Data(contentsOf: URL(fileURLWithPath: job))
                guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      plist["Label"] as? String == LoginDeployment.label,
                      let arguments = plist["ProgramArguments"] as? [String],
                      Array(arguments.dropFirst()) == ["--config", LoginDeployment.configPath, "sync"] else { throw unsafe }
            }
        } else if errno != ENOENT { throw unsafe }
        try homebrew(["services", "stop"])
        let stillRegistered = RelayFailure("The relay service is still registered. Stop it and retry uninstall.")
        guard lstat(job, &jobInfo) != 0, errno == ENOENT else { throw stillRegistered }
        if fixtureRoot == nil {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            check.arguments = ["print", "gui/\(getuid())/\(LoginDeployment.label)"]
            check.standardOutput = FileHandle.nullDevice
            check.standardError = FileHandle.nullDevice
            try check.run()
            check.waitUntilExit()
            guard check.terminationStatus != 0 else { throw stillRegistered }
        }
    }

    private static func removeCredentials(fixtureRoot: URL?) async throws -> Bool {
        let grants = fixtureRoot?.appendingPathComponent("grants.json")
        let fixture = grants.flatMap { try? RelayConfiguration.load(from: $0.path).fixture }
        let session = GmailAccess.makeSession()
        defer { session.finishTasksAndInvalidate() }
        var failed = false
        for role in MailboxRole.allCases {
            var revoked = false
            if fixtureRoot == nil || fixture != nil {
                revoked = await Disconnect.revoke(role, fixture: fixture, session: session)
            }
            if !revoked {
                FileHandle.standardError.write(Data((Disconnect.unconfirmed(role) + "\n").utf8))
            }
            if fixtureRoot == nil {
                do {
                    try LoginKeychain.remove(account: role.rawValue, in: LoginKeychain.openWithoutInteraction())
                } catch {
                    failed = true
                    FileHandle.standardError.write(Data("Could not remove the \(role.name) Keychain item.\n".utf8))
                }
            }
        }
        if let grants, unlink(grants.path) != 0 && errno != ENOENT { throw unsafe }
        return !failed
    }

    private static func removeFiles(_ directory: URL, fd: Int32) throws {
        let logName = "Logs-" + RelayBuild.environment
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let cleaned = clean(fd, names: entries.filter(owned.contains))
        if entries.contains(logName) {
            let logs = openat(fd, logName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard logs >= 0 else { throw unsafe }
            defer { close(logs) }
            var info = stat()
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent(logName).path)
            guard fstat(logs, &info) == 0, info.st_uid == getuid(),
                  clean(logs, names: names.filter { OperationalLog.logDate($0) != nil }) else { throw unsafe }
            unlinkat(fd, logName, AT_REMOVEDIR)
        }
        guard cleaned else { throw unsafe }
    }

    private static let unsafe = RelayFailure("Unsafe relay installation path. Check ownership and links before retrying uninstall.")
    private static let owned: Set<String> = [
        "relay.json", "relay.json.sqlite3", "relay.json.sqlite3-wal", "relay.json.sqlite3-shm", "relay.json.sqlite3-journal",
        "validation-plan.json", "validation.jsonl", "validation.err", "sync-approval.json", "recovery-approval.json"
    ]

    private static func clean(_ fd: Int32, names: [String]) -> Bool {
        var complete = true
        for name in names {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
                  unlinkat(fd, name, 0) == 0 else {
                complete = false
                continue
            }
        }
        return complete
    }
}
