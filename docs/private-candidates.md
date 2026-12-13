# Private Homebrew candidates

The manual **Private Homebrew candidate** workflow runs from the default
branch on a disposable macOS runner. It builds for that runner’s architecture.
It has read-only repository access and no promotion step. Google Cloud setup
stays local. Never put user consent codes, grants, mailbox data, service
accounts or the recipient private key in Actions.

## Before a separately authorized run

Protect the GitHub environments `candidate-development` and
`candidate-production` with default-branch restrictions and required reviewers.
Keep these secrets scoped to each environment. Do not define repository or
organization fallbacks. Review the exact commit before approving the job.

| Secret | Value |
| --- | --- |
| `DESKTOP_CLIENT` | The matching project's complete Google Desktop client JSON |
| `SIGNING_P12` | Base64 of a password-protected signing identity export |
| `SIGNING_PASSWORD` | Export password |
| `SIGNING_SHA1` | Stable leaf certificate fingerprint, 40 hexadecimal characters without separators |
| `RECIPIENT_CERT` | Trusted recipient’s public RSA X.509 encryption certificate in PEM format |

Verify the project and recipient certificate out of band. Use the same
signing certificate for the CLI, Keychain helper and Mailbox Relay app across
upgrades. Append `.keychain` and `.notifications` to the CLI identifier for
the helper and app respectively, after `-dev` for development.
Choose the environment and a fresh numeric X.Y.Z version when dispatching.

The job verifies all three signatures, installs a private file-based formula,
checks help, setup with closed input, fixture status and helper lookup, and
registers and checks the LaunchAgent. The runner needs a GUI login session.
The service has no live configuration and cannot sync. The job stops the
service before delivery. A missing prerequisite blocks delivery.

## Inspect and install on an isolated Mac

Actions artifacts may be publicly readable. Only the CMS-encrypted bundle
is uploaded, with one-day retention. Download and unzip the artifact into a
private directory outside the checkout. Compare the encrypted file’s SHA-256
against the trusted run summary **before decrypting**. CMS encryption alone
does not authenticate the sender. Stop on any mismatch.

Use a clean checkout of the exact revision in the run summary. In Fish, set
`private` to the absolute path of a new private working directory containing
the downloaded ciphertext and your recipient certificate and key. Use the
same CPU architecture as the runner.

```fish
umask 077
shasum -a 256 "$private/candidate.cms"
```

After verifying the digest, decrypt and check the manifest against the run
summary. The local formula command verifies the checkout revision and the
archive checksum and renders the same template used by CI.

```fish
openssl cms -decrypt -binary -inform DER -in "$private/candidate.cms" -recip "$private/recipient.pem" -inkey "$private/private.pem" -out "$private/bundle.tar"
tar -xf "$private/bundle.tar" -C "$private"
cat "$private/manifest.json"
python3 Deployment/candidate.py formula "$private" > "$private/candidate.rb"
```

On a fresh test Mac with no existing installation or candidate tap, use
`mbrelay-dev` for development or `mbrelay` for production. Stop if any step
fails. Keep the decrypted archive, local tap and Homebrew cache private.

```fish
set name mbrelay-dev
set tap local/mbrelay-candidate
brew tap-new --no-git "$tap"
cp "$private/candidate.rb" (brew --repository "$tap")/Formula/$name.rb
brew trust --formula "$tap/$name"
brew install "$tap/$name"
brew test "$tap/$name"
$name --environment
$name --help
```

For separately authorized validation, run `$name setup` and check `$name status`.
Real browser consent, login Keychain refresh after relaunch, activation
and live sync require separate [deployment validation](deployment-validation.md).
Public promotion also requires branding and restricted-scope approval.

## Check reconnect alerts on the isolated Mac

Use only separately authorized test accounts. After activation, invalidate
one test grant and allow notifications when macOS asks. Confirm a single
Mailbox Relay alert with the blue envelope icon, affected mailbox role
and environment-specific reconnect command. Check that no account address,
mail or credentials appear. Wait through several LaunchAgent runs and
a login session restart. The alert should appear only once.

Reconnect and verify that `status` clears the warning after a successful
scheduled check. Repeat the incident and expect a fresh alert. Repeat with
notifications disabled and confirm that `status` still gives the role and
reconnect command. Delivery is best effort. A denied or unavailable alert
is not retried during the same incident. Verify that the other environment
remains unchanged.
