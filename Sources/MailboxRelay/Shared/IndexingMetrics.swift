// IndexingMetrics.swift

import Foundation
import os

struct IndexingMetrics {
    struct Attempts: Sendable {
        var requests = 0
        var retries = 0
    }

    private struct Record: Encodable {
        let startedAt: String
        let mailbox: String
        let phase: String
        let resumed: Bool
        let outcome: String
        let seconds: Double
        let requests: Int
        let retries: Int
        let indexed: Int
        let reused: Int
        let messagesPerSecond: Double
    }

    private let start = ContinuousClock.now
    let attempts = OSAllocatedUnfairLock(initialState: Attempts())
    var phase = "scan"
    var resumed = false
    var indexed = 0
    var reused = 0
    var completed = false

    func write(to log: OperationalLog?, role: MailboxRole) {
        guard let log else { return }
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        let counts = attempts.withLock { $0 }
        let record = Record(
            startedAt: log.now.ISO8601Format(),
            mailbox: role.rawValue, phase: phase, resumed: resumed, outcome: completed ? "completed" : "interrupted",
            seconds: seconds, requests: counts.requests, retries: counts.retries,
            indexed: indexed, reused: reused, messagesPerSecond: seconds > 0 ? Double(indexed - reused) / seconds : 0
        )
        // A diagnostic failure must never invalidate a committed page.
        try? log.appendIndexing(record)
    }
}
