// RelayNotice.swift

// Also compiled into the notification app. Only a fixed event name crosses the process boundary.
enum RelayNotice: String {
    case primary, secondary, indexed, indexingBlocked

    var title: String { "Mailbox Relay" }

    var body: String {
        #if MBRELAY_PRODUCTION
        let command = "mbrelay"
        #else
        let command = "mbrelay-dev"
        #endif
        switch self {
            case .indexed:
                return "Both mailboxes indexed. Sync is paused until validation and approval."

            case .indexingBlocked:
                return "Indexing needs attention. Run \(command) status to review the failure."

            case .primary, .secondary:
                let name = self == .primary ? "Primary" : "Secondary"
                return "\(name) mailbox needs access. Run \(command) reconnect \(rawValue)."
        }
    }
}
