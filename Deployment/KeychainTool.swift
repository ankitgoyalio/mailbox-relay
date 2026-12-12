// KeychainTool.swift

import Darwin
import Foundation
import Security

// Build separately from the relay. This executable must not be on either item's ACL.
@main
enum KeychainTool {
    private struct Enrollment: Decodable {
        let primary: [String: String]
        let secondary: [String: String]
    }

    private enum Failure: Error {
        case usage, input, probe
    }

    static func main() {
        // Credentials are accepted only from the operator's terminal.
        var limits = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &limits) == 0 else {
            FileHandle.standardError.write(Data("Could not disable core dumps.\n".utf8))
            exit(1)
        }
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch arguments.first {
                case "enroll" where arguments.count == 2 && KeychainProbe.accounts.contains(arguments[1]) &&
                getuid() == 0 && geteuid() == 0:
                    let credential = [
                        "clientID": try readSecret("OAuth client ID: "),
                        "clientSecret": try readSecret("OAuth client secret: "),
                        "refreshToken": try readSecret("OAuth refresh token: ")
                    ]
                    _ = try enroll(account: arguments[1], credential: credential)
                    print("Enrolled the \(arguments[1]) item in the System Keychain.")

                case "enroll-pair" where arguments.count == 1 && getuid() == 0 && geteuid() == 0:
                    try enrollPair()

                case "enroll-login-pair" where arguments.count == 2 && getuid() != 0 && getuid() == geteuid():
                    try enrollPair(loginExecutable: arguments[1])

                case "probe" where arguments.count == 1 && getuid() != 0 && getuid() == geteuid():
                    try probe()

                default:
                    throw Failure.usage
            }
        } catch let failure as SystemKeychain.Failure {
            FileHandle.standardError.write(Data("Keychain operation failed (Security status \(failure.status)).\n".utf8))
            exit(1)
        } catch {
            let message = switch error {
                case Failure.usage: "Run enroll primary or enroll secondary as root, or probe as the digest identity."

                case Failure.input: "Credential entry failed. Check the enrollment input."

                default: "Credential denial could not be established. Review the probe results."
            }
            FileHandle.standardError.write(Data("\(message)\n".utf8))
            exit(1)
        }
    }

    private static func enrollPair(loginExecutable: String? = nil) throws {
        let input = FileHandle.standardInput
        var data = Data()
        while let chunk = try input.read(upToCount: 4096), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= 16384 else { throw Failure.input }
        }
        guard let pair = try? JSONDecoder().decode(Enrollment.self, from: data),
              pair.primary["refreshToken"] != pair.secondary["refreshToken"] else { throw Failure.input }
        let primary = try enroll(account: "primary", credential: pair.primary, loginExecutable: loginExecutable)
        do {
            _ = try enroll(account: "secondary", credential: pair.secondary, loginExecutable: loginExecutable)
        } catch {
            try SystemKeychain.check(SecItemDelete([kSecValuePersistentRef as String: primary] as CFDictionary))
            throw error
        }
        print(loginExecutable == nil ? "Enrolled both grants in the System Keychain."
            : "Enrolled both grants in the login Keychain.")
    }

    private static func enroll(
        account: String, credential: [String: String], loginExecutable: String? = nil
    ) throws -> Data {
        guard Set(credential.keys) == ["clientID", "clientSecret", "refreshToken"],
              credential.values.allSatisfy({ !$0.isEmpty }) else { throw Failure.input }
        let login = loginExecutable != nil
        let keychain = try SystemKeychain.openWithoutInteraction(login: login)
        var application: SecTrustedApplication?
        try SystemKeychain.check(SecTrustedApplicationCreateFromPath(loginExecutable ?? DeploymentStamp.executablePath, &application))
        guard let application else { throw SystemKeychain.Failure(status: errSecInvalidItemRef) }
        let service = SystemKeychain.itemService(login: login)
        let label = "\(service).\(account)" as CFString
        let trusted = [application] as CFArray
        var access: SecAccess?
        try SystemKeychain.check(SecAccessCreate(label, trusted, &access))
        guard let access,
              let decryptACLs = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt) as? [SecACL],
              !decryptACLs.isEmpty else { throw SystemKeychain.Failure(status: errSecInvalidItemRef) }
        for acl in decryptACLs {
            try SystemKeychain.check(SecACLSetContents(
                acl, trusted, label, .requirePassphase
            ))
        }

        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccess as String: access,
            kSecUseKeychain as String: keychain,
            kSecValueData as String: try JSONEncoder().encode(credential),
            kSecReturnPersistentRef as String: true
        ]
        var reference: CFTypeRef?
        try SystemKeychain.check(SecItemAdd(item as CFDictionary, &reference))
        guard let reference = reference as? Data else { throw SystemKeychain.Failure(status: errSecInvalidItemRef) }
        return reference
    }

    private static func readSecret(_ prompt: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: 8192)
        defer { _ = buffer.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
            throw Failure.input
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard !bytes.isEmpty, bytes.count < buffer.count - 1,
              let value = String(bytes: bytes, encoding: .utf8) else { throw Failure.input }
        return value
    }

    private static func probe() throws {
        let deployment = try DeploymentStamp.capture()
        let keychain = try SystemKeychain.openWithoutInteraction()
        var results: [String: OSStatus] = [:]
        for role in KeychainProbe.accounts {
            do {
                _ = try SystemKeychain.read(account: role, in: keychain)
                results[role] = errSecSuccess
            } catch let failure as SystemKeychain.Failure {
                results[role] = failure.status
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: DeploymentStamp.executablePath)
        process.arguments = ["--config", DeploymentStamp.configPath, "verify-auth"]
        let diagnostic = Pipe()
        process.standardError = diagnostic
        process.standardOutput = FileHandle.nullDevice
        // Avoid environment overrides when invoking the protected executable.
        process.environment = ["PATH": "/usr/bin:/bin"]
        try process.run()
        let output = try diagnostic.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let identityDenied = process.terminationStatus == 1 && String(decoding: output, as: UTF8.self) ==
            SystemKeychain.identityDenied + "\n"
        let evidence = KeychainProbe(
            deployment: deployment, uid: getuid(), keychainStatus: results, trustedRelayDeniedBeforeLookup: identityDenied
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(evidence) + Data([10]))
        guard evidence.passed else { throw Failure.probe }
    }
}
