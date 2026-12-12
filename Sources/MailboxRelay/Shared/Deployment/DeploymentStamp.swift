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

    // Approval evidence keeps the boot session. Deployment identity survives a restart.
    struct Identity: Encodable, Equatable {
        let environment: String
        let hostFingerprint: String
        let executableSHA256: String
        let configurationSHA256: String
        let launchAgentSHA256: String
        let loginUID: UInt32
    }

    var identity: Identity {
        Identity(
            environment: environment, hostFingerprint: hostFingerprint, executableSHA256: executableSHA256,
            configurationSHA256: configurationSHA256, launchAgentSHA256: launchAgentSHA256, loginUID: loginUID
        )
    }

    func matchesDeployment(_ other: Self) -> Bool {
        identity == other.identity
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
