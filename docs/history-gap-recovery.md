# Recover from a History gap

When Gmail expires the Primary mailbox checkpoint, the relay pauses with its
Pending updates still recorded. Use `status` to see the pause and
`recovery-report` to review which Pending updates would be retired and the
current Read-status mismatch preview.

```sh
mailbox-relay --config relay.json status
mailbox-relay --config relay.json recovery-report
```

Run this command to approve starting at a fresh checkpoint.

```sh
mailbox-relay --config relay.json recover --approve
```

Recovery records the retired updates and the fresh Primary mailbox checkpoint
together. It leaves the Secondary mailbox's read status as it is. Only eligible
changes after the fresh checkpoint enter the queue. If recovery fails, the
History gap stays active and the Pending updates remain available for review.
