enum GapRecovery {
    private static let noGap = RelayFailure("No History gap is active. Run status to inspect relay health.")

    static func printReport(
        status: RelayStatus, authorize: () async throws -> VerifiedMailboxes
    ) async throws {
        guard let gap = status.progress.historyGap else {
            throw noGap
        }
        let preview = try await PreviewReport.build(using: authorize())
        print("History gap detected: \(gap)")
        print("Checkpoint: \(status.progress.checkpoint ?? "none")")
        print("Pending updates to retire: \(status.pending.count)")
        if !status.pending.isEmpty {
            print("Primary Gmail message ID\tRead status\tQueued at")
            for update in status.pending {
                print("\(update.primaryID)\t\(update.isUnread ? "unread" : "read")\t\(update.queuedAt)")
            }
        }
        preview.printReport()
    }

    static func recover(
        state: RelayState, authorize: () async throws -> VerifiedMailboxes,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        let progress = try state.progress()
        guard let gap = progress.historyGap, let expiredCheckpoint = progress.checkpoint else {
            throw noGap
        }
        let fresh = try await FreshCheckpoint.capture(using: authorize())
        let retired = try state.recover(from: fresh, gap: gap, expiredCheckpoint: expiredCheckpoint)
        print("Fresh checkpoint: \(fresh.historyID)")
        print("Retired Pending updates: \(retired)")
    }
}
