# Deploy and validate Mailbox Relay

The included system LaunchDaemon refreshes both grants and verifies their Gmail
profiles. It runs at boot and retries failures. The validation commands use
Gmail reads and leave the relay database untouched. Google's OAuth token
exchange uses HTTPS POST. The existing forwarding filters continue to control
delivery.

## Prepare the Mac mini

Run these steps as the host owner on the intended deployment host. Confirm the
digest agents' real execution identities before creating the service user.
Create a dedicated, hidden local user and private primary group, both named
`_mailboxrelay`. Choose an unused local numeric ID below 500 for each. The
account needs no password login, admin membership, SSH access, or writable home.
Use a different UID from every digest agent and verify that none can assume the
relay UID or modify the deployment as root.

For example, after verifying that the name and chosen IDs are unused in
Directory Services, set the IDs in Fish and create the records.

```fish
set relay_uid REPLACE_WITH_UNUSED_UID
set relay_gid REPLACE_WITH_UNUSED_GID
sudo dscl . -create /Groups/_mailboxrelay
sudo dscl . -create /Groups/_mailboxrelay PrimaryGroupID $relay_gid
sudo dscl . -create /Users/_mailboxrelay
sudo dscl . -create /Users/_mailboxrelay UniqueID $relay_uid
sudo dscl . -create /Users/_mailboxrelay PrimaryGroupID $relay_gid
sudo dscl . -create /Users/_mailboxrelay IsHidden 1
sudo dscl . -create /Users/_mailboxrelay UserShell /usr/bin/false
sudo dscl . -create /Users/_mailboxrelay NFSHomeDirectory /var/empty
sudo dscl . -create /Users/_mailboxrelay Password '*'
id _mailboxrelay
```

Build and sign the release executable before creating the Keychain ACL. Use
the built-in hardened runtime with a release signature. The commands below use
an ad hoc signature for this single-host install. Verify the signature after
installing. Enroll the items against the final installed executable.

```fish
swift build -c release
swiftc -O -o .build/mailbox-relay-keychain Deployment/KeychainTool.swift Sources/MailboxRelay/SystemKeychain.swift Sources/MailboxRelay/DeploymentStamp.swift
codesign --force --options runtime --sign - .build/release/mailbox-relay
codesign --force --options runtime --sign - .build/mailbox-relay-keychain
plutil -lint Deployment/io.ankitgoyal.mailbox-relay.plist

sudo install -d -o root -g wheel -m 0755 /Library/MailboxRelay
sudo install -o root -g wheel -m 0755 .build/release/mailbox-relay /Library/MailboxRelay/mailbox-relay
sudo install -o root -g wheel -m 0755 .build/mailbox-relay-keychain /Library/MailboxRelay/mailbox-relay-keychain
sudo install -o root -g wheel -m 0644 Deployment/relay.example.json /Library/MailboxRelay/relay.json
sudo install -d -o _mailboxrelay -g _mailboxrelay -m 0700 /var/db/mailbox-relay
sudo install -d -o root -g _mailboxrelay -m 0750 /var/log/mailbox-relay
sudo touch /var/log/mailbox-relay/validation.jsonl /var/log/mailbox-relay/validation.err
sudo chown _mailboxrelay:_mailboxrelay /var/log/mailbox-relay/validation.jsonl /var/log/mailbox-relay/validation.err
sudo chmod 0600 /var/log/mailbox-relay/validation.jsonl /var/log/mailbox-relay/validation.err
sudo install -d -o root -g wheel -m 0700 /var/db/mailbox-relay-evidence
codesign --verify --strict /Library/MailboxRelay/mailbox-relay
```

Edit the installed config as root with the two distinct Gmail addresses. The
config is readable by the digest identity so the relay can demonstrate that
it rejects that identity before Keychain lookup. Put only addresses and the
state path in it. Check owners, modes, ACLs and parent directories so the
digest cannot replace the binaries, config, daemon or evidence. Run the
install commands for a fresh deployment. For updates, preserve the existing
config and evidence.

## Enroll separate OAuth grants

Enable the Gmail API and use a Google OAuth app that can serve both accounts
and issue durable refresh tokens. Use an Internal app only when both accounts
are eligible for it. Otherwise use a production OAuth app with any applicable
Google and Workspace approvals. External Testing grants for Gmail scopes
expire in seven days. Record the app type and publishing status without
recording any OAuth credential. [Google OAuth 2.0](https://developers.google.com/identity/protocols/oauth2#expiration)

Use a trusted local OAuth client under your control. For a desktop client,
use Google's authorization-code flow with a loopback redirect, state
validation, and PKCE. Request offline access, use consent for each account,
and omit incremental authorization. Request only
`https://www.googleapis.com/auth/gmail.metadata` for Primary and only
`https://www.googleapis.com/auth/gmail.modify` for Secondary. Exchange the
code at Google's HTTPS token endpoint and keep each refresh token and its
issuing client credentials local. [Google OAuth for Desktop Apps](https://developers.google.com/identity/protocols/oauth2/native-app)

Enter each credential at the helper's hidden terminal prompts. Keep the
values out of arguments, environment variables, transcripts, source control
and shared clipboard history. The helper creates separate items in
`/Library/Keychains/System.keychain`, with accounts `primary` and
`secondary` under service `io.ankitgoyal.mailbox-relay.oauth`. It restricts
decryption to the installed relay binary and rejects duplicate items. The
relay checks both its real and effective UID before any Keychain operation
and disables Keychain prompts. Use Keychain Access as the host owner for
intentional changes to existing items. A binary replacement or credential
rotation requires rechecking the ACLs and repeating validation.
[Apple guidance for system daemon Keychains](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)

```fish
sudo /Library/MailboxRelay/mailbox-relay-keychain enroll primary
sudo /Library/MailboxRelay/mailbox-relay-keychain enroll secondary

sudo install -o root -g wheel -m 0644 Deployment/io.ankitgoyal.mailbox-relay.plist /Library/LaunchDaemons/io.ankitgoyal.mailbox-relay.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/io.ankitgoyal.mailbox-relay.plist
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

From each digest agent's actual execution context, run the probe below.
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
one probe record per digest context, the live mailbox validation report, and
the ambiguity test outcome. Record the reviewed Git commit, prior boot UUID,
job verification, confirmed delivery paths, known actions, durable grant
configuration, and preview review as operator observations. Keep the sample
plan, raw headers, Gmail message IDs, history IDs and account addresses out
of this evidence. Remove the private plan from the host when finished.

For #8, require genuine records of all three kinds plus the operator
observations. The schema version and deployment stamp identify the observed
boot session and bind the records to the installed binary and configuration.
Assemble the records on one boot, compare those stamps, and check the deployed
job and credential enrollment before any activation. File presence and a
successful fixture run cannot establish live validation. Treat replaced
binaries, changed configuration, credential rotation and changes to digest
execution identity as reasons to repeat applicable checks. Activation follows
a separate operator approval and fresh checkpoint.
