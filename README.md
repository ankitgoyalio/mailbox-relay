<img src="brand/github.png" width="80" height="80" alt="">

# Mailbox Relay (`mbrelay`)

Mailbox Relay syncs read status from a Primary Gmail mailbox to a Secondary
mailbox. Homebrew runs the relay at desktop login and every 15 minutes
while you are signed in to the Mac. Each Gmail grant lives in a separate login Keychain item.

After installing a signed, configured Homebrew build, run `mbrelay setup`
in a desktop terminal. Enter the two mailbox addresses and confirm each
account in the browser. Use `mbrelay status` to check progress. Development
builds use `mbrelay-dev`. Follow the [deployment guide](docs/deployment-validation.md)
to validate pairing and explicitly approve sync.

To request an immediate run, use `mbrelay sync now` or `mbrelay-dev sync now`.
The LaunchAgent runs in the background. Check the last successful run with
`mbrelay status` or `mbrelay-dev status`.

The current queue includes changes waiting for a Secondary copy. Each
waiting item shows its one-hour lookup deadline in UTC. If a complete
Secondary index still matches Gmail history, the relay can skip a repeat
search until the deadline. A live lookup resolves the final outcome.
Cumulative counts include earlier runs. Skipped updates are grouped by
reason, including duplicate matches. Unmatched updates had no confirmed
pair within the hour. Neither count represents a current sync failure.

Contributors can [build with their own Desktop OAuth client](docs/oauth-projects.md#build-a-configured-relay-on-macos).
Supply one client per environment at build time. Plain SwiftPM builds support
fixture tests and cannot enroll live accounts. Follow the
[Homebrew deployment guide](docs/deployment-validation.md#build-and-install-locally)
to sign and install a configured build.
[Renewing approval](docs/deployment-validation.md#renew-approval) preserves
your checkpoint and pending work.

## Formatting

Use [SwiftFormat 0.64.8](https://github.com/nicklockwood/SwiftFormat/releases/tag/0.64.8)
to match the pull request check. Run these commands from the repository root
with `swiftformat` on your PATH.

```sh
# Apply formatting
swiftformat Package.swift Sources Tests Deployment

# Check formatting
swiftformat --lint Package.swift Sources Tests Deployment
```
