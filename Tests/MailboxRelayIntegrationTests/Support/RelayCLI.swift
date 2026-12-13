// RelayCLI.swift

import Darwin
import Foundation
import Testing

// Each scenario drives a blocking subprocess. Bound runner contention while the
// fixture and process wait for callbacks on their own queues.
@Suite(.serialized)
struct CLIIntegrationTests {}

typealias JSONObject = [String: Any]

let primaryEmail = "primary@example.test"
let secondaryEmail = "secondary@example.test"
let primaryToken = "primary-fixture-token"
let secondaryToken = "secondary-fixture-token"
let scopePrefix = "https://www.googleapis.com/auth/"

struct IntegrationError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

final class ScratchDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }
}

struct RelayConfiguration {
    var secondaryMailbox = secondaryEmail
    var fixture: JSONObject?
    var statePath: String?
    var environment: String?

    init(_ baseURL: String) {
        fixture = [
            "baseURL": baseURL,
            "primary": ["accessToken": primaryToken, "scopes": [scopePrefix + "gmail.metadata"]],
            "secondary": ["accessToken": secondaryToken, "scopes": [scopePrefix + "gmail.modify"]]
        ]
    }

    func write(to url: URL) throws {
        var config: JSONObject = ["primaryEmail": primaryEmail, "secondaryEmail": secondaryMailbox]
        config["fixture"] = fixture
        config["statePath"] = statePath
        config["environment"] = environment
        try writeJSON(config, to: url)
    }
}

func writeJSON(_ object: JSONObject, to url: URL) throws {
    try JSONSerialization.data(withJSONObject: object).write(to: url)
}

struct CLIResult {
    let status: Int32
    let stdout: String
    let stderr: String

    func successful(sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
        try #require(status == 0, "\(stderr)\n\(stdout)", sourceLocation: sourceLocation)
        return stdout
    }
}

final class RelayProcess {
    let process = Process()
    private let scratch: ScratchDirectory
    private let finished = TestSignal()

    init(
        _ arguments: [String],
        directory: URL? = nil,
        input: String = "",
        environment: [String: String]? = nil,
        executable: URL? = nil,
        terminal: FileHandle? = nil
    ) throws {
        scratch = try ScratchDirectory()
        process.executableURL = try executable ?? Self.executable()
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        if let terminal {
            process.standardInput = terminal
            process.standardOutput = terminal
        } else {
            let stdin = scratch.file("stdin")
            try Data(input.utf8).write(to: stdin)
            process.standardInput = try FileHandle(forReadingFrom: stdin)
            process.standardOutput = try outputFile("stdout")
        }
        process.standardError = try outputFile("stderr")
        process.terminationHandler = { [finished] _ in finished.signal() }
        try process.run()
    }

    deinit { stop() }

    func stop() {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }

    func hasExited(within seconds: Double) -> Bool { finished.wait(seconds) }

    func wait(seconds: Double = 10) throws -> CLIResult {
        guard hasExited(within: seconds) else {
            stop()
            throw IntegrationError("mbrelay timed out: \(process.arguments ?? [])")
        }
        let status =
            process.terminationReason == .uncaughtSignal
                ? -process.terminationStatus : process.terminationStatus
        return try CLIResult(status: status, stdout: readOutput("stdout"), stderr: readOutput("stderr"))
    }

    private func outputFile(_ name: String) throws -> FileHandle {
        let url = scratch.file(name)
        try Data().write(to: url)
        return try FileHandle(forWritingTo: url)
    }

    func stderrSoFar() throws -> String { try readOutput("stderr") }

    private func readOutput(_ name: String) throws -> String {
        let url = scratch.file(name)
        return FileManager.default.fileExists(atPath: url.path)
            ? try String(contentsOf: url, encoding: .utf8) : ""
    }

    static func executable() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["MAILBOX_RELAY_BIN"] {
            return URL(fileURLWithPath: override).absoluteURL
        }
        // macOS runners can load the suite from a separate XCTest bundle.
        let bundle = Bundle(for: IntegrationTestBundle.self)
        var directory = bundle.bundleURL.deletingLastPathComponent()
        while directory.path != "/" {
            let binary = directory.appendingPathComponent("mbrelay")
            if FileManager.default.isExecutableFile(atPath: binary.path) { return binary }
            directory.deleteLastPathComponent()
        }
        throw IntegrationError("Couldn't locate the mbrelay executable alongside the Swift test runner.")
    }
}

private final class IntegrationTestBundle: NSObject {}

struct RelayCLI {
    let scratch: ScratchDirectory
    var config: URL { scratch.file("relay.json") }
    var state: URL { scratch.file("relay.json.sqlite3") }

    init(_ configuration: RelayConfiguration) throws {
        scratch = try ScratchDirectory()
        try configuration.write(to: config)
    }

    func start(_ arguments: [String]) throws -> RelayProcess {
        let input = arguments.starts(with: ["activate", "--approve"]) ? "yes\n" : ""
        return try RelayProcess(["--config", config.path] + arguments, directory: scratch.url, input: input)
    }

    func run(_ arguments: String...) throws -> CLIResult { try run(arguments) }
    func run(_ arguments: [String]) throws -> CLIResult { try start(arguments).wait() }

    @discardableResult
    func success(
        _ arguments: String...,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> String {
        try success(arguments, sourceLocation: sourceLocation)
    }

    @discardableResult
    func success(
        _ arguments: [String],
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> String {
        try run(arguments).successful(sourceLocation: sourceLocation)
    }
}

/// A one-shot signal that remains visible after any number of waits.
final class TestSignal: @unchecked Sendable {
    private let condition = NSCondition()
    private var signaled = false

    var isSet: Bool { condition.withLock { signaled } }

    func signal() {
        condition.withLock {
            signaled = true
            condition.broadcast()
        }
    }

    @discardableResult
    func wait(_ seconds: Double) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        return condition.withLock {
            while !signaled {
                if !condition.wait(until: deadline) { return signaled }
            }
            return true
        }
    }
}
