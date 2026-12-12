// MailboxFixture.swift

import Foundation

let profilePath = "/gmail/v1/users/me/profile"
let messagesPath = "/gmail/v1/users/me/messages"
let historyPath = "/gmail/v1/users/me/history"

func profiles(_ request: GmailRequest) -> GmailResponse {
    switch request.token {
        case primaryToken: GmailResponse(200, ["emailAddress": primaryEmail, "historyId": "100"])

        case secondaryToken: GmailResponse(200, ["emailAddress": secondaryEmail, "historyId": "50"])

        default: GmailResponse(401, ["error": "unknown grant"])
    }
}

struct FixtureMessage {
    let id: String
    var labels: [String]
    var headers: [[String: String]]
    var threadID: String?

    var body: JSONObject {
        var result: JSONObject = ["id": id, "labelIds": labels, "payload": ["headers": headers]]
        result["threadId"] = threadID
        return result
    }
}

func message(_ id: String, _ identity: String?, _ labels: String..., headerName: String = "Message-ID")
    -> FixtureMessage
{
    FixtureMessage(id: id, labels: labels, headers: identity.map { [["name": headerName, "value": $0]] } ?? [])
}

func label(_ id: String, _ labels: String...) -> JSONObject {
    ["message": ["id": id], "labelIds": labels]
}

class Mailboxes {
    private let lock = NSLock()
    var primary: [String: FixtureMessage]
    var secondary: [String: FixtureMessage]
    var primaryPages: [[String]]
    var searches: [String: [[String]]]
    var secondaryPages: [[String]]?

    init(
        primary: [FixtureMessage],
        secondary: [FixtureMessage],
        primaryPages: [[String]],
        searches: [String: [[String]]],
        secondaryPages: [[String]]? = nil
    ) {
        self.primary = Dictionary(uniqueKeysWithValues: primary.map { ($0.id, $0) })
        self.secondary = Dictionary(uniqueKeysWithValues: secondary.map { ($0.id, $0) })
        self.primaryPages = primaryPages
        self.searches = searches
        self.secondaryPages = secondaryPages
    }

    // Tests update the fixture between CLI calls. Serialize concurrent requests
    // from the CLI so individual response hooks can update the fixture safely.
    final func response(to request: GmailRequest) -> GmailResponse {
        lock.withLock { respond(request) }
    }

    func respond(_ request: GmailRequest) -> GmailResponse {
        guard request.method == "GET", request.body.isEmpty else { return GmailResponse(405) }
        if request.path == profilePath { return profiles(request) }
        let messages: [String: FixtureMessage]
        switch request.token {
            case primaryToken: messages = primary

            case secondaryToken: messages = secondary

            default: return GmailResponse(401)
        }

        let query = request.query
        if request.path == messagesPath {
            guard query["includeSpamTrash"] == ["true"], query["labelIds"] == nil else {
                return GmailResponse(400)
            }
            let pages: [[String]]
            if request.token == primaryToken {
                guard query["q"] == nil else { return GmailResponse(403) }
                pages = primaryPages
            } else if query["q"] == nil, let secondaryPages {
                pages = secondaryPages
            } else {
                let prefix = "rfc822msgid:<"
                guard let search = query["q"]?.first, search.hasPrefix(prefix), search.hasSuffix(">") else {
                    return GmailResponse(400)
                }
                pages = searches[String(search.dropFirst(prefix.count).dropLast())] ?? [[]]
            }
            guard let page = Int(query["pageToken"]?.first ?? "0"), pages.indices.contains(page) else {
                return GmailResponse(400)
            }
            var body: JSONObject = ["messages": pages[page].map { ["id": $0] }]
            if page + 1 < pages.count { body["nextPageToken"] = String(page + 1) }
            return GmailResponse(200, body)
        }

        if request.path.hasPrefix(messagesPath + "/") {
            guard query["format"] == ["METADATA"], query["metadataHeaders"] == ["Message-ID"],
                  query["fields"] == ["id,labelIds,payload(headers(name,value))"]
            else {
                return GmailResponse(400)
            }
            let id = String(request.path.dropFirst(messagesPath.count + 1))
            if let item = messages[id] { return GmailResponse(200, item.body) }
        }
        return GmailResponse(404)
    }
}

struct HistoryPage: Hashable, Sendable {
    let start: String
    let token: String?

    init(_ start: String, _ token: String? = nil) {
        self.start = start
        self.token = token
    }
}

class HistoryMailbox: Mailboxes {
    var currentHistoryID = "100"
    var history: [HistoryPage: GmailResponse] = [:]

    init() {
        super.init(
            primary: [message("p-existing", "<existing@example.test>", "UNREAD")],
            secondary: [],
            primaryPages: [["p-existing"]],
            searches: [:]
        )
    }

    override func respond(_ request: GmailRequest) -> GmailResponse {
        if request.method == "GET", request.token == primaryToken {
            if request.path == profilePath {
                return GmailResponse(200, ["emailAddress": primaryEmail, "historyId": currentHistoryID])
            }
            if request.path == historyPath, let start = request.query["startHistoryId"]?.first {
                return history[HistoryPage(start, request.query["pageToken"]?.first)] ?? GmailResponse(400)
            }
        }
        return super.respond(request)
    }
}

class ApplyMailbox: HistoryMailbox {
    override init() {
        super.init()
        primary["p-unread"] = message("p-unread", "<unread@example.test>")
        primaryPages = [["p-existing", "p-unread"]]
        for var item in [
            message("s-read", "<existing@example.test>", "UNREAD", "STARRED"),
            message("s-unread", "<unread@example.test>"),
            message("s-other", "<independent@example.test>", "UNREAD")
        ] {
            item.threadID = "shared-thread"
            secondary[item.id] = item
        }
        searches = ["existing@example.test": [["s-read"]], "unread@example.test": [["s-unread"]]]
    }

    override func respond(_ request: GmailRequest) -> GmailResponse {
        if request.method == "POST" {
            guard request.token == secondaryToken, request.path.hasPrefix(messagesPath + "/"),
                  request.path.hasSuffix("/modify")
            else { return GmailResponse(403) }
            let id = String(request.path.dropFirst(messagesPath.count + 1).dropLast("/modify".count))
            guard var item = secondary[id] else { return GmailResponse(404) }
            guard let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: [String]] else {
                return GmailResponse(400)
            }
            var labels = Set(item.labels)
            labels.formUnion(body["addLabelIds"] ?? [])
            labels.subtract(body["removeLabelIds"] ?? [])
            item.labels = labels.sorted()
            secondary[id] = item
            return GmailResponse(200, ["id": id])
        }
        let response = super.respond(request)
        if request.path == historyPath, response.status == 200, let id = response.body["historyId"] as? String,
           let current = Int(currentHistoryID), let received = Int(id)
        {
            currentHistoryID = String(max(current, received))
        }
        return response
    }
}

func gmailWrites(_ requests: [GmailRequest]) throws -> [[String: [String]]] {
    try requests.filter { $0.method == "POST" }.map {
        guard let body = try JSONSerialization.jsonObject(with: $0.body) as? [String: [String]] else {
            throw IntegrationError("Unexpected Gmail write body")
        }
        return body
    }
}
