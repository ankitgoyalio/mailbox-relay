// ValidationProgress.swift

import Foundation

// Both counts are cumulative. Indexed includes messages restored from the cache.
typealias InventoryProgress = @Sendable (_ indexed: Int, _ reused: Int) async -> Void

actor ValidationProgress {
    private let role: MailboxRole
    private let total: Int?
    private let start = ContinuousClock.now
    private var indexed = 0
    private var reused = 0

    init(role: MailboxRole, total: Int?) {
        self.role = role
        self.total = total.flatMap { $0 >= 0 ? $0 : nil }
    }

    func scan(_ client: GmailClient, interval: Duration) async throws -> [GmailMessageMetadata] {
        report()
        let messages: [GmailMessageMetadata]
        do {
            // The scoped child stops on success, error or cancellation, even during backoff.
            async let _: Void = heartbeat(interval: interval)
            messages = try await client.mailboxInventory { indexed, reused in
                await self.update(indexed: indexed, reused: reused)
            }
        }
        try Task.checkCancellation()
        indexed = messages.count
        report(complete: true)
        return messages
    }

    private func update(indexed: Int, reused: Int) {
        self.indexed = indexed
        self.reused = reused
    }

    private func heartbeat(interval: Duration) async throws {
        while true {
            try await Task.sleep(for: interval)
            report()
        }
    }

    private func report(complete: Bool = false) {
        let elapsed = (ContinuousClock.now - start) / .seconds(1)
        let rate = elapsed > 0 ? Double(indexed - reused) / elapsed : 0
        let speed = rate > 0 ? String(format: "%.2f msg/s", rate) : "rate unknown"
        let estimate: String
        if complete {
            estimate = "complete"
        } else if let total, total > indexed {
            let remaining = total - indexed
            let eta = rate > 0 ? String(format: "~%.0fs", ceil(Double(remaining) / rate)) : "unknown"
            estimate = "\(remaining) remaining, ETA \(eta)"
        } else {
            estimate = "remaining unknown, ETA unknown"
        }
        let counts = "\(indexed)/\(total.map(String.init) ?? "?") indexed, \(reused) reused"
        let line = "\(role.name): \(counts), \(speed), \(estimate)\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
}
