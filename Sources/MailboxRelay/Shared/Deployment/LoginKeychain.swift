// LoginKeychain.swift

#if os(macOS)
import CLoginKeychain
import Foundation
import Security

// Compiled into both the relay and its separately signed Keychain helper.
enum RelayBuild {
    #if MBRELAY_PRODUCTION
    static let environment = "production"
    static let suffix = ""
    #else
    static let environment = "development"
    static let suffix = "-dev"
    #endif
}

enum LoginKeychain {
    static let service = "io.ankitgoyal.mailbox-relay.oauth.login" + RelayBuild.suffix

    struct Failure: Error {
        let status: OSStatus
    }

    static func openWithoutInteraction() throws -> SecKeychain {
        var keychain: SecKeychain?
        let location = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path
        try check(MROpenNoninteractiveKeychain(location, &keychain))
        guard let keychain else { throw Failure(status: errSecNoSuchKeychain) }
        return keychain
    }

    static func read(account: String, in keychain: SecKeychain) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchSearchList as String: [keychain],
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &result))
        guard let data = result as? Data else { throw Failure(status: errSecDecode) }
        return data
    }

    static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
#endif
