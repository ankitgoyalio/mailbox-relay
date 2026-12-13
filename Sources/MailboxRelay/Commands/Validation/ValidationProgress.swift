// ValidationProgress.swift

import Foundation

// Both counts are cumulative. Indexed includes messages restored from the cache.
typealias InventoryProgress = @Sendable (_ indexed: Int, _ reused: Int, _ phase: IndexingProgress.Phase) async -> Void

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
            messages = try await client.mailboxInventory { indexed, reused, _ in
                await self.update(indexed: indexed, reused: reused)
            }
        }
        try Task.checkCancellation()
        indexed = messages.count
        return messages
    }

    func refresh(
        _ client: GmailClient, original: GmailProfile, scan: [GmailMessageMetadata], interval: Duration
    ) async throws -> [GmailMessageMetadata] {
        reportRefresh()
        var metrics = IndexingMetrics(phase: "finalRefresh")
        var client = client
        client.indexingAttempts = metrics.attempts
        defer { metrics.write(to: client.inventoryCache?.log, role: role) }
        async let _: Void = heartbeat(interval: interval, refreshing: true)
        let current: GmailProfile = try await client.get("profile")
        guard current.emailAddress.caseInsensitiveCompare(original.emailAddress) == .orderedSame else {
            throw RelayFailure("Mailbox changed during validation.")
        }
        let messages = current.historyId == original.historyId ? scan : try await client.mailboxInventory()
        metrics.completed = true
        return messages
    }

    func complete(count: Int) {
        indexed = count
        report(complete: true)
    }

    private func reportRefresh() {
        let line = "\(role.name): refreshing history, \(indexed) indexed, ETA unknown\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }

    private func update(indexed: Int, reused: Int) {
        self.indexed = indexed
        self.reused = reused
    }

    private func heartbeat(interval: Duration, refreshing: Bool = false) async throws {
        while true {
            try await Task.sleep(for: interval)
            if refreshing { reportRefresh() } else { report() }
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
