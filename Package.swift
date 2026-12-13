// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MailboxRelay",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "mbrelay", targets: ["MailboxRelay"])],
    targets: [
        .systemLibrary(name: "CLoginKeychain"),
        .executableTarget(name: "MailboxRelay", dependencies: ["CLoginKeychain"]),
        .testTarget(name: "MailboxRelayTests", dependencies: ["MailboxRelay"]),
        .testTarget(name: "MailboxRelayIntegrationTests", dependencies: ["MailboxRelay"])
    ]
)
