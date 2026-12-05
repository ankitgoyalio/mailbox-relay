# Verify Gmail grants

`verify-auth` checks the Gmail profiles for the configured Primary mailbox and
Secondary mailbox. It requires separate grants with exactly
`https://www.googleapis.com/auth/gmail.metadata` for the Primary mailbox and
`https://www.googleapis.com/auth/gmail.modify` for the Secondary mailbox.
It uses two profile reads and reports both verified roles. Fixture runs also show the configured test addresses.

```sh
swift build
.build/debug/mailbox-relay --config /path/to/relay.json verify-auth
```

## Preview read-status mismatches

```sh
.build/debug/mailbox-relay --config /path/to/relay.json preview
```

The preview verifies both grants, inventories Primary mailbox metadata in a
temporary SQLite database, and checks Secondary mailbox search results against
their Message-ID headers. It prints both mismatch directions by Gmail message ID
and summarizes skipped pairs. Archived messages are eligible. Messages in Spam
and Trash count toward uniqueness and are excluded from mismatch rows.

Pairing uses a single bracketed Message-ID with case preserved. The preview
counts obsolete forms and IDs outside the supported Gmail search syntax as
unusable. It reads mailbox metadata and leaves the relay queue untouched.

## Poll Primary mailbox history with a fixture

```sh
.build/debug/mailbox-relay --config /path/to/relay.json poll
.build/debug/mailbox-relay --config /path/to/relay.json status
```

The first poll captures a fresh checkpoint before inventorying the Primary
mailbox. Subsequent polls read all history pages and record the latest read or
unread transition for each affected message. Initial delivery and preview
mismatches leave the queue untouched. Polling uses Gmail reads only. Live intake
runs through the system LaunchDaemon after [activation](deployment-validation.md#approve-live-sync).

By default the relay stores state beside the configuration in
`relay.json.sqlite3`. Set `statePath` to choose a different file. Relative paths
are resolved from the configuration directory. The database is tied to the two
mailbox identities and the Gmail environment, including the origin for fixtures.
Keep the database and its adjacent lock file in the same location while runs can
overlap.

`status` checks local state without contacting Gmail. It shows activation,
the last successful run, its checkpoint, and the Pending updates by Primary
Gmail message ID. A failed poll leaves the previous checkpoint and queue
available for a retry.
If Gmail reports that the checkpoint has expired, the relay records a History gap
and pauses intake while preserving the existing Pending updates.

## Integration tests

Run the CLI integration tests with Python 3.10 or newer from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Integration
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
activation path with a passing report from the same fixture and mailbox pair.

```sh
.build/debug/mailbox-relay --config relay.json validate-mailboxes plan.json > mailboxes.json
.build/debug/mailbox-relay --config relay.json activate --approve --fixture-evidence mailboxes.json
.build/debug/mailbox-relay --config relay.json sync
```

For live OAuth, Keychain enrollment and post-reboot checks, follow the
[deployment and validation guide](deployment-validation.md).
