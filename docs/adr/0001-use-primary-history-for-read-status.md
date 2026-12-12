# Use primary Gmail history to drive read-status updates

Mailbox Relay uses Gmail's `UNREAD` label transitions on existing messages as evidence of a **Read-status change** in the **Primary mailbox**. Gmail history gives the same signal for actions by a user, a filter, or another client. The latest eligible primary change supersedes earlier pending changes for that message. A **Read-status mismatch** alone leaves the state in the **Secondary mailbox** intact because a snapshot cannot establish that the primary read status changed.

Live sync begins at a fresh checkpoint when writes are first enabled. Renewing approval preserves that history continuity. A **History gap** pauses writes until the operator reviews a read-only preview and approves a fresh checkpoint. The relay reports and retires pre-gap **Pending updates** when establishing that checkpoint because the gap may contain later changes. Any cleanup based on a preview requires separate approval.
