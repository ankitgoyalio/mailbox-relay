# Mailbox Relay production OAuth review

Use this checklist for the planned [shared Desktop client](adr/0005-use-one-desktop-oauth-client.md). Check each claim against the release build before submission.

## Prepare the production project

Use the [Google Cloud project runbook](oauth-projects.md) for both environments and the private build handoff.

- [ ] Test both mailbox roles in the separate development project.
- [ ] Enable the Gmail API in the production project. Configure an External audience and one Desktop client. Keep development credentials out of the release.
- [ ] Verify ownership of `ankitgoyal.io` in Search Console using a project owner or editor account. Add the domain to authorized domains.
- [ ] Use the same Mailbox Relay logo on the website, OAuth consent screen, GitHub repository and macOS notifications.
- [ ] Follow the [website rollout](../website/README.md) to publish a public Mailbox Relay homepage at `https://mbrelay.ankitgoyal.io`. Explain the CLI name, sync direction, data use and how to disconnect. Link the privacy policy and terms. Document storage, sharing, retention, deletion and support.
- [ ] Confirm that `support@ankitgoyal.io` is selectable for user support. Monitor the project contact inbox throughout review.
- [ ] Set the production audience to In production. Verify and publish branding before requesting data access review.

## Justify both restricted scopes

- **Primary mailbox** — `gmail.metadata` lets the relay detect changes to the UNREAD label through Gmail history and check Message-ID headers for unique pairing. Label definitions alone cannot identify changes to individual messages.
- **Secondary mailbox** — `gmail.modify` lets the relay find the exact matching message and add or remove UNREAD. Read-only access cannot change a message's labels. The relay never uses the broader permission to send mail or request message bodies.

## Demonstrate and submit

- [ ] Record the production flow in English using test messages. Show the app name and production client ID in the browser during both consent flows. Keep tokens and unrelated mail out of the recording.
- [ ] Show a paired message in both accounts. Mark it read and then unread in Primary and demonstrate each resulting Secondary change. Explain why both permissions are needed.
- [ ] Show local credential and data handling without exposing secrets. Explain that the Mac connects directly to Google and the static site receives no Gmail data.
- [ ] Check the privacy policy against the release build. Verify that diagnostics stay local, the next configured run removes operational logs outside the last 30 UTC dates, and rotation preserves approval evidence and sync state.
- [ ] Test disconnect and same-pair reconnection, confirmed uninstall, and offline uninstall. Explain what data survives disconnect and how to revoke access manually if offline removal leaves a grant active.
- [ ] Upload the demo to YouTube as unlisted. Submit it with the scope justifications and permitted email productivity use case in the [Verification Center](https://console.cloud.google.com/auth/verification).
- [ ] Monitor email and review status, answer questions and confirm Google's security assessment determination before public release.
- [ ] If an assessment would incur fees, pause for the maintainer's decision before engaging an assessor.
- [ ] Confirm Google has approved the branding and both restricted scopes before promoting the preconfigured Homebrew release.

See [Google's restricted scope submission guide](https://developers.google.com/identity/protocols/oauth2/production-readiness/restricted-scope-verification) and [review estimates](https://support.google.com/cloud/answer/13463817).
