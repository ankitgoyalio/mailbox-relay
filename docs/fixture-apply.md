# Apply Pending updates in a Gmail fixture

Run `mailbox-relay --config PATH apply` with a fixture configuration pointing
at a loopback HTTP origin. Apply verifies both grants, brings Primary mailbox
history intake current, and drains Pending updates while holding the same
exclusive state lock. A History gap pauses apply and preserves the queue.

For each update, the relay verifies the Message pair and checks the Primary
history position again before setting the desired `UNREAD` label on the individual
Secondary message. If history advanced during lookup, the relay leaves the
update queued for fresh intake on the next run. If the write response
cannot be confirmed, a later run brings history current and can retry the same
label change. A later Primary change supersedes any older Pending update for
that message.

An empty exact-match lookup leaves the update pending for up to one hour from
the time it was queued. At or after that deadline, an empty lookup or a late
match for a known missing counterpart records an unmatched update. A Gmail
error leaves the update pending. Once a match is found in time, a failed
write can be retried after the deadline. Each retry checks the pair again. Another eligible Primary change starts a new
lookup window.

Run `mailbox-relay --config PATH status` to see the current pending count and
the cumulative skipped and unmatched counts. Fixture tests can set the
optional `fixture.now` ISO 8601 timestamp for deterministic apply timing.
Live Gmail apply is disabled.

Run the fixture apply integration tests from the repository root.

```sh
swift test --filter ApplyCLITests
```
