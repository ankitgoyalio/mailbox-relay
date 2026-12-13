# Measure initial indexing

**All three live targets and free Standard Tier use are unverified for this
build.** The earlier observations in [#34](https://github.com/ankitgoyalio/mailbox-relay/issues/34)
(about 80 minutes cold and 4.5 seconds cached) predate this benchmark.

## Exercise the report offline

From the repository root, run the following with Python 3.

```fish
python3 Deployment/indexing_benchmark.py < Tests/Deployment/indexing-fixture.json
```

The input is synthetic. PASS and MISS check arithmetic only. Fixtures give
no evidence of Gmail throughput or quota use. The reporter only reads stdin
and prints a summary. Invalid observations return a nonzero exit code.
A completed report preserves misses in its output and exits successfully.

## Opt in to a live measurement

Keep signed installation and live work outside CI. Obtain explicit authorization
for this run from both mailbox owners, including the validation label actions.
Use a dedicated new deployment with roughly 18,300 Primary and 290 Secondary
messages. Follow [deployment validation](deployment-validation.md) for the
signed build, environment, configuration, diagnostics and validation plan.
Never remove, invalidate or bypass valid inventories to get a cold result.
If either already exists, defer cold measurement to a future first setup.

Copy the fixture outside the checkout and replace **every** observation.
Use integer milliseconds, a continuous elapsed timer that includes sleep,
and a separate terminal watching the [local indexing logs](deployment-validation.md#local-diagnostics-and-sharing)
from before setup. Record build revision, environment, date, timing precision,
network conditions and interruption causes privately alongside the report.
Keep addresses, identifiers, plans, credentials and raw logs out of the input.

1. Time `$relay setup` from invocation to successful return as `setupMs`.
   Sum only the two browser consent intervals (browser handoff to callback)
   as `consentMs`. Include address entry, verification and service handoff.
   The difference must be under 60 seconds.
2. Start one background clock at setup return (the service handoff). For each mailbox
   record `scanEndMs` when its first completed `scan` line appears, relative
   to that same origin. Use the later finish for the 70-minute inclusive
   limit. Keep timing through retries and restarts. Record disjoint downtime
   intervals as durations in `interruptionsMs` (empty array if uninterrupted).
   Include sleep and service outages once across both roles. Log observation
   can lag completion. If timing uncertainty crosses a limit, flag the result
   as inconclusive. The log's `startedAt` groups sessions, not phase boundaries.
3. Copy each completed scan's `indexed` and `reused` to `indexed` and
   `resumedMessages`. Reuse must come only from pages saved during this run.
   Wait for both background refreshes to succeed. Record failed or missing
   phases as incomplete in the notes and skip scoring incomplete runs.
4. With minimal intervening changes, prepare the validation sample (prefer
   unread in both mailboxes), checkpoint and read/unread actions as documented.
   Time only the successful `validate-mailboxes` invocation through exit as
   `validationMs` (under 10 seconds). Confirm both scans used completed
   inventories without rebuilding. Copy their `reused` counts to
   `cachedMessages` and convert each completed `finalRefresh` duration in
   seconds to `finalRefreshMs`. These potentially concurrent rechecks are
   included in validation. Stop before approval or activation.
5. Have the OAuth project owner verify the Gmail API tier and usage for the
   run in Google Cloud. Record `tier` as `standard` only with confirmed free
   Standard Tier and no paid capacity, `paid` for paid use or `unknown` without
   evidence. Retain the dated check privately. The reporter relies on this
   attestation. Set `source` to `live` only for actual observations.

Run the same reporter with the private input file redirected to stdin.
Save the summary with the notes, including every MISS, unverified tier or
departure from the representative workload. Confirm any borderline result
on a future eligible run. Do not extrapolate from other mailbox sizes.
