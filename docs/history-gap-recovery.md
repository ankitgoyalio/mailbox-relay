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

For Homebrew, review the live report as the signed-in desktop account.

```fish
set relay_dir "$HOME/Library/Application Support/MailboxRelay"
mailbox-relay --config "$relay_dir/relay.json" recovery-report
shasum -a 256 "$relay_dir/relay.json"
```

Create `recovery-approval.json` in that private directory. Set
`schemaVersion` to `1`, `approved` to `true`, and
`configurationSHA256` to the SHA-256 of the installed `relay.json`.
Copy the `History gap detected` timestamp and `Checkpoint` from the report
into the string fields `historyGap` and `expiredCheckpoint`.

```fish
chmod 600 "$relay_dir/recovery-approval.json"
mailbox-relay --config "$relay_dir/relay.json" recover --approve
```

Recovery records the retired updates and the fresh Primary mailbox checkpoint
together. It leaves the Secondary mailbox's read status as it is. Only eligible
changes after the fresh checkpoint enter the queue. Scheduled sync can resume
with a valid sync approval. If approval changed,
[renew it](deployment-validation.md#renew-approval) after recovery. If recovery fails, the History gap stays
active and the Pending updates remain available for review.
