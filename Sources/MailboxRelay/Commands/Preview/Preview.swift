// Preview.swift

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
        // A single unusual identity already requires a whole-mailbox scan.
        // Share that snapshot across the concurrent, read-only preview lookups.
        let needsInventory = try inventory.contains { message in
            guard !message.isInSpamOrTrash, case .valid(let identity) = message.identityHeader,
                  identity.gmailSearch == nil else { return false }
            return try index.gmailIDs(for: identity) == [message.id]
        }
        if needsInventory {
            let matches = try await secondary.mailboxInventory().reduce(into: [String: [GmailMessageMetadata]]()) { index, message in
                if case .valid(let identity) = message.identityHeader {
                    index[identity.value, default: []].append(message)
                }
            }
            return try await build(inventory: inventory, index: index) { matches[$0.value] ?? [] }
        }
        return try await build(inventory: inventory, index: index, secondaryMatches: secondary.exactMatches(for:))
    }

    static func build(
        inventory: [GmailMessageMetadata], index: PrimaryIdentityIndex,
        secondaryMatches: @escaping @Sendable (MessageIdentity) async throws -> [GmailMessageMetadata]
    ) async throws -> Self {
        var report = Self()

        // Read the SQLite index serially before issuing concurrent Gmail lookups.
        let candidates = try inventory.sorted(by: { $0.id < $1.id }).map { primary in
            let ids: [String]
            if !primary.isInSpamOrTrash, case .valid(let identity) = primary.identityHeader {
                ids = try index.gmailIDs(for: identity)
            } else {
                ids = []
            }
            return (primary, ids)
        }
        let results = try await mapGmailReads(candidates) { primary, ids in
            (primary, try await MessagePairing.resolve(
                primary: primary, primaryIDs: { _ in ids }, secondaryMatches: secondaryMatches
            ))
        }
        for (primary, result) in results {
            switch result {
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
