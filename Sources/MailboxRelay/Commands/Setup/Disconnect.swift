// Disconnect.swift

import Foundation

enum Disconnect {
    private struct Grant: Decodable {
        let refreshToken: String
    }

    static func run(configuration: RelayConfiguration, configPath: String) async throws {
        if configuration.fixture == nil {
            try LoginDeployment.requireConfiguration(configuration, path: configPath)
            try LoginDeployment.requireDesktopUser()
            try LoginDeployment.verifyInstallation()
        }
        let warning = "Warning: Revoking access can affect other installations using the same Google account and project.\n"
        FileHandle.standardError.write(Data(warning.utf8))
        try await RelayState.withStateLock(configuration: configuration, configPath: configPath) { existing, createState in
            let state = try existing ?? createState()
            try state.beginDisconnect()
            let session = GmailAccess.makeSession()
            defer { session.finishTasksAndInvalidate() }
            var issues: [String] = []
            var removedBoth = true
            for role in MailboxRole.allCases {
                var progress = try state.disconnectProgress(role)
                if !progress.removed {
                    if !progress.revoked {
                        progress.revoked = await revoke(role, fixture: configuration.fixture, session: session)
                        if progress.revoked {
                            try state.recordDisconnect(role, removed: false, revoked: true)
                        }
                    }
                    do {
                        if configuration.fixture == nil {
                            try LoginKeychain.remove(account: role.rawValue, in: LoginKeychain.openWithoutInteraction())
                        }
                        progress.removed = true
                    } catch {
                        removedBoth = false
                        issues.append("Could not remove the \(role.name) login Keychain item. Unlock the Keychain and retry \(RelayBuild.command) disconnect.")
                    }
                    try state.recordDisconnect(role, removed: progress.removed, revoked: progress.revoked)
                }
                if !progress.revoked {
                    issues.append(unconfirmed(role))
                }
            }
            print("Sync stopped. Configuration and sync state retained.")
            if removedBoth { print("Disconnected. Both local credentials removed.") }
            if !issues.isEmpty { throw RelayFailure(issues.joined(separator: "\n")) }
            print("Both Google grants revoked.")
        }
    }

    static func unconfirmed(_ role: MailboxRole) -> String {
        "\(role.name) revocation unconfirmed. Remove access for that account at https://myaccount.google.com/connections."
    }

    static func revoke(_ role: MailboxRole, fixture: FixtureConfiguration?, session: URLSession) async -> Bool {
        let token: String
        let origin: URL
        do {
            if let fixture {
                token = try await fixture.grant(for: role).accessToken
                origin = fixture.baseURL
            } else {
                let keychain = try LoginKeychain.openWithoutInteraction()
                let data = try LoginKeychain.read(account: role.rawValue, in: keychain)
                token = try JSONDecoder().decode(Grant.self, from: data).refreshToken
                origin = URL(string: "https://oauth2.googleapis.com")!
            }
        } catch {
            return false
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard !token.isEmpty, let encoded = token.addingPercentEncoding(withAllowedCharacters: allowed) else { return false }
        var request = URLRequest(url: origin.appendingPathComponent("revoke"), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = Data("token=\(encoded)".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let response = try? await session.data(for: request).1
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}
