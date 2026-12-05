import Foundation

struct MessageIdentity: Equatable, Sendable {
    let value: String

    init?(headerValue: String) {
        var header = headerValue[...]
        guard Self.skipCommentsAndWhitespace(in: &header),
              header.popFirst() == "<", let end = header.firstIndex(of: ">") else { return nil }
        let identity = header[..<end]
        header = header[header.index(after: end)...]
        let parts = identity.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy(Self.isSearchableDotAtom),
              Self.skipCommentsAndWhitespace(in: &header), header.isEmpty else { return nil }
        self.value = String(identity)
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

    private static func isSearchableDotAtom(_ value: Substring) -> Bool {
        // Restrict the RFC dot-atom syntax to characters usable within a Gmail search term.
        let atomCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`~")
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

struct GmailMessageMetadata: Decodable, Sendable {
    private struct Payload: Decodable {
        struct Header: Decodable {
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
    let nextPageToken: String?
}

extension GmailClient {
    func messageMetadata(id: String) async throws -> GmailMessageMetadata? {
        guard !id.contains("/") else { throw RelayFailure("Invalid Gmail message identifier.") }
        do {
            let message: GmailMessageMetadata = try await get("messages/\(id)", query: [
                URLQueryItem(name: "format", value: "METADATA"),
                URLQueryItem(name: "metadataHeaders", value: "Message-ID"),
                URLQueryItem(name: "fields", value: "id,labelIds,payload(headers(name,value))"),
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

    func mailboxInventory() async throws -> [GmailMessageMetadata] {
        try await metadataForListedMessages()
    }

    func exactMatches(for identity: MessageIdentity) async throws -> [GmailMessageMetadata] {
        guard role == .secondary else {
            throw RelayFailure("Message-ID search requires the Secondary mailbox grant.")
        }
        let candidates = try await metadataForListedMessages(search: "rfc822msgid:<\(identity.value)>")
        return candidates.filter { candidate in
            guard case .valid(let candidateIdentity) = candidate.identityHeader else { return false }
            return candidateIdentity == identity
        }
    }

    private func metadataForListedMessages(search: String? = nil) async throws -> [GmailMessageMetadata] {
        var query = [
            URLQueryItem(name: "includeSpamTrash", value: "true"),
            URLQueryItem(name: "maxResults", value: "500"),
            URLQueryItem(name: "fields", value: "messages(id),nextPageToken"),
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
            for entry in page.messages ?? [] where seenIDs.insert(entry.id).inserted {
                if let message = try await messageMetadata(id: entry.id) {
                    messages.append(message)
                }
            }
            nextPageToken = page.nextPageToken
        } while nextPageToken != nil
        return messages
    }
}
