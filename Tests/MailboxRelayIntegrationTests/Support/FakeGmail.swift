// FakeGmail.swift

import Foundation
import Network

struct GmailRequest: Equatable {
    let method: String
    let target: String
    let authorization: String?
    let body: Data

    init(_ method: String, _ target: String, _ authorization: String? = nil, body: Data = Data()) {
        self.method = method
        self.target = target
        self.authorization = authorization
        self.body = body
    }

    var path: String { URLComponents(string: target)?.path ?? target }

    var query: [String: [String]] {
        Dictionary(grouping: URLComponents(string: target)?.queryItems ?? [], by: \.name)
            .mapValues { $0.compactMap(\.value) }
    }

    var token: String? {
        guard let authorization, authorization.hasPrefix("Bearer ") else { return nil }
        return String(authorization.dropFirst("Bearer ".count))
    }
}

struct GmailResponse {
    let status: Int
    let body: JSONObject
    let headers: [String: String]

    init(_ status: Int, _ body: JSONObject = [:], headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }

    func encoded() -> Data {
        let payload = status == 204 ? Data() : (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        let headers = headers.merging([
            "Content-Type": "application/json",
            "Content-Length": String(payload.count),
            "Connection": "close"
        ]) { custom, _ in custom }
        var response = "HTTP/1.1 \(status) Fixture\r\n"
        for (name, value) in headers {
            response += "\(name): \(value)\r\n"
        }
        return Data((response + "\r\n").utf8) + payload
    }
}

/// Handle connections concurrently so a deliberately blocked response does not
/// hide a competing request from the process-lock tests.
final class FakeGmail: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "mailbox-relay.test.gmail")
    private let lock = NSLock()
    private var recorded: [GmailRequest] = []
    private let respond: (GmailRequest) -> GmailResponse

    init(_ respond: @escaping (GmailRequest) -> GmailResponse) throws {
        self.respond = respond
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: options)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
                case .ready, .failed: ready.signal()

                default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            connection.start(queue: .global())
            self.receive(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, listener.port != nil else {
            listener.cancel()
            throw IntegrationError("Couldn't start the loopback Gmail fixture.")
        }
    }

    deinit { listener.cancel() }

    var baseURL: String { "http://127.0.0.1:\(listener.port!.rawValue)" }

    var requests: [GmailRequest] { lock.withLock { recorded } }

    func clearRequests() { lock.withLock { recorded.removeAll() } }

    private func receive(_ connection: NWConnection, pending: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [self] data, _, complete, error in
            let buffer = pending + (data ?? Data())
            if let request = Self.parse(buffer) {
                lock.withLock { recorded.append(request) }
                let response = respond(request).encoded()
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            } else if complete || error != nil || buffer.count >= 128 * 1024 {
                connection.cancel()
            } else {
                receive(connection, pending: buffer)
            }
        }
    }

    private static func parse(_ buffer: Data) -> GmailRequest? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)),
              let header = String(data: buffer[..<end.lowerBound], encoding: .utf8)
        else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 {
                headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length >= 0, buffer.count - end.upperBound >= length else { return nil }
        let body = buffer[end.upperBound..<(end.upperBound + length)]
        return GmailRequest(String(start[0]), String(start[1]), headers["authorization"], body: Data(body))
    }
}
