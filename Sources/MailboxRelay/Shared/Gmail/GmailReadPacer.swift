// GmailReadPacer.swift

actor GmailReadPacer {
    @TaskLocal
    static var indexing = false
    private var waitingSync: [MailboxRole: Int] = [:]
    static let live = GmailReadPacer()

    // Charge every attempt as a metadata read (20 units). At 210 ms even
    // a full minute at top speed costs at most 5,720 of 6,000 units.
    private struct Budget {
        var spacing: Duration = .milliseconds(250)
        var next = Duration.zero
    }

    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let paced: Bool
    // At 20 units per attempt, 1 ms enforces the 1,200,000-unit project
    // minute locally. Other installations are visible only via Gmail errors.
    private var project = Budget(spacing: .milliseconds(1))
    private var accounts: [MailboxRole: Budget] = [:]

    init(paced: Bool = true) {
        let start = ContinuousClock.now
        now = { start.duration(to: .now) }
        sleep = { try await ContinuousClock().sleep(until: start.advanced(by: $0)) }
        self.paced = paced
    }

    init(now: @escaping @Sendable () -> Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.now = now
        self.sleep = sleep
        paced = true
    }

    func waitForSlot(_ role: MailboxRole) async throws {
        let indexing = Self.indexing
        if !indexing { waitingSync[role, default: 0] += 1 }
        defer { if !indexing { waitingSync[role, default: 0] -= 1 } }
        while true {
            try Task.checkCancellation()
            let current = now()
            let account = accounts[role] ?? Budget()
            let deadline = max(account.next, project.next)
            if deadline <= current {
                // A sleeping sync request may be runnable but still waiting
                // to reenter this actor. Skip accounts still in backoff.
                if indexing, waitingSync.contains(where: { mailbox, count in
                    count > 0 && (accounts[mailbox]?.next ?? .zero) <= current
                }) {
                    try await sleep(current + .milliseconds(1))
                    continue
                }
                project.next = current + (paced ? project.spacing : .zero)
                accounts[role, default: Budget()].next = current + (paced ? account.spacing : .zero)
                return
            }
            try await sleep(deadline)
        }
    }

    func succeeded(_ role: MailboxRole) {
        project.spacing = max(.milliseconds(1), project.spacing - .milliseconds(5))
        let spacing = accounts[role, default: Budget()].spacing
        accounts[role]?.spacing = max(.milliseconds(210), spacing - .milliseconds(5))
    }

    func pause(_ role: MailboxRole, seconds: Int, throttled: Bool = false, shared: Bool = false) {
        let deadline = now() + .seconds(seconds)
        if shared {
            project.next = max(project.next, deadline)
            project.spacing = min(.seconds(2), max(.milliseconds(250), project.spacing * 2))
            return
        }
        if throttled {
            let spacing = accounts[role, default: Budget()].spacing
            accounts[role, default: Budget()].spacing = min(.seconds(2), spacing * 2)
        }
        accounts[role, default: Budget()].next = max(accounts[role]?.next ?? .zero, deadline)
    }
}
