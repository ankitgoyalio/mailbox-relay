# Deploy and validate Mailbox Relay

See [private Homebrew candidates](private-candidates.md) for the manual signed release workflow and isolated installation.

Homebrew runs `sync` at desktop login and every 15 minutes through the
signed-in account’s LaunchAgent. After a restart, sign in to resume sync.
The account owns the relay state and keeps the two refresh tokens in separate
login Keychain items. See [ADR 0004](adr/0004-run-mailbox-relay-at-login-with-homebrew.md).

## Choose an environment

Source builds default to development, including release builds. The build flag
`MBRELAY_PRODUCTION` selects production at compile time. Use separate OAuth
projects and grants. Run `mbrelay-dev --environment` or `mbrelay --environment`
to check the installed build before enrollment or approval.

| Resource | Development | Production |
| --- | --- | --- |
| Homebrew formula and command | `mbrelay-dev` | `mbrelay` |
| LaunchAgent | `sh.brew.mbrelay-dev` | `sh.brew.mbrelay` |
| Application Support directory | `MailboxRelay-dev` | `MailboxRelay-production` |
| Login Keychain service | `io.ankitgoyal.mailbox-relay.oauth.login-dev` | `io.ankitgoyal.mailbox-relay.oauth.login-production` |
| Relay signing identifier | `io.ankitgoyal.mbrelay-dev` | `io.ankitgoyal.mbrelay` |

Each directory holds its own configuration, SQLite database, lock, logs and
approval. An untagged live configuration needs a fresh installation. Never
point one build at the other installation or copy its approval.

The unsuffixed pre-release data directory and Keychain service belong to a
separate installation. Setup and removal leave those resources in place.

## Set up a configured Homebrew build

