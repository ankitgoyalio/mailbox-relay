// OAuthCallback.swift

import Darwin
import Foundation

final class OAuthCallback {
    private let socketFD: Int32
    let redirectURI: String

    init(port: UInt16 = 0) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        let failure = RelayFailure("Could not listen for the Google OAuth callback on this Mac.")
        guard fd >= 0 else { throw failure }
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(fd)
            throw failure
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard bound == 0, listen(fd, 4) == 0, named == 0, address.sin_port != 0 else {
            close(fd)
            throw failure
        }
        socketFD = fd
        redirectURI = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/"
    }

    deinit { close(socketFD) }

    func waitForCode(state: String, role: MailboxRole) throws -> String {
        let deadline = ProcessInfo.processInfo.systemUptime + 300
        while ProcessInfo.processInfo.systemUptime < deadline {
            var descriptor = pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0)
            let result = poll(&descriptor, 1, 1000)
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0, descriptor.revents & Int16(POLLIN) != 0 else {
                throw RelayFailure("The Google OAuth callback listener stopped.")
            }
            let client = accept(socketFD, nil, nil)
            if client < 0 { continue }
            defer { close(client) }
            guard let items = callbackItems(from: client),
                  items.filter({ $0.name == "state" }).map(\.value) == [state] else {
                reply(client, status: "404 Not Found", body: "This is not the current Mailbox Relay consent request.")
                continue
            }
            let codes = items.filter { $0.name == "code" }.compactMap(\.value)
            guard codes.count == 1, let code = codes.first, !code.isEmpty,
                  !items.contains(where: { $0.name == "error" }) else {
                reply(client, status: "400 Bad Request", body: "Google authorization did not complete. Return to your terminal.")
                throw RelayFailure("Google authorization did not complete for the \(role.name).")
            }
            reply(client, status: "200 OK", body: "Mailbox Relay received the Google response. Return to your terminal.")
            return code
        }
        throw RelayFailure("Google authorization timed out for the \(role.name).")
    }

    private func callbackItems(from client: Int32) -> [URLQueryItem]? {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            return nil
        }
        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let delimiter = Data([13, 10])
        while request.count < 8192 {
            let count = buffer.withUnsafeMutableBytes { recv(client, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return nil }
            request.append(contentsOf: buffer.prefix(count))
            guard let line = request.range(of: delimiter) else { continue }
            let parts = String(decoding: request[..<line.lowerBound], as: UTF8.self).split(separator: " ")
            guard parts.count == 3, parts[0] == "GET",
                  parts[1].hasPrefix("/?"), let components = URLComponents(string: String(parts[1])) else {
                return nil
            }
            return components.queryItems
        }
        return nil
    }

    private func reply(_ client: Int32, status: String, body: String) {
        var noSignal: Int32 = 1
        guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return
        }
        let bytes = Data("HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=UTF-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
        _ = bytes.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
    }
}
