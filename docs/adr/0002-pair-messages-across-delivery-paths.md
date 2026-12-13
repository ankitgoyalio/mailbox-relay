# Pair messages across delivery paths

Mailbox Relay considers an RFC `Message-ID` shared by exactly one message in each mailbox sufficient to form a **Message pair**, subject to validation against the actual Gmail forwarding setup. This includes direct delivery to both mailboxes because eligibility follows message identity even when a forwarding filter did not fire.

Archived messages remain eligible for updates and previews. Spam and Trash messages are ineligible for updates and previews, and still count when checking uniqueness. Skip ambiguous matches immediately. If a copy has yet to appear in the **Secondary mailbox**, retry for an hour before reporting it as unmatched. For changes made during setup, that hour begins when the relay first processes the change after activation. A later **Read-status change** can start a new lookup.

Before enabling writes, validate exact matches for the normal forwarding and direct-delivery paths and verify that ambiguous matches are skipped. Review a pairing failure on a normal delivery path before activating that path.
