# Keep relay credentials in the System Keychain

Mailbox Relay runs as a dedicated macOS service user through a system LaunchDaemon and keeps distinct Gmail refresh tokens in the System Keychain. The system boot context can use the file-based keychain after any FileVault unlock, so the service can refresh both grants without a desktop login. Validate access under the daemon and denial under the execution identity of each digest agent that can run on the Mac before enabling writes.

For a cloud-only digest agent, the operator confirms that the agent uses its own Gmail connection, has no access to the Mac, and has no copy of the relay credentials. Include those confirmations in the protected activation record.
