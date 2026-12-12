// SystemKeychain.swift

#if os(macOS)
import Foundation
import Security

// System LaunchDaemons use the file-based System Keychain. Pass it explicitly
// to the legacy Security APIs so login keychains and the search list are irrelevant.
enum SystemKeychain {
    static let path = "/Library/Keychains/System.keychain"
    static let service = "io.ankitgoyal.mailbox-relay.oauth"
    static let identityDenied = "Live credentials require the dedicated relay service identity. System Keychain lookup was not attempted."

    struct Failure: Error {
        let status: OSStatus
    }

    static func openWithoutInteraction(login: Bool = false) throws -> SecKeychain {
        try check(SecKeychainSetUserInteractionAllowed(false))
        var keychain: SecKeychain?
        let location = login
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path
            : path
        try check(SecKeychainOpen(location, &keychain))
        guard let keychain else { throw Failure(status: errSecNoSuchKeychain) }
        return keychain
    }

    static func itemService(login: Bool) -> String { login ? service + ".login" : service }

    static func read(account: String, in keychain: SecKeychain, login: Bool = false) throws -> Data {
        let service = itemService(login: login)
        var length: UInt32 = 0
        var bytes: UnsafeMutableRawPointer?
        try check(SecKeychainFindGenericPassword(
            keychain, UInt32(service.utf8.count), service, UInt32(account.utf8.count), account,
            &length, &bytes, nil
        ))
        guard let bytes else { throw Failure(status: errSecDecode) }
        defer { SecKeychainItemFreeContent(nil, bytes) }
        return Data(bytes: bytes, count: Int(length))
    }

    static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}

struct KeychainProbe: Codable {
    static let accounts = ["primary", "secondary"]
    private static let version = 2
    private static let live = "live"

    let schemaVersion: Int
    let environment: String
    let observedAt: Date
    let deployment: DeploymentStamp
    let uid: UInt32
    let keychainStatus: [String: OSStatus]
    let trustedRelayDeniedBeforeLookup: Bool
    let passed: Bool

    init(deployment: DeploymentStamp, uid: UInt32, keychainStatus: [String: OSStatus], trustedRelayDeniedBeforeLookup: Bool) {
        schemaVersion = Self.version
        environment = Self.live
        observedAt = Date()
        self.deployment = deployment
        self.uid = uid
        self.keychainStatus = keychainStatus
        self.trustedRelayDeniedBeforeLookup = trustedRelayDeniedBeforeLookup
        passed = trustedRelayDeniedBeforeLookup && Self.directAccessDenied(keychainStatus)
    }

    var verifiesDenial: Bool {
        schemaVersion == Self.version && environment == Self.live && passed && trustedRelayDeniedBeforeLookup
            && Self.directAccessDenied(keychainStatus)
    }

    private static func directAccessDenied(_ statuses: [String: OSStatus]) -> Bool {
        Set(statuses.keys) == Set(accounts)
            && statuses.values.allSatisfy { $0 == errSecAuthFailed || $0 == errSecInteractionNotAllowed }
    }
}
#endif
