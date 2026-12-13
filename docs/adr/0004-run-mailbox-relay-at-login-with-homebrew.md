# Run Mailbox Relay at login with Homebrew

Homebrew manages Mailbox Relay as a LaunchAgent for the signed-in macOS account. The relay stores the Primary and Secondary mailbox refresh tokens in separate items in that account’s login Keychain. This keeps scheduling and credential access within the same desktop account.

## Consequences

After a reboot, sync resumes only once the operator signs in to the desktop. Before enabling writes, verify that the installed LaunchAgent can refresh both grants and identify both mailboxes in that session. First activation requires live pairing validation and explicit operator approval before applying any changes from the [initial checkpoint](0006-index-mailboxes-in-the-background.md).

When the deployment or grants change, the LaunchAgent collects fresh authentication evidence while writes remain paused. Renewing approval for the same mailbox pair preserves the checkpoint and Pending updates so the next sync can replay changes from the pause.

This deployment supports cloud-only digest agents. For each agent, the operator records in the private activation approval that it uses its own Gmail connection, has no access to the Mac, and holds no copy of the relay credentials.

## Considered options

The previous deployment used a system LaunchDaemon, a dedicated service account, and the System Keychain (ADR 0003). We dropped that approach because running before desktop login is no longer required.
