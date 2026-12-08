# Mailbox Relay

Mailbox Relay syncs read status from a Primary Gmail mailbox to a Secondary
mailbox. Start Google OAuth setup from the CLI.

```sh
swift run mailbox-relay setup
```

Enter both mailbox addresses and the paths to the downloaded Desktop client
JSON files. Setup uses a separate Personal mode Google Cloud project for each
mailbox. It prepares the Mac for the relay service and guides you through
granting access. macOS may ask for your Mac administrator password to install
the service and save its Gmail grants in the System Keychain.

See the [deployment and validation guide](docs/deployment-validation.md) for
grant enrollment, installation, and live validation.
