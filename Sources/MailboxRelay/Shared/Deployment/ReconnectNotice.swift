// ReconnectNotice.swift

// Also compiled into the notification app. Only a mailbox role crosses the process boundary.
struct ReconnectNotice {
    let role: String
    let title = "Mailbox Relay"

    init?(_ role: String) {
        guard role == "primary" || role == "secondary" else { return nil }
        self.role = role
    }

    var body: String {
        #if MBRELAY_PRODUCTION
        let command = "mbrelay"
        #else
        let command = "mbrelay-dev"
        #endif
        let name = role == "primary" ? "Primary" : "Secondary"
        return "\(name) mailbox needs access. Run \(command) reconnect \(role)."
    }
}
