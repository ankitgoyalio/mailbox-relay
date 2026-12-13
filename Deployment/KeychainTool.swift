// KeychainTool.swift

import CLoginKeychain
import Darwin
import Foundation
import Security

// Build separately from the relay. This executable must not be on either item's ACL.
@main
enum KeychainTool {
    private enum Failure: Error {
        case usage, input
    }

    static func main() {
        var limits = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &limits) == 0 else {
            FileHandle.standardError.write(Data("Could not disable core dumps.\n".utf8))
            exit(1)
        }
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments == ["--environment"] {
                print(RelayBuild.environment)
                return
            }
            guard arguments.count == 3, arguments[0] == "enroll-login-pair",
                  arguments[2] == RelayBuild.environment,
                  let relay = RelayBuild.verifiedRelay(), relay.path == arguments[1],
                  Bundle.main.executableURL?.resolvingSymlinksInPath().lastPathComponent == RelayBuild.helperName,
                  getuid() != 0, getuid() == geteuid() else { throw Failure.usage }
            try enrollPair(loginExecutable: arguments[1])
        } catch let failure as LoginKeychain.Failure {
            FileHandle.standardError.write(Data("Keychain operation failed (Security status \(failure.status)).\n".utf8))
            exit(1)
        } catch {
            let message = error as? Failure == .usage
                ? "Use \(RelayBuild.command) enroll-login as the signed-in desktop user."
                : "Could not enroll the login Keychain credentials."
            FileHandle.standardError.write(Data("\(message)\n".utf8))
            exit(1)
        }
    }

    private static func enrollPair(loginExecutable: String) throws {
        let input = FileHandle.standardInput
        var data = Data()
        while let chunk = try input.read(upToCount: 4096), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= 16384 else { throw Failure.input }
        }
        guard let grants = try? JSONDecoder().decode([String: [String: String]].self, from: data),
              !grants.isEmpty, Set(grants.keys).isSubset(of: ["primary", "secondary"]),
              Set(grants.values.compactMap { $0["refreshToken"] }).count == grants.count else { throw Failure.input }
        var added: [Data] = []
        do {
            for (account, credential) in grants {
                added.append(try enroll(account: account, credential: credential, loginExecutable: loginExecutable))
            }
        } catch {
            for reference in added {
                try LoginKeychain.check(SecItemDelete([kSecValuePersistentRef as String: reference] as CFDictionary))
            }
            throw error
        }
        print("Saved grants in the login Keychain.")
    }

    private static func enroll(
        account: String, credential: [String: String], loginExecutable: String
    ) throws -> Data {
        guard Set(credential.keys) == ["clientID", "clientSecret", "refreshToken"],
              credential.values.allSatisfy({ !$0.isEmpty }) else { throw Failure.input }
        let keychain = try LoginKeychain.openWithoutInteraction()
        var application: SecTrustedApplication?
        try LoginKeychain.check(MRCreateTrustedApplication(loginExecutable, &application))
        guard let application else { throw LoginKeychain.Failure(status: errSecInvalidItemRef) }
        let service = LoginKeychain.service
        let label = "\(service).\(account)" as CFString
        let trusted = [application] as CFArray
        var access: SecAccess?
        try LoginKeychain.check(MRCreateAccess(label, trusted, &access))
        guard let access,
              let decryptACLs = MRCopyDecryptACLs(access) as? [SecACL],
              !decryptACLs.isEmpty else { throw LoginKeychain.Failure(status: errSecInvalidItemRef) }
        for acl in decryptACLs {
            try LoginKeychain.check(MRRestrictDecryptACL(acl, trusted, label))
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
        try LoginKeychain.check(SecItemAdd(item as CFDictionary, &reference))
        guard let reference = reference as? Data else { throw LoginKeychain.Failure(status: errSecInvalidItemRef) }
        return reference
    }
}
