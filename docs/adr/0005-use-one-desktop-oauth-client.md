# Use one Desktop OAuth client for local Gmail authorization

For public distribution, Mailbox Relay will use one Desktop OAuth client in a dedicated, publisher-owned External Google Cloud project so users can connect both mailboxes without creating Google Cloud projects. Each Mac will authorize and refresh both grants directly with Google, keeping tokens and mailbox data off publisher servers. The Primary mailbox retains `gmail.metadata` and the Secondary mailbox retains `gmail.modify`, with separate refresh tokens in the login Keychain as in [ADR 0004](0004-run-mailbox-relay-at-login-with-homebrew.md).

## Consequences

The maintainer will own the dedicated project through their existing personal Google account. The OAuth consent screen will identify the app as Mailbox Relay. Use `support@ankitgoyal.io` for support and privacy inquiries and confirm its eligibility in Google's support email selector.

The publisher takes responsibility for Google verification and monitoring [Gmail API quotas](https://developers.google.com/workspace/gmail/api/reference/quota). All installations share the project's rate limit, while each Google account also has its own limit within the project. Sync depends on the user's Mac being awake, signed in and online.

Use the free Standard Tier for the Gmail API. If demand exceeds the shared quota, sync may be delayed while clients back off and retry. Revisit paid capacity only if observed usage warrants it.

GitHub Actions will supply the official Desktop client configuration from repository secrets at release build time. Contributors can supply their own client configuration when building from source. Assume anyone with the binary can extract the client configuration. Keep user grants separate from build inputs.

Keep the product name Mailbox Relay and the GitHub repository `ankitgoyalio/mailbox-relay`. Use `mbrelay` for the CLI and Homebrew formula. Host the public homepage and privacy policy at `https://mbrelay.ankitgoyal.io`. Deploy the static site automatically from this repository through GitHub Pages. The site has no role in the Desktop OAuth callback and will use no analytics, cookies, tracking scripts or third-party JavaScript.

## Disconnect, removal and privacy

Before revocation, warn that other installations using the same Google account and project can lose access. Neither command changes Gmail messages. Limit local cleanup to the selected environment.

- `mbrelay disconnect` stops background sync, revokes both Google grants and removes both Keychain credentials. Keep the configuration and database, including the checkpoint and pending updates, for the same mailbox pair.
- `mbrelay uninstall` requires explicit confirmation before deleting local data. Stop and unregister the service, revoke both grants, remove the credentials, delete the relay's database, configuration, logs and validation files, and remove the Homebrew installation.
- If Google is unreachable, allow local uninstall. Report which grants could not be confirmed revoked and direct the user to [Google Account Connections](https://myaccount.google.com/connections) for each affected account.

The CLI and service send no usage analytics, installation events, crash reports or diagnostics to the publisher. Users choose whether to share diagnostics. Rotate local operational logs to retain the most recent 30 days. Keep required approval evidence, the active database and the checkpoint outside log rotation.

## Rollout

Target zero verification expenditure. If Google requires a paid assessment, pause for the maintainer's decision before committing to any cost. Wait for both branding and restricted scope approval before promoting the preconfigured Homebrew release. See the [production review checklist](../oauth-verification.md).

Use one Mailbox Relay logo across the website, OAuth consent screen, GitHub repository and macOS notifications.

Follow [Google's OAuth policies](https://developers.google.com/identity/protocols/oauth2/policies) by keeping development and production in separate projects. Each environment uses one Desktop client for both mailbox roles. Isolate development and production Keychain entries, databases and configuration directories. Test privately with the maintainer's two Gmail accounts before submitting for public verification.

Development builds may accept temporary grants and must warn that [External Testing grants](https://support.google.com/cloud/answer/15549945) for Gmail expire seven days after each account consents. Production retains the durable grant requirement. The absence of an explicit refresh token lifetime does not establish durability. Reconnecting the same mailbox pair preserves the checkpoint and pending updates, subject to renewed approval and history gap recovery.

When authorization fails permanently, identify the affected mailbox in `mbrelay status` and send a deduplicated native macOS notification without email contents. Support `mbrelay reconnect primary` and `mbrelay reconnect secondary` independently. With no mailbox argument, reconnect both.

Once the shared flow is validated, retire manual client JSON enrollment. The only existing installation is the maintainer's pre-release copy, so use a clean installation instead of building a migration path. Back up local state before resetting it. A clean installation establishes its own [initial checkpoint](0006-index-mailboxes-in-the-background.md) before rebuilding the Primary mailbox index.
