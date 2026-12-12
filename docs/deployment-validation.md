# Deploy and validate Mailbox Relay

The system LaunchDaemon runs `sync` at boot and every 60 seconds. Before
activation it refreshes both grants, verifies their Gmail profiles and logs
read-only deployment evidence. The validation commands use Gmail reads and
leave the relay database untouched. Google's OAuth token exchange uses HTTPS
POST. The existing forwarding filters continue to control delivery.

## Prepare the Mac mini

Run setup from the checkout on the intended Mac. In step 3, setup builds and
signs the relay and Keychain helper, creates the dedicated `_mailboxrelay`
service account, and installs the system files. macOS may ask for your Mac
administrator password to make those changes and later to save the Gmail
grants in the System Keychain. Google consent happens separately in your
browser.

Setup reuses a protected installation with the same mailbox addresses.
It preserves existing binaries, configuration, evidence and credentials.
You can retry an interrupted installation to create missing files. Setup
stops if a path has unexpected permissions, the account configuration
differs, or only one Keychain item exists. Review the specific error before
changing any existing installation.

Confirm that any digest execution identity on the Mac cannot assume the
relay UID or modify the deployment as root. The relay service account does
not need password login, admin membership, SSH access, or a writable home.

## Enroll separate OAuth grants

Run the setup wizard from the checkout before enrolling either grant.

```sh
swift run mailbox-relay setup
```

Sign in to both Gmail accounts in the same browser and enter their addresses.
Each step shows the full URLs to open or copy. Check the account and project
shown by the console before making changes. Press Ctrl+C to quit.

