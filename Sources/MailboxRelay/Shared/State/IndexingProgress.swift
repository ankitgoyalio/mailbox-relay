// IndexingProgress.swift

import Foundation

struct IndexingProgress: Codable {
    enum Phase: String, Codable {
        case scanning, refresh = "final refresh", complete
    }

    let phase: Phase
    let indexed: Int
    let reused: Int
    let total: Int?
    var rate: Double

    init(phase: Phase, indexed: Int, reused: Int, total: Int?, elapsed: Duration) {
        self.phase = phase
        self.indexed = indexed
        self.reused = reused
        self.total = total.flatMap { $0 >= 0 ? $0 : nil }
        let seconds = elapsed / .seconds(1)
        rate = seconds > 0 ? Double(max(0, indexed - reused)) / seconds : 0
    }

    func report(for role: MailboxRole) -> String {
        let estimate = total.map(String.init) ?? "unknown"
        let speed = String(format: "%.2f new msg/s", rate)
        let eta: String
        if phase == .scanning, let total, total > indexed, rate > 0 {
            eta = String(format: "~%.0fs", ceil(Double(total - indexed) / rate))
        } else {
            eta = "unknown"
        }
        return "\(role.rawValue.capitalized): \(phase.rawValue), \(indexed) indexed, \(reused) reused, estimated total \(estimate), \(speed), ETA \(eta)"
    }
}
