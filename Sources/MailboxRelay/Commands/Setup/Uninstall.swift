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
        let installation = try LoginDeployment.Homebrew(fixtureRoot: fixtureRoot)
        let directory = installation.directory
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
            if fstatat(fd, "relay.json", &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { throw unsafe }
                let configuration = try RelayConfiguration.load(from: directory.appendingPathComponent("relay.json").path)
                guard (configuration.fixture != nil) == (fixtureRoot != nil) else { throw unsafe }
            } else if errno != ENOENT { throw unsafe }
        }
        try stopService(installation)
        let removedCredentials = try await removeCredentials(fixtureRoot: fixtureRoot)
        if fd >= 0 { try removeFiles(directory, fd: fd) }
        guard removedCredentials else { throw RelayFailure("Unlock the login Keychain and retry uninstall.") }
        if fd >= 0 {
            guard unlinkat(fd, lockName, 0) == 0 else { throw unsafe }
            rmdir(directory.path)
        }
        try installation.run(["uninstall", "--formula"])
        print("Local uninstall complete.")
    }

    private static func stopService(_ installation: LoginDeployment.Homebrew) throws {
        let job = installation.job
        var jobInfo = stat()
        if try installation.jobExists() { try installation.verifyJob() }
        try installation.run(["services", "stop"])
        let stillRegistered = RelayFailure("The relay service is still registered. Stop it and retry uninstall.")
        guard lstat(job, &jobInfo) != 0, errno == ENOENT else { throw stillRegistered }
        if installation.fixtureRoot == nil {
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
