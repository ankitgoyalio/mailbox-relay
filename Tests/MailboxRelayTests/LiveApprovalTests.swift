// LiveApprovalTests.swift

import Testing
@testable import MailboxRelay

struct LiveApprovalTests {
    @Test
    func cloudOnlyApprovalRequiresExplicitIsolationForEveryDigest() {
        let isolated = LiveApproval.CloudDigestContext(
            usesSeparateGmailConnection: true, hasNoRelayHostAccess: true, hasNoRelayCredentials: true
        )
        let cloud = ["morning": isolated, "evening": isolated]
        #expect(LiveApproval.digestContextsCovered(local: [], cloud: cloud, probed: []))
        #expect(!LiveApproval.digestContextsCovered(local: [], cloud: [:], probed: []))
        #expect(!LiveApproval.digestContextsCovered(local: [], cloud: cloud, probed: ["morning"]))
        #expect(!LiveApproval.digestContextsCovered(local: [], cloud: ["": isolated], probed: []))

        for (separateConnection, noHostAccess, noRelayCredentials) in [
            (false, true, true), (true, false, true), (true, true, false)
        ] {
            let incomplete = LiveApproval.CloudDigestContext(
                usesSeparateGmailConnection: separateConnection,
                hasNoRelayHostAccess: noHostAccess,
                hasNoRelayCredentials: noRelayCredentials
            )
            #expect(!LiveApproval.digestContextsCovered(
                local: [], cloud: ["morning": isolated, "evening": incomplete], probed: []
            ))
        }
    }

    @Test
    func rejectsLocalDigestsEvenWithMatchingProbes() {
        let isolated = LiveApproval.CloudDigestContext(
            usesSeparateGmailConnection: true, hasNoRelayHostAccess: true, hasNoRelayCredentials: true
        )
        #expect(!LiveApproval.digestContextsCovered(local: ["local"], cloud: [:], probed: ["local"]))
        #expect(!LiveApproval.digestContextsCovered(
            local: ["local"], cloud: ["cloud": isolated], probed: ["local"]
        ))
        #expect(!LiveApproval.digestContextsCovered(local: ["local"], cloud: ["cloud": isolated], probed: []))
        #expect(!LiveApproval.digestContextsCovered(
            local: ["local"], cloud: ["local": isolated], probed: ["local"]
        ))
    }
}
