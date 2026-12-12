# Verify Gmail grants

`verify-auth` checks the Gmail profiles for the configured Primary mailbox and
Secondary mailbox. It requires separate grants with exactly
`https://www.googleapis.com/auth/gmail.metadata` for the Primary mailbox and
`https://www.googleapis.com/auth/gmail.modify` for the Secondary mailbox.
It uses two profile reads and reports both verified roles. Fixture runs also show the configured test addresses.

```sh
swift build
.build/debug/mbrelay --config /path/to/relay.json verify-auth
```

## Preview read-status mismatches

```sh
.build/debug/mbrelay --config /path/to/relay.json preview
```

The preview verifies both grants, inventories Primary mailbox metadata in a
temporary SQLite database, and checks Secondary mailbox search results against
their Message-ID headers. It prints both mismatch directions by Gmail message ID
and summarizes skipped pairs. Archived messages are eligible. Messages in Spam
and Trash count toward uniqueness and are excluded from mismatch rows.

Pairing uses a single bracketed Message-ID with case preserved. For valid
modern Message-IDs that cannot be safely searched, the relay scans Secondary
mailbox metadata and verifies the actual headers. The preview counts obsolete
forms as unusable and leaves the relay queue untouched.

## Poll Primary mailbox history

```sh
.build/debug/mbrelay --config /path/to/relay.json poll
.build/debug/mbrelay --config /path/to/relay.json status
```

The first poll captures a fresh checkpoint before inventorying the Primary
mailbox. Subsequent polls read all history pages and record the latest read or
unread transition for each affected message. Initial delivery and preview
mismatches leave the queue untouched. Polling uses Gmail reads only.

For live commands use the installed Homebrew executable and login Keychain
grants as the signed-in desktop account. Run `poll` only before activation.

```fish
mbrelay --config "$HOME/Library/Application Support/MailboxRelay-production/relay.json" poll
```

[First activation](deployment-validation.md#approve-live-sync) establishes a fresh
checkpoint and clears the pre-activation queue. The Homebrew LaunchAgent then
handles intake. Renewing approval preserves the checkpoint and queue.

By default the relay stores state beside the configuration in
`relay.json.sqlite3`. For fixtures, set `statePath` to choose a different file. Relative paths
are resolved from the configuration directory. The database is tied to the two
mailbox identities and the Gmail environment, including the origin for fixtures.
Keep the database and its adjacent lock file in the same location while runs can
overlap.

`status` checks local state without contacting Gmail. It shows activation,
the last successful run, its checkpoint, and the Pending updates by Primary
Gmail message ID. A failed poll leaves the previous checkpoint and queue
available for a retry.
Scheduled sync failures remain visible until the next successful scheduled run.

A rejected refresh grant pauses writes. Check `status` for the affected mailbox
and its reconnect command. Scheduled runs keep checking authorization and clear
the warning once both mailboxes verify. Replacing credentials still requires
renewed approval. For connectivity failures, Google service errors and quota
limits, let the relay retry. It backs off on refresh and read requests and
keeps unconfirmed updates queued for a later sync.

If Gmail reports that the checkpoint has expired, the relay records a History gap
and pauses intake while preserving the existing Pending updates.

## Integration tests

Run the Swift CLI integration tests from the repository root.

```sh
swift test --filter CLIIntegrationTests
```

The tests start fake Gmail on a loopback port and generate a temporary
configuration. This is an example of the generated format.

```json
{
  "primaryEmail": "primary@example.test",
  "secondaryEmail": "secondary@example.test",
  "fixture": {
    "baseURL": "http://127.0.0.1:8080",
    "primary": {
      "accessToken": "primary-fixture-token",
      "scopes": ["https://www.googleapis.com/auth/gmail.metadata"]
    },
    "secondary": {
      "accessToken": "secondary-fixture-token",
      "scopes": ["https://www.googleapis.com/auth/gmail.modify"]
    }
  }
}
```

Use invented tokens in fixtures. The CLI accepts a numeric loopback HTTP origin
with an explicit port and refuses HTTP redirects. Exercise the scheduled
activation path with a passing report from the same fixture, grants and mailbox pair.

```sh
.build/debug/mbrelay --config relay.json validate-mailboxes plan.json > mailboxes.json
.build/debug/mbrelay --config relay.json activate --approve --fixture-evidence mailboxes.json
.build/debug/mbrelay --config relay.json sync
```

For live OAuth, Keychain enrollment and LaunchAgent checks, follow the
[deployment and validation guide](deployment-validation.md).
