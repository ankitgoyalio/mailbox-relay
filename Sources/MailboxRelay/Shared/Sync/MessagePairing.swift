// MessagePairing.swift

enum PairingException: String, CaseIterable, Sendable {
    case missingHeader = "Primary messages missing a Message-ID header"
    case unusableHeader = "Primary messages with an unusable Message-ID"
    case ambiguousPrimary = "Primary messages with an ambiguous Primary identity"
    case ambiguousSecondary = "Primary messages with an ambiguous Secondary identity"
    case missingSecondary = "Primary messages without an exact Secondary match"
    case excludedPrimary = "Primary messages excluded for Spam or Trash"
    case excludedSecondary = "Exact Secondary matches excluded for Spam or Trash"
}

enum MessagePairing {
    case paired(GmailMessageMetadata)
    case skipped(PairingException)

    static func resolve(
        primary: GmailMessageMetadata,
        primaryIDs: (MessageIdentity) throws -> [String],
        secondaryMatches: (MessageIdentity) async throws -> [GmailMessageMetadata],
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> Self {
        guard !primary.isInSpamOrTrash else { return .skipped(.excludedPrimary) }

        let identity: MessageIdentity
        switch primary.identityHeader {
            case .missing: return .skipped(.missingHeader)

            case .unusable: return .skipped(.unusableHeader)

            case .valid(let parsedIdentity): identity = parsedIdentity
        }

        guard try primaryIDs(identity) == [primary.id] else { return .skipped(.ambiguousPrimary) }
        let matches = try await secondaryMatches(identity)
        guard let match = matches.first else { return .skipped(.missingSecondary) }
        guard matches.count == 1 else { return .skipped(.ambiguousSecondary) }
        guard !match.isInSpamOrTrash else { return .skipped(.excludedSecondary) }
        return .paired(match)
    }
}
