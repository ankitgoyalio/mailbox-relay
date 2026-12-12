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
    let environment: String
    let bootSession: String
    let hostFingerprint: String
    let executableSHA256: String
    let configurationSHA256: String
    let launchAgentSHA256: String
    let loginUID: UInt32

    func matchesDeployment(_ other: Self) -> Bool {
        environment == other.environment
            && hostFingerprint == other.hostFingerprint
            && executableSHA256 == other.executableSHA256
            && configurationSHA256 == other.configurationSHA256
            && launchAgentSHA256 == other.launchAgentSHA256
            && loginUID == other.loginUID
    }

    private enum Failure: Error {
        case bootSession
    }

    static func capture(executable: String, configuration: Data, job: Data) throws -> Self {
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
        return try Self(
            environment: RelayBuild.environment,
            bootSession: bootSession.uuidString,
            hostFingerprint: sha256(Data(UUID(uuid: host).uuidString.utf8)),
            executableSHA256: sha256(Data(contentsOf: URL(fileURLWithPath: executable))),
            configurationSHA256: sha256(configuration),
            launchAgentSHA256: sha256(job),
            loginUID: getuid()
        )
        #else
        throw Failure.bootSession
        #endif
    }
}
