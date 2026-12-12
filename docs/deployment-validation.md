# Deploy and validate Mailbox Relay

Homebrew runs `sync` at desktop login and every 60 seconds through the
signed-in account’s LaunchAgent. After a restart, sign in to resume sync.
The account owns the relay state and keeps the two refresh tokens in separate
login Keychain items. See [ADR 0004](adr/0004-run-mailbox-relay-at-login-with-homebrew.md).

## Prepare the Mac

Run `swift run mailbox-relay setup` from the checkout. Enter the two mailbox
addresses, download a Desktop client JSON for each, and enable the Gmail API
in both projects. Press Enter at step 3 for Homebrew instructions.

Open each Personal mode link while signed in to the corresponding mailbox.
Create or select a separate Personal mode project for each account. Only the Google Account that created the Personal
app can authorize it. Personal mode grants avoid the seven-day Testing
expiry. Workspace administrator restrictions can still apply. Use a new
Personal project if your existing project is already Internal or External
and you want to move to Personal mode. [Google Auth Platform Personal mode](https://support.google.com/cloud/answer/15544987)

Keep both downloads private and outside the repository. Build both executables
from the checkout.

```fish
swift build -c release --product mailbox-relay
swiftc -O -I Sources/CLoginKeychain -o .build/release/mailbox-relay-keychain Deployment/KeychainTool.swift Sources/MailboxRelay/Shared/Deployment/LoginKeychain.swift
```

Sign both executables in `.build/release` with a stable signing identity and
distinct signing identifiers.
Place the signed `mailbox-relay` and `mailbox-relay-keychain` executables in
one directory. Make a private copy of [the example configuration](../Deployment/relay.example.json)
and set both mailbox addresses, or reuse a configuration for that pair.

Run the installer from the checkout as the signed-in desktop account.
It copies the mailbox addresses, sets `runAtLogin` to true, installs a local
Homebrew formula and starts the LaunchAgent.

```fish
/bin/bash Deployment/install-login-service.sh /path/to/signed/binaries /path/to/relay.json
set relay_dir "$HOME/Library/Application Support/MailboxRelay"
set config "$relay_dir/relay.json"
brew services info mailbox-relay
```

Use the same Fish session for the commands below. Keep the directory private
(mode 0700) and its configuration, plans and approvals private (mode 0600).
Keep the SQLite database and lock file in place during upgrades.

## Enroll separate OAuth grants

```fish
mailbox-relay enroll-login /path/to/primary.json /path/to/secondary.json
mailbox-relay --config "$config" verify-auth
```

Authorize each mailbox with its own Desktop client. The Primary grant requires
`gmail.metadata` and the Secondary grant requires `gmail.modify`. For SSH,
forward the same loopback port on both machines, supply `--callback-port PORT`
and open the consent URLs in the client browser. Enrollment verifies existing
grants when both are already present.

## Verify the LaunchAgent

Before first activation and while approval is invalid, the scheduled job
refreshes both grants and reads both profiles. It records authentication
evidence in `validation.jsonl`. Check the most recent successful record
before starting mailbox validation.

```fish
tail -n 5 "$relay_dir/validation.jsonl"
tail -n 5 "$relay_dir/validation.err"
id -u
```

Look for schema version 2, environment `live`, `profilesVerified` true,
`consoleAtLoginWindow` false, both expected scopes, and your UID in
`serviceUID` and `deployment.loginUID`. Keep the complete record privately.
A sync event showing a pause is separate from this authentication record.
Use evidence from the same boot, installed binary, configuration, LaunchAgent
and grants for all validation steps. Keep credentials and message contents
out of the evidence.

## Validate known delivery paths and transitions

Choose three existing examples where you know how the messages were addressed
and whether the forwarding filter matched.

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
checkpoint using the installed relay as the signed-in user.

```fish
mailbox-relay --config "$config" validation-checkpoint
```

Put the returned string in `startHistoryId`. In Gmail, mark that one Primary
message read, then mark it unread. Avoid other label actions on that example
during the check. These are operator actions. Run the validator after Gmail has
recorded them. Store the input plan temporarily with mode 0600 in
the private relay directory.

```fish
mailbox-relay --config "$config" validate-mailboxes "$relay_dir/validation-plan.json"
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

In `observations`, confirm `launchAgentVerified`, `durableGrantsVerified`,
`deliveryPathsAndActionsVerified`, `previewReviewed` and `ambiguitySkipVerified`
by setting each to `true` only after checking it. Homebrew deployment requires cloud-only digest agents. In
`cloudDigestContexts`, include an entry for every agent keyed by its name.
Each entry must confirm `usesSeparateGmailConnection`, `hasNoRelayHostAccess`
and `hasNoRelayCredentials` as `true`. At least one agent must be recorded.

During the same boot session, run the following as the desktop account.

```fish
chmod 600 "$relay_dir/sync-approval.json"
mailbox-relay --config "$config" activate --approve
mailbox-relay --config "$config" status
```

First activation establishes a fresh Primary checkpoint, rebuilds the identity
index and discards the read-only queue. The next scheduled run can apply later
eligible changes. Preview mismatches require a separate cleanup decision.

## Renew approval

After an executable, LaunchAgent or grant change, the existing approval may
no longer match. To pause deliberately, move the approval file out of the
relay directory. Stop the service first if an in-flight write must finish
before you make changes. Restart it to collect read-only evidence.

1. Check `status` for the pause. If it reports a [History gap](history-gap-recovery.md),
   review and recover that gap first.
2. Repeat LaunchAgent verification and mailbox validation. Keep the authentication
   record collected before the mailbox report. Resolve any errors in
   `validation.err` before continuing.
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
