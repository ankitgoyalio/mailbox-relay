// GmailHistory.swift

import Foundation

struct GmailHistoryExpired: Error {}

struct ExpiredHistorySource: LocalizedError {
    let role: MailboxRole
    let checkpoint: String
    let errorDescription: String?

    // A validation sample or scan may have expired independently of setup.
    func confirmSetupExpiry(_ initial: String, primary: GmailClient) async throws {
        guard role == .primary else { throw self }
        guard checkpoint != initial else { return }
        do {
            _ = try await primary.primaryHistory(after: initial)
        } catch is GmailHistoryExpired {
            return
        }
        throw self
    }
}

enum PrimaryHistoryChange {
    case delivered(String)
    case deleted(String)
    case readStatus(String, isUnread: Bool)
}

struct PrimaryHistoryBatch {
    let checkpoint: String
    let changes: [PrimaryHistoryChange]
}

private struct GmailHistoryPage: Decodable {
    let historyId: String
    let history: [GmailHistoryRecord]?
    let nextPageToken: String?
}

private struct GmailHistoryRecord: Decodable {
    struct MessageEvent: Decodable {
        struct Message: Decodable {
            let id: String
        }

        let message: Message
        let labelIds: [String]?
    }

    let id: String
    let messages: [MessageEvent.Message]?
    let messagesAdded: [MessageEvent]?
    let messagesDeleted: [MessageEvent]?
    let labelsAdded: [MessageEvent]?
    let labelsRemoved: [MessageEvent]?

    func changes() throws -> [PrimaryHistoryChange] {
        let deleted = Set((messagesDeleted ?? []).map(\.message.id))
        let delivered = Set((messagesAdded ?? []).map(\.message.id)).subtracting(deleted)
        // A delivery can report its initial labels in the same history record.
        let existingUnread = unreadIDs(in: labelsAdded).subtracting(delivered).subtracting(deleted)
        let existingRead = unreadIDs(in: labelsRemoved).subtracting(delivered).subtracting(deleted)
        guard existingUnread.isDisjoint(with: existingRead) else {
            throw RelayFailure("Gmail returned conflicting UNREAD changes in one Primary mailbox history record.")
        }
        return deleted.sorted().map(PrimaryHistoryChange.deleted)
            + delivered.sorted().map(PrimaryHistoryChange.delivered)
            + existingUnread.sorted().map { .readStatus($0, isUnread: true) }
            + existingRead.sorted().map { .readStatus($0, isUnread: false) }
    }

    private func unreadIDs(in events: [MessageEvent]?) -> Set<String> {
        Set((events ?? []).filter { $0.labelIds?.contains("UNREAD") == true }.map(\.message.id))
    }
}

extension GmailClient {
    func primaryHistory(after checkpoint: String) async throws -> PrimaryHistoryBatch {
        guard role == .primary else { throw RelayFailure("Primary history requires the Primary mailbox.") }
        var changes: [PrimaryHistoryChange] = []
        let finalID = try await readHistory(after: checkpoint) { record in
            changes.append(contentsOf: try record.changes())
        }
        return PrimaryHistoryBatch(checkpoint: finalID, changes: changes)
    }

    func inventoryChanges(after checkpoint: String) async throws -> (history: String, refresh: [String], deleted: Set<String>) {
        var changed: Set<String> = []
        var deleted: Set<String> = []
        let history = try await readHistory(after: checkpoint) { record in
            let events = [record.messagesAdded, record.labelsAdded, record.labelsRemoved].compactMap { $0 }.joined()
            guard !events.isEmpty || record.messages?.isEmpty == false || record.messagesDeleted?.isEmpty == false else {
                throw RelayFailure("Gmail returned an incomplete \(role.name) inventory history record.")
            }
            changed.formUnion(events.map(\.message.id))
            changed.formUnion((record.messages ?? []).map(\.id))
            deleted.formUnion((record.messagesDeleted ?? []).map(\.message.id))
        }
        guard !changed.isEmpty || !deleted.isEmpty else {
            throw RelayFailure("Gmail returned no changes for an advanced \(role.name) inventory history ID.")
        }
        return (history, changed.subtracting(deleted).sorted(), deleted)
    }

    private func readHistory(after checkpoint: String, visit: (GmailHistoryRecord) throws -> Void) async throws -> String {
        guard var lastRecordID = UInt64(checkpoint) else {
            throw RelayFailure("Invalid \(role.name) history checkpoint.")
        }
        var seenPageTokens: Set<String> = []
        var pageToken: String?
        while true {
            var query = [
                URLQueryItem(name: "startHistoryId", value: checkpoint),
                URLQueryItem(name: "maxResults", value: "500"),
                URLQueryItem(
                    name: "fields",
                    value: "historyId,nextPageToken,history(id,messages(id),messagesAdded(message(id)),messagesDeleted(message(id)),labelsAdded(message(id),labelIds),labelsRemoved(message(id),labelIds))"
                )
            ]
            if let pageToken {
                guard seenPageTokens.insert(pageToken).inserted else {
                    throw RelayFailure("Gmail repeated a \(role.name) history page token.")
                }
                query.append(URLQueryItem(name: "pageToken", value: pageToken))
            }

            let page: GmailHistoryPage
            do {
                page = try await get("history", query: query)
            } catch let error as GmailHTTPError where error.statusCode == 404 {
                throw GmailHistoryExpired()
            }
            for record in page.history ?? [] {
                guard let recordID = UInt64(record.id), recordID > lastRecordID else {
                    throw RelayFailure("Gmail returned \(role.name) history out of order.")
                }
                lastRecordID = recordID
                try visit(record)
            }
            guard let nextPageToken = page.nextPageToken else {
                guard let finalID = UInt64(page.historyId), finalID >= lastRecordID else {
                    throw RelayFailure("Gmail returned an invalid \(role.name) history checkpoint.")
                }
                return page.historyId
            }
            pageToken = nextPageToken
        }
    }
}
