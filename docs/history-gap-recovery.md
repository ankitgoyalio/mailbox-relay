# Recover from a History gap

When Gmail expires the Primary mailbox checkpoint, the relay pauses with its
Pending updates still recorded. Use `status` to see the pause and
`recovery-report` to review which Pending updates would be retired and the
current Read-status mismatch preview.

```sh
mailbox-relay --config relay.json status
mailbox-relay --config relay.json recovery-report
```

For a loopback fixture, run this command to approve starting at a fresh checkpoint.

```sh
mailbox-relay --config relay.json recover --approve
```

For live recovery, review the report as the service user. Create a
`recovery-approval.json` document in the root-only evidence directory. Set
`schemaVersion` to `1`, `approved` to `true`, and
`configurationSHA256` to the SHA-256 of the installed `relay.json`.
Copy the `History gap detected` timestamp and `Checkpoint` from the report
into the string fields `historyGap` and `expiredCheckpoint`.

```fish
sudo install -o root -g _mailboxrelay -m 0640 /var/db/mailbox-relay-evidence/recovery-approval.json /Library/MailboxRelay/recovery-approval.json
sudo -u _mailboxrelay /Library/MailboxRelay/mailbox-relay --config /Library/MailboxRelay/relay.json recover --approve
```

Recovery records the retired updates and the fresh Primary mailbox checkpoint
together. It leaves the Secondary mailbox's read status as it is. Only eligible
changes after the fresh checkpoint enter the queue. Scheduled sync can resume
with the existing active sync approval. If recovery fails, the History gap stays
active and the Pending updates remain available for review.
