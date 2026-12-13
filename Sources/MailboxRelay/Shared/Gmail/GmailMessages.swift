// GmailMessages.swift

import Foundation

struct MessageIdentity: Equatable, Sendable {
    let value: String

    init?(headerValue: String) {
        var header = headerValue[...]
        guard Self.skipCommentsAndWhitespace(in: &header),
              header.popFirst() == "<", let at = header.firstIndex(of: "@"),
              Self.isDotAtom(header[..<at]) else { return nil }
        let right = header[header.index(after: at)...]
        let end: String.Index
        if right.first == "[" {
            guard let close = right.firstIndex(of: "]"),
                  right[right.index(after: right.startIndex)..<close].unicodeScalars.allSatisfy({
                      (33...90).contains($0.value) || (94...126).contains($0.value)
                  }) else { return nil }
            end = right.index(after: close)
        } else {
            guard let close = right.firstIndex(of: ">"), Self.isDotAtom(right[..<close]) else { return nil }
            end = close
        }
        let identity = header[..<end]
        header = header[end...]
        guard header.popFirst() == ">",
              Self.skipCommentsAndWhitespace(in: &header), header.isEmpty else { return nil }
        self.value = String(identity)
    }

    var gmailSearch: String? {
        // Use a single Gmail search term for common IDs. Other valid RFC forms
        // may be interpreted as search syntax and need a metadata inventory.
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._@-")
        guard value.unicodeScalars.allSatisfy(safe.contains) else { return nil }
        return "rfc822msgid:<\(value)>"
    }

    private static func skipCommentsAndWhitespace(in header: inout Substring) -> Bool {
        var commentDepth = 0
        while let character = header.first {
            switch character {
                case " ", "\t":
                    header.removeFirst()

                case "\r\n":
                    header.removeFirst()
                    guard header.first == " " || header.first == "\t" else { return false }

                case "(":
                    header.removeFirst()
                    commentDepth += 1

                case ")" where commentDepth > 0:
                    header.removeFirst()
                    commentDepth -= 1

                case "\\" where commentDepth > 0:
                    header.removeFirst()
                    guard let escaped = header.popFirst(), escaped.isASCII,
                          escaped == "\t" || (escaped >= " " && escaped <= "~") else { return false }

                case _ where commentDepth > 0:
                    guard character.isASCII, character >= "!", character <= "~" else { return false }
                    header.removeFirst()

                default:
                    return commentDepth == 0
            }
        }
        return commentDepth == 0
    }

    private static func isDotAtom(_ value: Substring) -> Bool {
        let atomCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~")
        return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { atom in
            !atom.isEmpty && atom.unicodeScalars.allSatisfy(atomCharacters.contains)
        }
    }
}

enum MessageIdentityHeader: Sendable {
    case missing
    case unusable
    case valid(MessageIdentity)
}

struct GmailMessageMetadata: Codable, Sendable {
    private struct Payload: Codable {
        struct Header: Codable {
            let name: String
            let value: String
        }

        let headers: [Header]?
    }

    let id: String
    let labelIds: Set<String>?
    private let payload: Payload?

    var identityHeader: MessageIdentityHeader {
        let headers = payload?.headers?.filter { $0.name.lowercased() == "message-id" } ?? []
        guard let header = headers.first else { return .missing }
        guard headers.count == 1, let identity = MessageIdentity(headerValue: header.value) else {
            return .unusable
        }
        return .valid(identity)
    }

    var isUnread: Bool { labelIds?.contains("UNREAD") == true }

    var isInSpamOrTrash: Bool {
        labelIds.map { !$0.isDisjoint(with: ["SPAM", "TRASH"]) } ?? false
    }
}

private struct GmailMessagePage: Decodable {
    struct Entry: Decodable {
        let id: String
    }

    let messages: [Entry]?
    let resultSizeEstimate: Int?
    let nextPageToken: String?
}

extension GmailClient {
    func messageMetadata(id: String) async throws -> GmailMessageMetadata? {
        guard !id.contains("/") else { throw RelayFailure("Invalid Gmail message identifier.") }
        do {
            let message: GmailMessageMetadata = try await get("messages/\(id)", query: [
                URLQueryItem(name: "format", value: "METADATA"),
                URLQueryItem(name: "metadataHeaders", value: "Message-ID"),
                URLQueryItem(name: "fields", value: "id,labelIds,payload(headers(name,value))")
            ])
            guard message.id == id else {
                throw RelayFailure("Gmail returned metadata for an unexpected message in the \(role.name).")
            }
            return message
        } catch let error as GmailHTTPError where error.statusCode == 404 {
            // A message may disappear after the inventory or search lists it.
            return nil
        }
    }

    func mailboxInventory(progress: InventoryProgress? = nil) async throws -> [GmailMessageMetadata] {
        try await GmailReadPacer.$indexing.withValue(true) {
            if let inventoryCache {
                return try await inventoryCache.load(client: self, progress: progress)
            }
            return try await metadataForListedMessages(concurrent: true, progress: progress)
        }
    }

