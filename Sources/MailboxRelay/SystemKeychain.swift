#if os(macOS)
import Foundation
import Security

// System LaunchDaemons use the file-based System Keychain. Pass it explicitly
// to the legacy Security APIs so login keychains and the search list are irrelevant.
enum SystemKeychain {
    static let path = "/Library/Keychains/System.keychain"
    static let service = "io.ankitgoyal.mailbox-relay.oauth"

    struct Failure: Error {
        let status: OSStatus
    }

    static func openWithoutInteraction() throws -> SecKeychain {
        try check(SecKeychainSetUserInteractionAllowed(false))
        var keychain: SecKeychain?
        try check(SecKeychainOpen(path, &keychain))
        guard let keychain else { throw Failure(status: errSecNoSuchKeychain) }
        return keychain
    }

    static func read(account: String, in keychain: SecKeychain) throws -> Data {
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
#endif
