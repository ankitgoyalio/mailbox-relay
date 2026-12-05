import Foundation
#if os(macOS)
import CryptoKit
import Darwin
#endif

struct DeploymentStamp: Encodable {
    static let executablePath = "/Library/MailboxRelay/mailbox-relay"
    static let configPath = "/Library/MailboxRelay/relay.json"

    let bootSession: String
    let executableSHA256: String
    let configurationSHA256: String

    private enum Failure: Error {
        case bootSession
    }

    static func capture() throws -> Self {
        #if os(macOS)
        var size = 37
        var bootID = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bootID, &size, nil, 0) == 0,
              let bootSession = UUID(uuidString: String(decoding: bootID.prefix { $0 != 0 }, as: UTF8.self)) else {
            throw Failure.bootSession
        }
        return try Self(
            bootSession: bootSession.uuidString,
            executableSHA256: sha256(at: executablePath),
            configurationSHA256: sha256(at: configPath)
        )
        #else
        throw Failure.bootSession
        #endif
    }

    #if os(macOS)
    private static func sha256(at path: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