    func inventoryPage(pageToken: String?) async throws -> (messages: [GmailMessageMetadata], nextPageToken: String?) {
        let page = try await inventoryIDs(pageToken: pageToken, limit: 100)
        let messages = try await mapGmailReads(page.ids) { id in
            guard let message = try await messageMetadata(id: id) else {
                throw RelayFailure("Incomplete Gmail inventory for the \(role.name). Retry the scan.")
            }
            return message
        }
        return (messages, page.nextPageToken)
    }

    func currentInventoryIDs(label: String? = nil) async throws -> Set<String> {
        var ids = Set<String>()
        var tokens = Set<String>()
        var token: String?
        repeat {
            let page = try await inventoryIDs(pageToken: token, limit: 500, label: label)
            for id in page.ids {
                guard !id.isEmpty, ids.insert(id).inserted else {
                    throw RelayFailure("Invalid or repeated Gmail inventory ID for the \(role.name).")
                }
            }
            token = page.nextPageToken
            if let token, token.isEmpty || !tokens.insert(token).inserted {
                throw RelayFailure("Invalid Gmail inventory page token.")
            }
        } while token != nil
        return ids
    }

    private func inventoryIDs(pageToken: String?, limit: Int, label: String? = nil) async throws -> (ids: [String], nextPageToken: String?) {
        var query = [
            URLQueryItem(name: "includeSpamTrash", value: "true"),
            URLQueryItem(name: "maxResults", value: String(limit)),
            URLQueryItem(name: "fields", value: "messages(id),nextPageToken,resultSizeEstimate")
        ]
        if let label { query.append(URLQueryItem(name: "labelIds", value: label)) }
        if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        let page: GmailMessagePage = try await get("messages", query: query)
        let emptyMailbox = pageToken == nil && page.nextPageToken == nil
            && (page.resultSizeEstimate == 0 || (page.messages != nil && page.resultSizeEstimate == nil))
        guard page.messages?.isEmpty == false || emptyMailbox else {
            throw RelayFailure("Gmail returned an incomplete inventory page for the \(role.name).")
        }
        return ((page.messages ?? []).map(\.id), page.nextPageToken)
    }

    func exactMatches(for identity: MessageIdentity) async throws -> [GmailMessageMetadata] {
        guard role == .secondary else {
            throw RelayFailure("Message-ID search requires the Secondary mailbox grant.")
        }
        if identity.gmailSearch == nil, let inventoryCache {
            return try await inventoryCache.load(client: self, matching: identity)
        }
        let candidates = try await metadataForListedMessages(search: identity.gmailSearch)
        return candidates.filter { candidate in
            guard case .valid(let candidateIdentity) = candidate.identityHeader else { return false }
            return candidateIdentity == identity
        }
    }

    private func metadataForListedMessages(
        search: String? = nil, concurrent: Bool = false, progress: InventoryProgress? = nil
    ) async throws -> [GmailMessageMetadata] {
        var query = [
            URLQueryItem(name: "includeSpamTrash", value: "true"),
            URLQueryItem(name: "maxResults", value: "500"),
            // Gmail can return HTTP 204 if a zero-match page has no requested fields.
            URLQueryItem(name: "fields", value: "messages(id),nextPageToken,resultSizeEstimate")
        ]
        if let search {
            query.append(URLQueryItem(name: "q", value: search))
        }

        var messages: [GmailMessageMetadata] = []
        var seenIDs: Set<String> = []
        var seenPageTokens: Set<String> = []
        var nextPageToken: String?
        repeat {
            var pageQuery = query
            if let nextPageToken {
                guard seenPageTokens.insert(nextPageToken).inserted else {
                    throw RelayFailure("Gmail repeated a message list page token for the \(role.name).")
                }
                pageQuery.append(URLQueryItem(name: "pageToken", value: nextPageToken))
            }
            let page: GmailMessagePage = try await get("messages", query: pageQuery)
            let ids = (page.messages ?? []).map(\.id).filter { seenIDs.insert($0).inserted }
            if concurrent {
                let fetched = try await mapGmailReads(ids) { try await messageMetadata(id: $0) }
                messages.append(contentsOf: fetched.compactMap { $0 })
                await progress?(messages.count, 0, .scanning)
            } else {
                for id in ids {
                    if let message = try await messageMetadata(id: id) {
                        messages.append(message)
                    }
                }
            }
            nextPageToken = page.nextPageToken
        } while nextPageToken != nil
        return messages
    }
}

// Keep the number of requests in flight bounded while preserving input order.
func mapGmailReads<Input: Sendable, Output: Sendable>(
    _ inputs: [Input], read: @escaping @Sendable (Input) async throws -> Output
) async throws -> [Output] {
    try await withThrowingTaskGroup(of: (Int, Output).self) { group in
        var remaining = inputs.enumerated().makeIterator()
        for _ in 0..<12 {
            guard let (index, input) = remaining.next() else { break }
            group.addTask { (index, try await read(input)) }
        }
        var ordered = [Output?](repeating: nil, count: inputs.count)
        while let (index, result) = try await group.next() {
            ordered[index] = .some(result)
            if let (nextIndex, input) = remaining.next() {
                group.addTask { (nextIndex, try await read(input)) }
            }
        }
        return ordered.compactMap { $0 }
    }
}
