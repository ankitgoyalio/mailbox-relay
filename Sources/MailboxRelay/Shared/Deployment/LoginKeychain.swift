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

    static let resourceSuffix = environment == "production" ? "-production" : "-dev"
    static let allowsTemporaryGrants = environment == "development"
    static let relayName = "mbrelay"
    static let command = relayName + suffix
    static let helperName = "mbrelay-keychain"

    // The Keychain ACL trusts the relay only. Check both siblings before sending
    // grants or accepting an executable to trust, including after an upgrade.
    static func verifiedRelay() -> URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let directory = executable.deletingLastPathComponent()
        let relay = directory.appendingPathComponent(relayName)
        let helper = directory.appendingPathComponent(helperName)
        let identifier = "io.ankitgoyal.mbrelay" + suffix
        guard let signer = signingCertificate(relay, identifier: identifier),
              signingCertificate(helper, identifier: identifier + ".keychain") == signer else { return nil }
        return relay
    }

    // Notification availability must never gate sync, status or credential cleanup.
    static func verifiedNotificationApp() -> URL? {
        guard let relay = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let app = relay.deletingLastPathComponent().appendingPathComponent("Mailbox Relay.app")
        let identifier = "io.ankitgoyal.mbrelay" + suffix
        guard let signer = signingCertificate(relay, identifier: identifier),
              signingCertificate(app, identifier: identifier + ".notifications") == signer else { return nil }
        return app
    }

    private static func signingCertificate(_ url: URL, identifier: String) -> Data? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard url.resolvingSymlinksInPath().path == url.path,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any],
              fields[kSecCodeInfoIdentifier as String] as? String == identifier,
              let chain = fields[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = chain.first else { return nil }
        return SecCertificateCopyData(leaf) as Data
    }
}

enum LoginKeychain {
    static let service = "io.ankitgoyal.mailbox-relay.oauth.login" + RelayBuild.resourceSuffix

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

    static func update(account: String, data: Data, in keychain: SecKeychain) throws {
        guard let reference = try reference(account: account, in: keychain) else { throw Failure(status: errSecItemNotFound) }
        try check(SecItemUpdate([kSecValuePersistentRef as String: reference] as CFDictionary,
                                [kSecValueData as String: data] as CFDictionary))
    }

    static func remove(account: String, in keychain: SecKeychain) throws {
        guard let reference = try reference(account: account, in: keychain) else { return }
        try check(SecItemDelete([kSecValuePersistentRef as String: reference] as CFDictionary))
    }

    private static func reference(account: String, in keychain: SecKeychain) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchSearchList as String: [keychain],
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnPersistentRef as String: true
        ]
        var reference: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &reference)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let reference = reference as? Data else { throw Failure(status: errSecInvalidItemRef) }
        return reference
    }

    static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
#endif
