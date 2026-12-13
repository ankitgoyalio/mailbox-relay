// GmailReadPacer.swift

import Darwin
import Foundation

actor GmailReadPacer {
    @TaskLocal
    static var indexing = false
    private var waitingSync: [MailboxRole: Int] = [:]
    static let live = GmailReadPacer(sharedPath: LoginDeployment.directory + "/gmail-pacing")

    // Charge every attempt as a metadata read (20 units). At 210 ms even
    // a full minute at top speed costs at most 5,720 of 6,000 units.
    private struct Budget: Codable, Equatable {
        var spacing: Duration = .milliseconds(250)
        var next = Duration.zero
    }

    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let paced: Bool
    private let sharedPath: String?
    private struct Limits: Codable, Equatable {
        // At 20 units per attempt, 1 ms enforces the project minute locally.
        var project = Budget(spacing: .milliseconds(1))
        var accounts: [MailboxRole: Budget] = [:]
    }

    private var limits = Limits()

    init(paced: Bool = true, sharedPath: String? = nil) {
        self.sharedPath = sharedPath
        let clock: @Sendable () -> Duration = { .seconds(Date().timeIntervalSince1970) }
        now = clock
        sleep = { try await Task.sleep(for: $0 - clock()) }
        self.paced = paced
    }

    init(now: @escaping @Sendable () -> Duration, sleep: @escaping @Sendable (Duration) async throws -> Void, sharedPath: String? = nil) {
        self.sharedPath = sharedPath
        self.now = now
        self.sleep = sleep
        paced = true
    }

    // Serialize only the reservation or feedback, never the sleep or HTTP request.
    private func update<T>(_ work: (inout Limits) throws -> T) throws -> T {
        guard let sharedPath else {
            var local = limits
            let result = try work(&local)
            limits = local
            return result
        }
        let lock = try RelayState.openPrivateFile(sharedPath + ".lock")
        defer { close(lock) }
        try RelayState.acquireLock(lock)
        let file = URL(fileURLWithPath: sharedPath)
        var current = Limits()
        if FileManager.default.fileExists(atPath: sharedPath) {
            let handle = FileHandle(fileDescriptor: try RelayState.openPrivateFile(sharedPath, readOnly: true), closeOnDealloc: true)
            current = try JSONDecoder().decode(Limits.self, from: handle.readToEnd() ?? Data())
        }
        let before = current
        let result = try work(&current)
        if before != current { try JSONEncoder().encode(current).write(to: file, options: .atomic) }
        return result
    }

    // A shared lock advertises a queued sync request and vanishes on process exit.
    private func syncWaiting(_ role: MailboxRole) throws -> Bool {
        if waitingSync[role, default: 0] > 0 { return true }
        guard let sharedPath else { return false }
        let marker = try RelayState.openPrivateFile(sharedPath + "." + role.rawValue)
        defer { close(marker) }
        do {
            try RelayState.acquireLock(marker, wait: false)
            return false
        } catch is RelayBusy {
            return true
        }
    }

    func waitForSlot(_ role: MailboxRole) async throws {
        let indexing = Self.indexing
        var marker: Int32 = -1
        defer { if marker >= 0 { close(marker) } }
        if !indexing {
            if let sharedPath {
                marker = try RelayState.openPrivateFile(sharedPath + "." + role.rawValue)
                guard flock(marker, LOCK_SH) == 0 else { throw RelayFailure("Could not register sync request.") }
            }
            waitingSync[role, default: 0] += 1
        }
        defer { if !indexing { waitingSync[role, default: 0] -= 1 } }
        while true {
            try Task.checkCancellation()
            let wake = try update { limits -> Duration? in
                let current = now()
                let account = limits.accounts[role] ?? Budget()
                let deadline = max(account.next, limits.project.next)
                if deadline > current { return deadline }
                if indexing {
                    for mailbox in MailboxRole.allCases where (limits.accounts[mailbox]?.next ?? .zero) <= current {
                        if try syncWaiting(mailbox) { return current + .milliseconds(10) }
                    }
                }
                limits.project.next = current + (paced ? limits.project.spacing : .zero)
                limits.accounts[role, default: Budget()].next = current + (paced ? account.spacing : .zero)
                return nil
            }
            guard let wake else { return }
            try await sleep(wake)
        }
    }

    func succeeded(_ role: MailboxRole) throws {
        try update { limits in
            limits.project.spacing = max(.milliseconds(1), limits.project.spacing - .milliseconds(5))
            let spacing = limits.accounts[role, default: Budget()].spacing
            limits.accounts[role]?.spacing = max(.milliseconds(210), spacing - .milliseconds(5))
        }
    }

    func pause(_ role: MailboxRole, seconds: Int, throttled: Bool = false, shared: Bool = false) throws {
        try update { limits in
            let deadline = now() + .seconds(seconds)
            if shared {
                limits.project.next = max(limits.project.next, deadline)
                limits.project.spacing = min(.seconds(2), max(.milliseconds(250), limits.project.spacing * 2))
                return
            }
            if throttled {
                let spacing = limits.accounts[role, default: Budget()].spacing
                limits.accounts[role, default: Budget()].spacing = min(.seconds(2), spacing * 2)
            }
            limits.accounts[role, default: Budget()].next = max(limits.accounts[role]?.next ?? .zero, deadline)
        }
    }
}
