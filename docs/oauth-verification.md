# Mailbox Relay production OAuth review

Keep [#29](https://github.com/ankitgoyalio/mailbox-relay/issues/29) open through
review. Hold promotion of the preconfigured Homebrew release until Google
approves the brand and **each** restricted scope and any assessment is resolved.
Publishing to production and submitting for review prove neither approval.

## Redacted review record

Maintainer-confirmed preparation only — production support email setup wizard
completed, development consent and read/unread transitions tested. No production
test results inferred. For each change below record the UTC date, result and a
short redacted observation from the relevant console, test or Google decision.
Keep identifiers, accounts, recordings, screenshots, correspondence, logs and
credentials out of the repository and public issue.

| Production check | Result | Evidence needed or blocker |
| --- | --- | --- |
| Project and release inputs | Pending | Complete the [project runbook](oauth-projects.md) including Gmail API, one Desktop client, exact scopes and isolated production build |
| Domain | Pending | Project owner or editor verifies `ankitgoyal.io` in Search Console and confirms it in authorized domains |
| Public site | Blocked | Reported DNS failure for `mbrelay.ankitgoyal.io` and Pages API 404. Complete [website rollout](../website/README.md) and verify all four pages signed out over HTTPS |
| Support and contacts | Pending | Recheck saved `support@ankitgoyal.io` selection, delivery and monitored developer contact |
| Brand consistency | Pending | Compare live site, GitHub README, consent and installed notification against [artwork](../brand/README.md). Use Mailbox Relay and the 120 × 120 oauth.png for consent |
| Audience | Pending | Confirm External and In production |
| Brand approval | Pending | Record Google’s brand decision and confirm verified branding is published before scope review |
| Signed production behavior | Pending | Complete the recording and release checks below |
| Video and submission | Pending | Verify unlisted playback and record Verification Center receipt separately |
| Assessment | Pending | Record Google’s determination and any required completion. Pause for maintainer approval before any paid assessment |
| Primary gmail.metadata | Pending | Explicit Google approval for this scope |
| Secondary gmail.modify | Pending | Explicit Google approval for this scope |

Follow Google’s [verification requirements](https://support.google.com/cloud/answer/13464321)
and [submission steps](https://support.google.com/cloud/answer/13461325).
Use the public homepage, privacy and terms URLs in the website rollout. Submit
through [Verification Center](https://console.cloud.google.com/auth/verification).
Monitor the contact inbox and console, date each request and response here by
category, and recheck the final approved scope list. Describe the direct data
flow for [assessment review](https://developers.google.com/identity/protocols/oauth2/production-readiness/restricted-scope-verification).
Do not assume an exemption.

## Submission draft

**Email productivity.** Mailbox Relay saves users from marking the same email
twice. After approval, this macOS utility follows new read and unread changes
in Primary and applies them only to a unique copy already in Secondary. It
does not forward mail, fetch bodies or attachments, send mail or delete messages.

**Data flow.** One Desktop client requests separate offline grants for two
accounts. The browser returns to the Mac over loopback. The Mac talks directly
to Google over HTTPS, verifies both addresses and stores refresh tokens in
separate login Keychain items. Message metadata, inventory caches, sync state,
approvals and diagnostics stay local. Neither the publisher nor the static
site receives grants or Gmail data from the app. Disconnect removes local
credentials and requests revocation while retaining state for the same pair.
Confirmed uninstall removes relay-managed data.

**Primary — `https://www.googleapis.com/auth/gmail.metadata`.** We read history
to detect UNREAD additions and removals and inspect message IDs, labels and
Message-ID headers to rule out duplicates. Label definitions alone cannot
show individual changes or identify pairs. We need no body or write access.

**Secondary — `https://www.googleapis.com/auth/gmail.modify`.** We search for
the matching Message-ID, check uniqueness and eligibility, and use
`users.messages.modify` only to add or remove UNREAD. Metadata and read-only
access cannot write. Label management cannot change a message’s labels.
We do not use the grant’s compose or send capabilities.

Check against Google’s [Gmail use cases](https://developers.google.com/workspace/workspace-api-user-data-developer-policy),
[restricted scopes](https://support.google.com/cloud/answer/13464325)
and [message modification permissions](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages/modify).

## English recording plan

Use a clean, signed production installation and two controlled accounts with
synthetic mail. Set Google consent to English. Mask names, addresses, other
tabs, terminal paths, message IDs and all URL parameters except the public
client ID. Exclude secrets, codes, tokens, callback URLs and private files.
Keep both complete consent screens legible per Google’s [demo guidance](https://support.google.com/cloud/answer/13804565)
and [client identification requirements](https://support.google.com/cloud/answer/15549135).

| Show | Say |
| --- | --- |
| Homepage, privacy link and `mbrelay setup` with production banner | “Mailbox Relay runs on my Mac. My two accounts already receive copies of the same mail.” |
| Primary browser flow from account selection through Allow. Zoom in on Mailbox Relay, client_id and expanded permission | “Primary supplies read status. Metadata lets me follow label changes and match headers without reading the body.” |
| Secondary browser flow, same visible client ID, full permission and Allow. Show CLI verification | “Secondary needs a separate grant. Read-only access cannot change the matching message’s UNREAD label.” |
| Show sanitized validation result, activation and `mbrelay status` after following the [deployment guide](deployment-validation.md) | “I validated the pairs and approved writes. The relay skips duplicates, Spam and Trash.” |
| Show one unique unread pair side by side. Mark Primary read, request `mbrelay sync now`, wait for a new successful run in status and refresh Secondary | “The job normally runs at login and every 15 minutes. I requested an earlier run. Secondary now shows read.” |
| Mark Primary unread, repeat the run and status check, refresh Secondary without opening the copy | “The reverse change restores UNREAD. Updates travel only from Primary to Secondary.” |
| Show only Keychain item labels and relay filenames, then `mbrelay disconnect` and its result | “Google connects directly to this Mac. Two Keychain items hold the grants. Disconnect keeps local metadata and pending work. Uninstall removes the relay’s files.” |

Show `mbrelay reconnect primary` and `mbrelay reconnect secondary` for the
same pair, including both repeated consent flows. Explain that each repairs
one grant and that writes wait for renewed approval.

Before uploading to YouTube as **unlisted**, review every frame and the audio
for private data. Test playback signed out. Supply the link privately to Google.

## Release checks

- Verify durable grants independently before activation. Demonstrate same-pair
  reconnect and renewed approval preserving checkpoint and pending work.
- Compare the signed build with [privacy](../website/privacy.html),
  [setup](../website/setup.html) and [terms](../website/terms.html). Check for
  local-only diagnostics and inventory caches for both accounts. Confirm the
  next configured run prunes logs outside the last 30 UTC dates while retaining
  approvals, caches and sync state.
- Test confirmed uninstall online and offline on separate disposable installs.
  Check service, package, Keychain and managed file removal, preservation of
  unrelated files and unchanged Gmail messages. For every unconfirmed grant
  verify the warning and finish removal in [Google Account Connections](https://myaccount.google.com/connections).
