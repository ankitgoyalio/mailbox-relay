// DeploymentStamp.swift

import Foundation
#if os(macOS)
import CryptoKit
import Darwin
#endif

#if os(macOS)
func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
#endif

struct DeploymentStamp: Codable, Equatable {
    static let directory = "/Library/MailboxRelay"
    static let executablePath = "/Library/MailboxRelay/mailbox-relay"
    static let configPath = "/Library/MailboxRelay/relay.json"
    static let daemonPath = "/Library/LaunchDaemons/io.ankitgoyal.mailbox-relay.plist"

    let bootSession: String
    let hostFingerprint: String
    let executableSHA256: String
    let configurationSHA256: String
    let launchDaemonSHA256: String
    let loginUID: UInt32?

    func matchesDeployment(_ other: Self) -> Bool {
        hostFingerprint == other.hostFingerprint
            && executableSHA256 == other.executableSHA256
            && configurationSHA256 == other.configurationSHA256
            && launchDaemonSHA256 == other.launchDaemonSHA256
            && loginUID == other.loginUID
    }

    private enum Failure: Error {
        case bootSession
    }

    static func capture(
        executable: String = executablePath, configuration: String = configPath, job: String = daemonPath,
        loginUID: UInt32? = nil
    ) throws -> Self {
        #if os(macOS)
        var size = 37
        var bootID = [UInt8](repeating: 0, count: size)
        var host = UUID().uuid
        var timeout = timespec(tv_sec: 5, tv_nsec: 0)
        guard sysctlbyname("kern.bootsessionuuid", &bootID, &size, nil, 0) == 0,
              let bootSession = UUID(uuidString: String(decoding: bootID.prefix { $0 != 0 }, as: UTF8.self)),
              withUnsafeMutableBytes(of: &host, { gethostuuid($0.baseAddress, &timeout) }) == 0 else {
            throw Failure.bootSession
        }
        func hash(_ path: String) throws -> String {
            if loginUID == nil { return try hashFile(path) }
            return try sha256(Data(contentsOf: URL(fileURLWithPath: path)))
        }
        return try Self(
            bootSession: bootSession.uuidString,
            hostFingerprint: sha256(Data(UUID(uuid: host).uuidString.utf8)),
            executableSHA256: hash(executable),
            configurationSHA256: hash(configuration),
            launchDaemonSHA256: hash(job),
            loginUID: loginUID
        )
        #else
        throw Failure.bootSession
        #endif
    }

    #if os(macOS)
    private static func hashFile(_ path: String) throws -> String {
        try sha256(ProtectedDeploymentFile.read(path))
    }
    #endif
}

#if os(macOS)
enum ProtectedDeploymentFile {
    private enum Failure: Error {
        case unsafePath
    }

    // Root installs these files. Check the open file and its parent directories
    // so mode bits, ACLs, symlinks and hard links cannot delegate write access.
    static func read(_ path: String) throws -> Data {
        var directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        while true {
            let parent = open(directory.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
            guard parent >= 0 else { throw Failure.unsafePath }
            let safe = isProtected(parent, type: S_IFDIR)
            close(parent)
            guard safe else { throw Failure.unsafePath }
            if directory.path == "/" { break }
            directory.deleteLastPathComponent()
        }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw Failure.unsafePath }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard isProtected(descriptor, type: S_IFREG), let contents = try file.readToEnd() else {
            throw Failure.unsafePath
        }
        return contents
    }

    private static func isProtected(_ descriptor: Int32, type: mode_t) -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == type, info.st_uid == 0,
              info.st_mode & (S_IWGRP | S_IWOTH) == 0, type != S_IFREG || info.st_nlink == 1 else {
            return false
        }
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }
}
#endif
