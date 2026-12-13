// OperationalLog.swift

import Darwin
import Foundation

struct OperationalLog {
    let directory: URL
    let now: Date
    private let legacyDirectory: URL?

    init(configuration: RelayConfiguration, configPath: String) {
        let root = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        directory = root.appendingPathComponent("Logs-" + RelayBuild.environment)
        legacyDirectory = configuration.environment == RelayBuild.environment ? root : nil
        now = configuration.fixture?.now ?? Date()
    }

    private var privateDirectory: Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    private static func day(_ date: Date) -> String {
        String(date.ISO8601Format().prefix(10))
    }

    func append(_ data: Data, failure: Bool = false) throws {
        try append(data, name: "validation." + Self.day(now) + (failure ? ".err" : ".jsonl"))
    }

    func appendIndexing(_ record: some Encodable) throws {
        let data = try JSONEncoder().encode(record) + Data([0x0A])
        try append(data, name: "indexing." + Self.day(now) + ".jsonl")
    }

    private func append(_ data: Data, name: String) throws {
        let unsafe = RelayFailure("Could not write a private relay log.")
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST, privateDirectory else { throw unsafe }
        let descriptor = open(directory.appendingPathComponent(name).path,
                              O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw unsafe }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw unsafe }
        try file.write(contentsOf: data)
    }

    func rotate() throws {
        let oldest = Self.day(now.addingTimeInterval(-29 * 86400))
        if let legacyDirectory {
            // Compare directory entries because lookup can ignore case on macOS.
            let entries = try FileManager.default.contentsOfDirectory(atPath: legacyDirectory.path)
            for name in entries where name == "validation.jsonl" || name == "validation.err" {
                try removeLog(legacyDirectory.appendingPathComponent(name), modifiedBefore: oldest)
            }
        }
        guard privateDirectory else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            guard let date = Self.logDate(name), date < oldest else { continue }
            try removeLog(directory.appendingPathComponent(name))
        }
    }

    static func logDate(_ name: String) -> String? {
        let parts = name.components(separatedBy: ".")
        guard parts.count == 3,
              (parts[0] == "validation" && ["jsonl", "err"].contains(parts[2])) ||
              (parts[0] == "indexing" && parts[2] == "jsonl"),
              let date = try? Date(parts[1] + "T00:00:00Z", strategy: .iso8601),
              day(date) == parts[1] else { return nil }
        return parts[1]
    }

    private func removeLog(_ url: URL, modifiedBefore cutoff: String? = nil) throws {
        let path = url.path
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid() else { return }
        if let cutoff {
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            guard Self.day(modified) < cutoff else { return }
        }
        if unlink(path) != 0 && errno != ENOENT {
            throw RelayFailure("Could not remove an expired relay log.")
        }
    }
}
