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

For an unconfigured source build, start the Google Cloud setup guide from the checkout.

```sh
swift run mbrelay setup
```

Use a separate Personal mode project for each mailbox. Follow the
[Homebrew deployment guide](docs/deployment-validation.md) to install the
signed binaries, enroll both grants, validate pairing, and approve sync.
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