Open each mailbox's Personal mode link as that mailbox,
then create or select its own Personal mode Google Cloud project and download
its Desktop client JSON. Only the Google Account that created the Personal
app can authorize it. Personal mode grants avoid the seven-day Testing
expiry. Workspace administrator restrictions can still apply. Use a new
Personal project if your existing project is already Internal or External
and you want to move to Personal mode. [Google Auth Platform Personal mode](https://support.google.com/cloud/answer/15544987)

Enable Gmail API in each project and keep the Desktop client JSON files
private on the Mac. At setup's file prompts, enter the paths to the two JSON
downloads. Setup reads the project IDs from the files and prints links to
the matching Gmail API pages. Record that both apps use Personal mode.

At step 3, press Enter to prepare the Mac and authorize, or type `later` to
finish Google Cloud configuration without installing the relay. Open each
consent link on the same Mac. Setup verifies both accounts and scopes before
enrolling the grants, then verifies the installed grants as the relay service
account. It requests `gmail.metadata` for
Primary and `gmail.modify` for Secondary using Google's desktop OAuth flow
with a loopback callback, PKCE, and offline access.
[Google OAuth for Desktop Apps](https://developers.google.com/identity/protocols/oauth2/native-app)

The installed helper creates separate items in
`/Library/Keychains/System.keychain`, with accounts `primary` and
`secondary` under service `io.ankitgoyal.mailbox-relay.oauth`. It restricts
decryption to the installed relay binary and rejects duplicate items. The
relay checks both its real and effective UID before any Keychain operation
and disables Keychain prompts. Use Keychain Access as the host owner for
intentional changes to existing items. A binary replacement or credential
rotation requires rechecking the ACLs and repeating validation.
[Apple guidance for system daemon Keychains](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)

Setup loads the LaunchDaemon for read-only validation on a fresh deployment.
It leaves an already loaded job alone. If it finds an existing checkpoint,
custom state path, or approval file, review the relay state before starting
the job. Use these commands to check the deployment.

```fish
sudo launchctl print system/io.ankitgoyal.mailbox-relay
sudo tail -n 1 /var/log/mailbox-relay/validation.jsonl
sysctl -n kern.bootsessionuuid
```

Require a successful refresh and verified profiles before scheduling the
reboot. The relay compares each returned scope set to the single allowed scope
and rejects a refresh without an explicit scope. It reports role names and
status codes without response bodies, credentials or addresses.

## Observe post-reboot authentication and digest denial

Record the boot UUID before reboot. Arrange a reboot and any FileVault unlock
that leaves the desktop at the login window. From an authorized headless
administrative session, verify the current boot UUID and the system job's
program, run state and exit status. Read the latest validation record. Require
a new boot UUID matching the record, the expected service UID, both verified
scopes and profiles, and `consoleAtLoginWindow: true`. Record that no desktop
login occurred before this result. The relay checks the console at the
beginning and end of the refresh. The host owner verifies the reboot, unlock
and absence of a prior desktop login.

```fish
sysctl -n kern.bootsessionuuid
sudo launchctl print system/io.ankitgoyal.mailbox-relay
sudo tail -n 1 /var/log/mailbox-relay/validation.jsonl
```

For a digest agent that can execute on the relay Mac, run the probe below
from its actual execution context.
Preserve the execution UID and security session used by the normal digest
launcher. A shell under a different UID or in a different security session
cannot establish denial for that agent.

```fish
/Library/MailboxRelay/mailbox-relay-keychain probe
```

The probe attempts two direct, noninteractive Security framework reads, then
runs the installed relay's `verify-auth` as the same UID. Require `passed:
true`, two explicit authorization or interaction denials, and
`trustedRelayDeniedBeforeLookup: true`. Treat missing items and other
Security errors as inconclusive. Correlate with successful reads by the
daemon on the same boot to distinguish denial from a locked Keychain.
Record the mapping from digest context to probed UID. Keep any pre-login
daemon record before starting a desktop session for the mailbox checks.

For a cloud-only digest context, confirm that it uses a separate Gmail
connection, has no execution path or login access to the relay Mac, and has
no copy of the relay's OAuth credentials. Record the operator's confirmation
of those three conditions. If the digest can execute on the Mac, require the
local probe from its actual execution context.

## Validate known delivery paths and transitions

Choose three existing examples where you know how the messages were addressed
and whether the forwarding filter matched:

- A message sent only to Primary and forwarded to Secondary.
- A message directly addressed to both accounts without a matching filter.
- A message directly addressed to both accounts with a matching filter.

Use Gmail's **Show original** to copy only the RFC `Message-ID` from each
of the two observed copies into the corresponding fields in a private copy
of [the example plan](../Deployment/validation-plan.example.json). Keep the plan
off shared storage. The code checks the supplied header values and looks up
exact matches independently. The operator confirms the actual delivery paths.
If an expected Secondary copy never arrived, record the failed path and
investigate before activation.

Start with the existing forwarded Primary example unread. Capture the
checkpoint using the installed relay as the service user.

```fish
sudo -u _mailboxrelay /Library/MailboxRelay/mailbox-relay --config /Library/MailboxRelay/relay.json validation-checkpoint
```

Put the returned string in `startHistoryId`. In Gmail, mark that one Primary
message read, then mark it unread. Avoid other label actions on that example
during the check. These are operator actions. Run the validator after Gmail has
recorded them. Store the input plan temporarily with mode 0600 and ownership
by `_mailboxrelay` in its private state directory.

```fish
sudo -u _mailboxrelay /Library/MailboxRelay/mailbox-relay --config /Library/MailboxRelay/relay.json validate-mailboxes /var/db/mailbox-relay/validation-plan.json
```

Require `environment: live` and `passed: true`. Each delivery path must show
one exact match in each mailbox. The reported history must show read followed
by unread on the existing example. Review the aggregate mismatch counts and
pairing exceptions in `preview`. Inspect individual rows privately with the
normal `preview` command if needed. Review any ordinary delivery path failure
before activation. Missing, mismatched or ambiguous samples fail the check.

The aggregate counts describe an observation window. Gmail reads span API
requests, so choose settled examples. When Gmail deduplication prevents a
live ambiguity example, retain the result of the loopback CLI test for
ambiguous pairs including duplicates in Spam and Trash. The fixture test
establishes skip behavior. The live report establishes the deployment's
observed pairing results.

## Retain evidence for activation

Copy the redacted JSON records into the root-only evidence directory
`/var/db/mailbox-relay-evidence`. Retain the successful post-reboot job record,
one probe record per local digest context, the live mailbox validation report,
and the ambiguity test outcome. Record cloud digest confirmations, the
reviewed Git commit, prior boot UUID,
job verification, confirmed delivery paths, known actions, durable grant
configuration, and preview review as operator observations. Keep the sample
plan, raw headers, Gmail message IDs, history IDs and account addresses out
of this evidence. Remove the private plan from the host when finished.

Use the schema version 2 records for the post-reboot check, the mailbox review,
and the digest probes. Run the probes and mailbox validation after the successful
post-reboot record, during that same boot. The records identify the boot session
and bind validation to the host, installed binary, configuration, and LaunchDaemon.
The authentication and mailbox records include a fingerprint of the enrolled
grant pair. Keep these records with the deployment evidence.

## Approve live sync

After reviewing the evidence and deciding to enable writes, prepare a
`sync-approval.json` document in the root-only evidence directory. Use the
entire JSON objects emitted by the relay and the Keychain probe. The document
has these fields.

| Field | Value |
| --- | --- |
| `schemaVersion` | `1` |
| `approved` | `true` when the operator approves live sync |
| `authentication` | The successful pre-login record from `validation.jsonl` |
| `mailboxes` | The passing live `validate-mailboxes` record |
| `digestProbes` | An object mapping each digest context name to its passing Keychain probe record |
| `observations` | The operator's observations described below |

In `observations`, set `priorBootSession` to the recorded boot UUID from before
the reboot. Set `digestContexts` to an object mapping every local digest
context name to its probed numeric UID. Set `cloudDigestContexts` to an object
mapping every cloud-only digest context name to its operator confirmations
`usesSeparateGmailConnection`, `hasNoRelayHostAccess`, and
`hasNoRelayCredentials`. Each must be `true`. For a cloud-only deployment,
use empty objects for `digestContexts` and `digestProbes`. Record each of
these checks as `true` only after it has been completed.

- `launchDaemonVerified` and `noDesktopLoginBeforeVerification`
- `durableGrantsVerified`
- `deliveryPathsAndActionsVerified` and `previewReviewed`
- `ambiguitySkipVerified`

During the same post-reboot session, install the approval as root and run the
explicit activation command.

```fish
sudo install -o root -g _mailboxrelay -m 0640 /var/db/mailbox-relay-evidence/sync-approval.json /Library/MailboxRelay/sync-approval.json
sudo -u _mailboxrelay /Library/MailboxRelay/mailbox-relay --config /Library/MailboxRelay/relay.json activate --approve
sudo -u _mailboxrelay /Library/MailboxRelay/mailbox-relay --config /Library/MailboxRelay/relay.json status
```

Activation verifies the mailbox profiles and captures a fresh Primary
checkpoint. It replaces the Primary identity index, clears earlier Pending
updates, and records activation in one SQLite transaction. Activation performs
Gmail reads only. The next daemon run can apply eligible changes since that
checkpoint. Preview mismatches require a separate cleanup decision. Repeating
activation with the same approval preserves the current checkpoint.

An activated deployment keeps syncing across later boots with the same installed
files, enrolled grant pair, service UID, and approval. The `status` command
shows activation, the last successful run, Pending updates, and a pause reason.
Remove the installed approval to pause live writes. Stop the job before
deployment changes that must wait for all in-flight requests to finish. Repeat
validation and approve again after replacing the binary, changing the
configuration or LaunchDaemon, rotating grants, or changing digest execution
identities. For a History gap, follow the [recovery guide](history-gap-recovery.md).
## Run at desktop login with Homebrew

Use the Homebrew service when the relay should run in the Mac account's desktop
session. It uses separate items in that account's login Keychain. The operator
signs in to the desktop after a reboot before the relay can resume.

Build and sign the relay and the Keychain helper with a stable signing identity.
Use different signing identifiers for the two executables. Then run the installer
as the signed-in desktop account, using the existing configuration as the source
of the two mailbox addresses.

```fish
/bin/bash Deployment/install-login-service.sh /path/to/signed/binaries /path/to/existing/relay.json
```

The installer creates a private configuration and state directory in the
account's Library and starts a Homebrew LaunchAgent. It installs a local
formula using the signed binaries and their archive checksum.

Authorize the two Gmail accounts from a terminal. For an SSH terminal, forward
the same loopback port on the client and the Mac, then use `--callback-port` with
that port. Open the two consent URLs in the client browser.

```fish
mailbox-relay enroll-login /path/to/primary.json /path/to/secondary.json
```

Verify both profiles in `~/Library/Application Support/MailboxRelay/validation.jsonl`
from the Homebrew service before running the mailbox validation. Use the matching
login-mode authentication record and full mailbox report to prepare the private
approval file in that same directory. Use `launchAgentVerified: true` in the
observations. The authentication record must identify the logged-in account and
its LaunchAgent. The cloud digest confirmations and explicit activation still
apply. Run the approval and status commands as the desktop account with
`--config "$HOME/Library/Application Support/MailboxRelay/relay.json"`.
