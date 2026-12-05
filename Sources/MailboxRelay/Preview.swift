struct PreviewReport {
    struct Summary: Codable {
        let primaryReadSecondaryUnread: Int
        let primaryUnreadSecondaryRead: Int
        let pairingExceptions: [String: Int]
    }

    var summary: Summary {
        Summary(
            primaryReadSecondaryUnread: primaryRead.count,
            primaryUnreadSecondaryRead: primaryUnread.count,
            pairingExceptions: Dictionary(uniqueKeysWithValues: PairingException.allCases.map {
                ($0.rawValue, exceptions[$0, default: 0])
            })
        )
    }

    private struct Pair {
        let primaryID: String
        let secondaryID: String
    }

    private var primaryRead: [Pair] = []
    private var primaryUnread: [Pair] = []
    private var exceptions: [PairingException: Int] = [:]

    static func build(using mailboxes: VerifiedMailboxes) async throws -> Self {
        let inventory = try await mailboxes.primary.mailboxInventory()
        let index = try PrimaryIdentityIndex(inventory: inventory)
        return try await build(inventory: inventory, index: index, secondary: mailboxes.secondary)
    }

    static func build(
        inventory: [GmailMessageMetadata], index: PrimaryIdentityIndex, secondary: GmailClient
    ) async throws -> Self {
        var report = Self()

        for primary in inventory.sorted(by: { $0.id < $1.id }) {
            switch try await MessagePairing.resolve(
                primary: primary, primaryIDs: index.gmailIDs(for:), secondaryMatches: secondary.exactMatches(for:)
            ) {
            case .skipped(let reason):
                report.exceptions[reason, default: 0] += 1
            case .paired(let secondary):
                let pair = Pair(primaryID: primary.id, secondaryID: secondary.id)
                if primary.isUnread && !secondary.isUnread {
                    report.primaryUnread.append(pair)
                } else if !primary.isUnread && secondary.isUnread {
                    report.primaryRead.append(pair)
                }
            }
        }
        return report
    }

    func printReport() {
        print("Read-status mismatch preview")
        print("Rows show the Primary and Secondary Gmail message IDs.")
        print("Primary read, Secondary unread (\(primaryRead.count))")
        printRows(primaryRead)
        print("Primary unread, Secondary read (\(primaryUnread.count))")
        printRows(primaryUnread)
        for reason in PairingException.allCases {
            print("\(reason.rawValue): \(exceptions[reason, default: 0])")
        }
    }

    private func printRows(_ pairs: [Pair]) {
        for pair in pairs {
            print("\(pair.primaryID)\t\(pair.secondaryID)")
        }
    }
}