After installing a [configured release](oauth-projects.md#build-a-configured-relay-on-macos),
run `mbrelay setup` in the signed-in desktop account’s terminal. For development,
use `mbrelay-dev setup`. On first use, enter the two distinct mailbox addresses.
Setup creates the private configuration and registers the Homebrew service.
Retry setup after a failed start. Existing configurations keep their addresses.
On a configured installation, setup verifies both grants and reports the
current sync state. Rerunning it leaves an active relay running and preserves
the checkpoint, pending updates and completed validation.
Use `mbrelay status` or `mbrelay-dev status` to check the selected installation.

The system browser opens first for the Primary mailbox and then for the
Secondary mailbox. Both use the same Desktop client. Cancel either consent
to stop before saving. After enrollment, continue with live validation and
explicit approval below. For the validation commands, set `relay` to
the command in the table, `relay_dir` to the matching directory under
`$HOME/Library/Application Support`, and `config` to `$relay_dir/relay.json`.

## Build and install locally

Contributors can [supply their own Desktop client](oauth-projects.md#build-a-configured-relay-on-macos)
for both roles. Keep the download private and outside the checkout. Build
the relay, Keychain helper and notification app together for development.

```fish
python3 Deployment/build.py development /private/path/development.json .build/configured-dev --with-helper
```

For production, select `production`, its own client and a separate output directory.
Sign all three components with the same stable certificate. Use the relay identifier
in the table and append `.keychain` for its helper and `.notifications` for
the app. Sign the whole app bundle. Verify the installation with
`.build/configured-dev/mbrelay --verify-installation` before installation.
Place the signed `mbrelay`, `mbrelay-keychain` and `Mailbox Relay.app` in
one directory. Make a private copy of [the example configuration](../Deployment/relay.example.json)
and set both mailbox addresses, or reuse a configuration for that pair.

Run the installer from the checkout as the signed-in desktop account.
It copies the mailbox addresses, sets `runAtLogin` to true, installs a local
Homebrew formula and starts the LaunchAgent.

```fish
set relay mbrelay-dev
set relay_dir "$HOME/Library/Application Support/MailboxRelay-dev"
/bin/bash Deployment/install-login-service.sh development /path/to/signed/binaries /path/to/relay.json
set config "$relay_dir/relay.json"
brew services info "$relay"
```

For production, select `production`, `mbrelay` and `MailboxRelay-production` together.
Use the same Fish session for the commands below. Keep the directory private
(mode 0700) and its configuration, plans and approvals private (mode 0600).
Keep the SQLite database and lock file in place during upgrades.

## Enroll separate OAuth grants

```fish
$relay setup
$relay --config "$config" verify-auth
```

The Primary grant requires `gmail.metadata` and the Secondary grant requires
`gmail.modify`. Enrollment verifies existing grants when both are present.

For SSH on an already configured installation, forward the same loopback
port on both machines. In place of `$relay setup`, run
`$relay enroll-login --callback-port PORT` and open the consent URLs in
the client browser.

## Local diagnostics and sharing

The CLI and service send no analytics, installation events, crash reports or
diagnostics to the publisher. Scheduled runs write private files (0600) in
`Logs-development` or `Logs-production` (0700) inside the selected relay
directory. Each configured command, including scheduled sync, removes daily
logs older than today and the preceding 29 UTC dates. Cleanup resumes on the
next configured run after a pause.

Earlier Homebrew services wrote `validation.jsonl` and `validation.err` beside
`relay.json`. When the configuration names the matching environment, the relay
applies the same cutoff to each file’s last modification date in UTC, even
before the daily log directory exists. It removes each expired file as a
whole and skips symbolic links, hard-linked files and files owned by others.

The validation JSON lines contain sync times, counts and health flags or authentication
evidence with scopes, local identifiers and fingerprints. Errors record the
time and a generic failure notice. Use `status` for troubleshooting. The
database, Checkpoint, Pending updates, validation reports and evidence copied
into `sync-approval.json` stay outside rotation.

Inspect recent indexing activity locally with the selected relay and directory.

```fish
set logs "$relay_dir/Logs-"($relay --environment)
tail -n 12 "$logs/indexing."(date -u +%F)".jsonl"
```

Each line covers one phase for the Primary or Secondary mailbox. Use
`startedAt` (UTC) to group records from the same inventory session. The
`scan` phase counts committed messages in `indexed`, including `reused`
messages from earlier pages. A resumed scan continues from a saved page.
A fully cached scan can reuse everything with `resumed` false. Throughput
counts only newly indexed messages per scan second, including retry delays.
`refresh` measures history reconciliation and inventory loading.
`finalRefresh` measures validation’s recheck after both scans finish.
Compare `seconds` separately for each mailbox since they can run concurrently.

`requests` counts Gmail attempts within the phase, including `retries`.
It excludes grant exchanges and setup checks. An error or cancellation
records `interrupted`. A forced termination can prevent the last line from
being written. A completed scan alone does not establish readiness for sync.
These private files follow the same 30-day rotation and contain no message
content, identifiers or credentials. The relay sends no telemetry.

To ask for help, review the output locally and copy only the relevant time,
environment and error or health summary into your support message. Remove
addresses, identifiers and fingerprints. Keep credentials, authorization
codes, message content, approval files and the database private.

## Request an immediate run

Run `mbrelay sync now` for production or `mbrelay-dev sync now` for development
from the signed-in desktop account. Each command uses its installed configuration
and asks launchd to start the verified Homebrew job. It leaves any running job
alone. If the relay is busy, check `$relay status` before retrying.

A successful request confirms that launchd accepted it. Check the last successful
run and pending updates with `$relay status`. While activation or renewal is
pending, the LaunchAgent can collect authentication evidence but writes stay
paused. Only the LaunchAgent records that evidence. A disconnect or history
gap blocks the request until you reconnect or recover.

## Verify the LaunchAgent

Before first activation and while approval is invalid, the scheduled job
refreshes both grants and reads both profiles. It records authentication
evidence in the daily JSON lines file. Check the most recent successful
record before starting mailbox validation. The error file exists only if
a scheduled run failed that day. To request fresh evidence now, run
`$relay sync now` and check the log after the job finishes.

```fish
set logs "$relay_dir/Logs-"($relay --environment)
set today (date -u +%F)
tail -n 5 "$logs/validation.$today.jsonl"
test -f "$logs/validation.$today.err"; and tail -n 5 "$logs/validation.$today.err"
id -u
```

Look for schema version 2, environment `live`, the selected
`deployment.environment`, `profilesVerified` true,
`consoleAtLoginWindow` false, both expected scopes, and your UID in
`serviceUID` and `deployment.loginUID`. Keep the complete record privately.
A sync event showing a pause is separate from this authentication record.
Use evidence from the same boot, installed binary, configuration, LaunchAgent
and grants for all validation steps. Keep credentials and message contents
out of the evidence.

## Reuse completed development inventories once after a binary upgrade

By default a changed executable invalidates both caches. For a binary-only
development upgrade, keep the previous signed build’s successful LaunchAgent
authentication record privately before upgrading. Save the exact single JSON
object from the scheduled log in an account-owned mode 0600 file outside
the installation. Use an absolute path without symlinks. This record identifies
the old cache only. Collect fresh scheduled evidence for the new build.

After the upgrade, before running validation or activation, run this command
once while writes are paused. Set `previous_auth` to the saved file.

```fish
mbrelay-dev --config "$config" carry-inventory "$previous_auth"
```

The command verifies the signed installation and current grants. It requires
the same host, login UID, environment, mailbox pair, configuration, LaunchAgent
and credentials. Both inventories must have finished pagination. It replays
Gmail history for each cache. If Gmail returns a 404 for changed metadata,
the relay lists all IDs, including Spam and Trash, to verify the missing
message and fetch metadata for additions.

Both the upgrade and 404 reconciliation require a positive profile total.
Gmail can report the full count or the count excluding messages in Spam or
Trash. The relay separately lists each label and checks that its exact IDs
match the reconciled metadata while history stays stable. It counts messages
with either label once when comparing totals and keeps all of them in the
inventory for duplicate detection.

The two caches update together. A failed check leaves both originals in
place and never starts a fresh scan. Retry after transient failures. If the
old history expired or the bindings differ, ordinary validation will need
to rebuild the affected inventories. The command leaves sync state, approval
and authentication evidence unchanged. Complete full validation before
approving the new build.

## Validate known delivery paths and transitions

Choose three existing examples where you know how the messages were addressed
and whether the forwarding filter matched.

- A message sent only to Primary and forwarded to Secondary.
- A message directly addressed to both accounts without a matching filter.
- A message directly addressed to both accounts with a matching filter.

Use Gmail's **Show original** to copy only the RFC `Message-ID` from each
mailbox into the corresponding fields in a private copy
of [the example plan](../Deployment/validation-plan.example.json). Keep the plan
off shared storage. The code checks the supplied header values and looks up
exact matches independently. The operator confirms the actual delivery paths.
If an expected Secondary copy never arrived, record the failed path and
investigate before activation.

Choose an existing forwarded example already unread in both mailboxes.
The validation read and unread actions count as ordinary changes. Replay
can mark a previously read Secondary copy unread. Capture the
checkpoint using the installed relay as the signed-in user.

```fish
$relay --config "$config" validation-checkpoint
```

Put the returned string in `startHistoryId`. In Gmail, mark that one Primary
message read, then mark it unread. Avoid other label actions on that example
during the check. These are operator actions. Run the validator after Gmail has
recorded them. Store the input plan temporarily with mode 0600 in
the private relay directory.

```fish
$relay --config "$config" validate-mailboxes "$relay_dir/validation-plan.json"
```

If a previous scan finished listing Primary but validation stopped during
refresh, you can check the forwarded sample separately with the same plan.

```fish
$relay --config "$config" diagnose-transitions "$relay_dir/validation-plan.json"
```

If the development upgrade rolled back, use the same private authentication
record from the previous signed binary to locate the cached sample.

```fish
mbrelay-dev --config "$config" diagnose-transitions "$relay_dir/validation-plan.json" --previous-auth "$previous_auth"
```

This read-only diagnostic looks up the forwarded header in the local Primary
inventory for the selected binary. The current grants and all other deployment
details must still match. It leaves the inventory unchanged, checks the Gmail ID
against current metadata and reads history from the plan checkpoint. It
requires exactly one cached match and exactly the read → unread sequence on
an existing message. It skips mailbox scans and cannot establish current
uniqueness, verify pairing, or produce activation evidence. Rerun
`validate-mailboxes` for the full report.

The validator scans both mailboxes in parallel. Each account spaces live
reads at least 250 ms apart and backs off independently. Progress appears
on stderr at the start, every 30 seconds and when each scan finishes.
Only the JSON evidence goes to stdout. Scheduled sync stays quiet.

Each line shows the mailbox role, indexed and reused counts, and the
average number of new messages indexed per second during this run.
Remaining counts and time estimates use the Gmail profile total, which can
change during a scan. A `?` means Gmail omitted the total. The ETA stays
unknown until the scan has measured throughput and has a usable total.
Wait for the final report even if the indexed count reaches the estimate.

If validation stops, rerun the same command. The relay saves each complete
page of up to 100 messages in a private SQLite inventory for that mailbox.
Both inventories include Spam and Trash for duplicate detection. They store
Gmail IDs, Message-ID headers, labels and scan positions beside the relay
database. Uninstall removes them. Keep these files private.

The relay checks each inventory against Gmail history before reuse. If a
page token or inventory history expires, the command fails. Retry to rebuild
the affected inventory. If the validation plan's own history has expired,
capture a new validation checkpoint and repeat the known actions instead.
First activation refreshes both inventories and retains the initial
Checkpoint. A saved inventory never grants approval.

Require `environment: live` and `passed: true`. All three paths can pass with
one eligible exact match in each mailbox. The forwarded example and direct
delivery without a matching filter always require this unique pair.

For `directWithFilter` only, direct delivery and forwarding can leave multiple
Secondary copies. Validation also passes this sample when the relay verifies
that it skips the duplicates. Check for one eligible Primary match, at least
two exact Secondary matches, `outcome: "skippedAmbiguousSecondary"` and
`paired: false`. The preview must count at least one Primary message with an
ambiguous Secondary identity. Sync leaves all copies untouched while the
identity remains ambiguous. An older `ambiguous` result cannot establish a
skip. Rerun validation to collect fresh evidence.

Missing or mismatched samples, duplicate Primary matches and any other
ambiguity fail the check. The reported history must show read followed by
unread on the existing forwarded example. Review the aggregate mismatch
counts and pairing exceptions in `preview`. Inspect individual rows privately
with the normal `preview` command if needed.

The aggregate counts describe an observation window. Gmail reads span API
requests, so choose settled examples. When Gmail deduplication prevents a
live ambiguity example, retain the result of the loopback CLI test for
ambiguous pairs including duplicates in Spam and Trash. The fixture test
establishes skip behavior. The live report establishes the deployment's
observed pairing results.

## Approve live sync

After review, prepare `sync-approval.json` in the private relay directory.
Use the complete evidence objects, keeping their original field names. Both
deployment records must include the same `launchAgentSHA256` value.

| Field | Value |
| --- | --- |
| `schemaVersion` | `1` |
| `approved` | `true` after operator review |
| `authentication` | The LaunchAgent authentication record collected before mailbox validation |
| `mailboxes` | The successful live mailbox validation report |
| `observations` | The confirmations below |

In `observations`, confirm `launchAgentVerified`,
`deliveryPathsAndActionsVerified`, `previewReviewed` and `ambiguitySkipVerified`
by setting each to `true` only after checking it. Record grant evidence in
the same object.

- For production, set `durableGrantsVerified` to `true` only after independently
  verifying both grants and the project's publishing status. An omitted refresh
  token lifetime proves nothing about durability. Production rejects explicit
  refresh token lifetimes and any approval with `temporaryGrantsAccepted: true`.
- For development with External Testing, set `durableGrantsVerified` to `false`
  and `temporaryGrantsAccepted` to `true`. Each account needs new consent seven
  days after it authorizes Gmail access, even if Google omits the lifetime.
  Ordinary access tokens refresh automatically. Keep development evidence in
  its own installation. All other validation and approval checks still apply.

Homebrew deployment requires cloud-only digest agents. In
`cloudDigestContexts`, include an entry for every agent keyed by its name.
Each entry must confirm `usesSeparateGmailConnection`, `hasNoRelayHostAccess`
and `hasNoRelayCredentials` as `true`. At least one agent must be recorded.

During the same boot session, run the following as the desktop account.

```fish
chmod 600 "$relay_dir/sync-approval.json"
$relay --config "$config" activate --approve
$relay --config "$config" status
```

To inspect the counts without granting approval, run
`$relay --config "$config" activate --preview`. This refreshes local inventories
and reads Gmail without changing messages, sync approval or the queue.
It uses the initial checkpoint before first activation. On an existing
installation it uses the saved sync checkpoint and includes pending work.
If either mailbox changes during preparation, the relay retries the review.
If changes continue, retry later. Changes after the snapshot can affect the
next sync.

At first activation, review both mailbox totals, unique pairs, pending updates,
ambiguous matches and pre-existing mismatches. Type `yes` to enable sync.
Any other answer cancels activation. The next scheduled run replays the
latest eligible change per message from the initial checkpoint. Missing
copies get an hour from first processing. Pre-existing mismatches alone
do not trigger writes.

## Reconnect the same mailbox pair

With a configured Desktop client, run `$relay reconnect primary` or
`$relay reconnect secondary` to replace just that grant. Run `$relay reconnect`
to authorize both together. Confirm the configured account in each consent
screen. A canceled or incorrect consent discards the entire request.

After disconnect, reconnect both accounts together or one at a time. The
LaunchAgent stays idle until both are restored. If a Keychain save was
interrupted, reconnect both accounts together. Check `status`, wait for a
successful scheduled authentication, then follow the renewal steps below.
Keep the matching `reconnectEvidence` values in the authentication and mailbox
reports. Earlier reports cannot authorize this replacement.

## Renew approval

After an executable, LaunchAgent or grant change, the existing approval may
no longer match. To pause deliberately, move the approval file out of the
relay directory. Stop the service first if an in-flight write must finish
before you make changes. Restart it to collect read-only evidence.

1. Check `status` for the pause. If it reports a [History gap](history-gap-recovery.md),
   review and recover that gap first.
2. Repeat LaunchAgent verification and mailbox validation. Keep the authentication
   record collected before the mailbox report. Resolve any errors in
   the daily `.err` file before continuing.
3. Replace the private approval file with the reviewed record and run
   `activate --approve` as above. A new approval file alone cannot authorize writes.

The read and unread actions you perform during revalidation are real Primary
changes. Choose an example whose final unread state you want mirrored.

Renewal for the same mailbox pair preserves the checkpoint, identity index,
Pending updates and last successful sync time. The next scheduled run reads
history from that checkpoint before applying updates. Newer changes supersede
older intent. An expired checkpoint triggers the normal History gap pause.
Restoring the exact previously approved file on an unchanged deployment
resumes its existing authorization.


## Check isolation and clean up a test installation

Run both CLI builds against temporary stores and loopback Gmail fixtures.

```fish
swift build --scratch-path .build/production -Xswiftc -DMBRELAY_PRODUCTION
env MBRELAY_PRODUCTION_BIN="$PWD/.build/production/debug/mbrelay" swift test
```

On an isolated Mac, install both signed pairs. Record each service label,
status, Keychain service and evidence. Stop, start and restart one formula
with `brew services` while confirming the other job remains loaded, its logs
continue and its grants and approval remain valid. Repeat in reverse and
after desktop login. Verify each job refreshes only its own grants.

To remove the development service, run `brew services stop mbrelay-dev` and
`brew uninstall mbrelay-dev`. For a complete local test reset, remove only
the two development items (accounts `primary` and `secondary` under the exact
development service above) in Keychain Access and the `MailboxRelay-dev`
directory under your Library’s Application Support folder. Check the production
job and status again. Removing local items does not revoke Google grants.

## Verify uninstall on a disposable Mac

Use a disposable signed Homebrew installation and test accounts only. Revoking
a grant can disconnect other installations using that Google account and
project. Run `mbrelay-dev uninstall` for development or `mbrelay uninstall`
for production. Cancel once and check that the job, both login Keychain items,
database and package remain. Repeat and type `uninstall` to confirm.

Verify that the selected job is absent from launchd and ~/Library/LaunchAgents,
the formula is absent from Homebrew, and both selected login Keychain items
are gone. Check the private directory for leftover relay files. Unrelated
files and the other environment should be unchanged. Repeat offline on a
fresh disposable installation. For each unconfirmed mailbox, review
[Google Account Connections](https://myaccount.google.com/connections)
and remove access there. Local deletion cannot confirm remote revocation.

## Private development validation on 2026-12-13 UTC

A local signed Homebrew development installation passed both browser
consents with one Desktop client. Both profiles matched. Primary granted
only `gmail.metadata` and Secondary only `gmail.modify`. After relaunch,
the LaunchAgent refreshed both grants from the login Keychain without prompting.

Live validation found unique Message pairs for A and B. C had one Primary
and two Secondary matches, so validation verified the ambiguous skip.
Preview found zero mismatches. The operator explicitly approved temporary
development grants and confirmed digest isolation after reviewing the live
evidence. Activation established a fresh Checkpoint for future changes.

With the old service stopped, the operator marked A read in Primary and
ran the installed `mbrelay-dev sync now`, then marked A unread and ran it
again. Secondary followed each change. B and C stayed unchanged. Both
runs had zero pending, skipped or unmatched updates.

The additional changes exceeded the original plan's two transitions.
Later diagnostic reruns of that validator returned nonzero as expected.
Production grant durability remains unverified. No release was promoted.
