// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MailboxRelay",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "mailbox-relay", targets: ["MailboxRelay"])],
    targets: [
        .executableTarget(name: "MailboxRelay"),
        .testTarget(name: "MailboxRelayTests", dependencies: ["MailboxRelay"]),
        .testTarget(name: "MailboxRelayIntegrationTests", dependencies: ["MailboxRelay"]),
    ]
)
