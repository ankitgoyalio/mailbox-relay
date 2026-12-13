# Prepare the Mailbox Relay Google Cloud projects

This is the maintainer runbook for [#15](https://github.com/ankitgoyalio/mailbox-relay/issues/15).
Both projects and the build handoff are pending verification. Follow
[ADR 0005](adr/0005-use-one-desktop-oauth-client.md) before testing enrollment.

## Confirm targets privately

Confirm the maintainer's Google account, the two dedicated project IDs (or approval
to create each project), and the two distinct development test accounts with their
mailbox roles. Use the [Cloud console](https://console.cloud.google.com/) project
selector and IAM page to verify ownership. Stop if a target is unclear, belongs to
the existing installation, or would require billing. Leave existing grants and
clients untouched.

| Environment | Audience | Permitted use |
| --- | --- | --- |
| Development | External, Testing, exactly the two designated test users | Private development builds and enrollment checks |
| Production | External, reserved for review and release | Keep unpublished until the [production checklist](oauth-verification.md) calls for publication |

## Configure each project separately

1. Select the confirmed project or create the approved dedicated project. Recheck
   its ID in the selector before each change. Under APIs & Services → Library,
   enable [Gmail API](https://console.cloud.google.com/apis/library/gmail.googleapis.com)
   and confirm it appears under Enabled APIs & services.
2. In [Google Auth Platform](https://console.cloud.google.com/auth/overview),
   use Get started for a new app. Set Branding to **Mailbox Relay**, confirm
   `support@ankitgoyal.io` is selectable and provide a monitored maintainer
   contact. Flag unavailable support addresses for resolution before proceeding.
   Set Audience as above. Under development's Test users, add the two confirmed
   accounts and verify the saved list. Do not copy that list into production.
3. Under Data Access → Add or remove scopes, save exactly the two Gmail scopes
   below. Reopen Data Access and check the list. The project declares both
   permissions. Each authorization request must select only its own row.

   | Mailbox | Scope for that consent |
   | --- | --- |
   | Primary | `https://www.googleapis.com/auth/gmail.metadata` |
   | Secondary | `https://www.googleapis.com/auth/gmail.modify` |

4. Under Clients, check for an existing Desktop client first. If absent, choose
   Create client → Desktop app and label it with the environment. Secure the
   downloaded JSON immediately as described below. Verify a single Desktop client
   serves both roles. If unexpected clients exist or the download is unavailable,
   stop for maintainer review before creating duplicates or rotating anything.

[Testing authorization](https://support.google.com/cloud/answer/15549945)
and its offline refresh token expire seven days after **each account's consent**,
even if the response omits a lifetime. Expect separate reauthorization dates.
Testing cannot prove production durability.

## Verify free capacity and monitoring

For each project, have the maintainer open Google Workspace → Dashboard and
confirm the free **Standard Tier** and Gmail API usage. Leave Scaled Tier,
billing and paid quota changes disabled. Follow [Gmail usage limits](https://developers.google.com/workspace/gmail/api/reference/quota)
for the current limits and method costs.

Under APIs & Services → Enabled APIs & services → Gmail API → Quotas & System
Limits, inspect quota units per minute **per project** and **per user per
project**. Check the limits and open [usage charts](https://cloud.google.com/docs/quotas/view-manage)
for the same time range. A project spike can affect every installation.
One account can reach its own limit while the project still has capacity.
Record missing visibility separately from zero usage. If per-user usage is
unavailable, leave that check pending and use local `userRateLimitExceeded`
errors during authorized testing as a diagnostic. Avoid generating traffic to
force an error. Investigate sustained pressure before release and retain backoff.

## Hand off the build inputs privately

- Keep downloads outside the checkout in restricted storage, separated by
  environment. Compare each file's `installed.project_id` and `installed.client_id`
  privately with its selected console project and Desktop client. Compare the
  two projects side by side and verify **both** IDs differ across environments.
- Have the maintainer populate separate GitHub Actions repository
  secrets through Settings → Secrets and variables → Actions. Map only the
  matching input into each trusted build. Keep production out of development,
  pull requests and fixtures. Verify selection with dummy clients first.
  Stop on a missing input or identity mismatch.
- Treat shipped Desktop material as extractable. Never send mailbox grants,
  authorization codes, Keychain contents or tokens to CI. Keep downloads out
  of logs, caches and artifacts. Remove temporary copies after secure transfer.

## Build a configured relay on macOS

Use Python 3 and Swift 6. Pass the environment, one private Google Desktop
download and a separate output directory. Contributors can supply their own
download at any explicit path. The wizard filenames `development.json` and
`production.json` are reserved for their respective environments. Google
downloads do not identify the relay environment, so verify the project and
client IDs privately before building.

```fish
python3 Deployment/build.py development /private/path/development.json .build/configured-dev
python3 Deployment/build.py production /private/path/production.json .build/configured-prod
```

Each command builds only the release relay and writes `mbrelay` to the given
directory after an offline check of both consent and token requests. A failed
build leaves any previous binary in place. Stop on a nonzero exit. To repeat
the check on a development binary, run
`.build/configured-dev/mbrelay --verify-oauth-client < /private/path/development.json`.
Success is silent. Run `python3 Tests/Deployment/test_build.py` for both dummy
builds without any private inputs.

Only the installed project ID, client ID and client secret are embedded.
The executable is extractable. Keep the download outside the checkout.
For an official build, materialize only the selected input in a private
temporary file and delete it after the build. Never pass JSON on the command
line. Use the matching helper build and [signing steps](deployment-validation.md).
Configured installations use `setup` without client paths for both roles.
Use `--with-helper` for a [local installation](deployment-validation.md#build-and-install-locally).
Plain SwiftPM builds have no Desktop client and cannot enroll live accounts.

## Redacted evidence

Use only the following fields with a UTC date and pass, pending or blocked
for each check. Record any blocker by category only. Omit identifiers, account
details, console links with project parameters, screenshots, JSON and tokens.

| Check | Development | Production |
| --- | --- | --- |
| Maintainer ownership and Gmail API enabled | pending | pending |
| External audience and intended publishing status | pending | pending |
| Exactly two designated test users | pending | n/a |
| Two declared Gmail scopes and one Desktop client | pending | pending |
| Standard Tier confirmed | pending | pending |
| Project limit and usage visible | pending | pending |
| Per-user limit and usage visible | pending | pending |
| Download matches console and secure handoff complete | pending | pending |

Cross-project comparison — distinct project IDs pending, distinct client IDs
pending. Keep actual consent and release validation evidence separate.
