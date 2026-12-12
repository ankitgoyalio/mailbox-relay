// GmailHistory.swift

import Foundation

struct GmailHistoryExpired: Error {}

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
        guard role == .primary, var lastRecordID = UInt64(checkpoint) else {
            throw RelayFailure("Invalid Primary mailbox history checkpoint.")
        }

        var changes: [PrimaryHistoryChange] = []
        var seenPageTokens: Set<String> = []
        var pageToken: String?
        while true {
            var query = [
                URLQueryItem(name: "startHistoryId", value: checkpoint),
                URLQueryItem(name: "maxResults", value: "500"),
                URLQueryItem(
                    name: "fields",
                    value: "historyId,nextPageToken,history(id,messagesAdded(message(id)),messagesDeleted(message(id)),labelsAdded(message(id),labelIds),labelsRemoved(message(id),labelIds))"
                )
            ]
            if let pageToken {
                guard seenPageTokens.insert(pageToken).inserted else {
                    throw RelayFailure("Gmail repeated a Primary mailbox history page token.")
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
                    throw RelayFailure("Gmail returned Primary mailbox history out of order.")
                }
                lastRecordID = recordID
                changes.append(contentsOf: try record.changes())
            }
            guard let nextPageToken = page.nextPageToken else {
                guard let finalID = UInt64(page.historyId), finalID >= lastRecordID else {
                    throw RelayFailure("Gmail returned an invalid Primary mailbox history checkpoint.")
                }
                return PrimaryHistoryBatch(checkpoint: page.historyId, changes: changes)
            }
            pageToken = nextPageToken
        }
    }
}
