# Keep relay credentials in the System Keychain

Mailbox Relay runs as a dedicated macOS service user through a system LaunchDaemon and keeps distinct Gmail refresh tokens in the System Keychain. The system boot context can use the file-based keychain after any FileVault unlock, so the service can refresh both grants without a desktop login. Validate access under the daemon and denial under the digest agents' execution identity before enabling writes.
