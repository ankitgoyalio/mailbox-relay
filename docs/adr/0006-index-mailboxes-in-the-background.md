# Run initial indexing in the background

The first scan of roughly 18,300 Primary and 290 Secondary messages took about 80 minutes. Users should be able to leave interactive setup while initial indexing continues in the background, with progress visible and sync paused until validation and approval are complete.

Limiting the scan to recent mail could hide duplicates and violate [the pairing rules](0002-pair-messages-across-delivery-paths.md). Keep full coverage within [the free Gmail API tier](0005-use-one-desktop-oauth-client.md) and reuse every valid completed page after interruption.

## Changes during setup

Capture the Primary checkpoint before initial indexing. A checkpoint taken at activation would lose read-status changes made during the scan. After live validation and explicit approval, replay eligible changes from the original checkpoint under the [history rules](0001-use-primary-history-for-read-status.md). Index progress never advances the sync checkpoint or authorizes writes.

The read and unread actions used for validation count as ordinary changes. Recommend a test message already unread in both mailboxes. Otherwise, replaying the final unread action could mark a previously read Secondary copy unread. Excluding the test message entirely could hide genuine changes.

## Before activation

If one mailbox index is unusable, rebuild only that index and retain the other while it remains valid. Refresh both against Gmail history before activation. Rebuilding an index cannot recover missing read-status changes. If Gmail can no longer supply history from the original checkpoint, pause activation, explain the gap and require review of a read-only preview and explicit approval of a fresh checkpoint.

Show the operator the message count for each mailbox, unique pairs, pending updates and ambiguous matches skipped. Require explicit approval before enabling sync. A preview leaves the [retry window for missing copies](0002-pair-messages-across-delivery-paths.md) untouched.

## Recovery and visibility

Resume automatically after wake, network recovery or desktop login following a reboot. Back off on temporary Gmail limits and adapt the request rate independently for each mailbox. Give regular sync priority whenever it competes with indexing.

Show progress, throughput and estimated completion time in `mbrelay status`. Send a native macOS notification when indexing finishes or needs attention. Make clear when validation or approval is still pending.

Keep indexing diagnostics locally for 30 days. Record duration, request counts, retries, cache reuse and throughput without message content or identifiers.

## Performance targets

For mailboxes of this size, aim for under 60 seconds of interactive setup excluding Google consent, at most 70 minutes for initial indexing and under 10 seconds for cached validation with minimal changes. The indexing target still needs benchmarking.
