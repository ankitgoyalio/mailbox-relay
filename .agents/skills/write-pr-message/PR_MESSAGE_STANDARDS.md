# PR message standards

## Establish what reviewers will see

Use the named PR or find the open PR for the intended branch and base before creating one. If the user supplies an exact replacement title as the only requested edit to an existing PR, use it and go directly to [Publish and verify](#publish-and-verify). For a narrow description edit, read the existing body and change the requested text in place. Preserve unrelated text, including checklists and reviewer notes. Use a complete replacement body as supplied when the user requests one.

When writing a title or full description, read the request or issue alongside the PR's actual review diff. For a new PR, compare the intended head from its merge base with the target branch. Use the parent branch as the base when it defines a stacked PR's review scope. When writing a full description, cover every material change in that range. Resolve any remaining scope uncertainty that would change the text being written.

## Write for the reviewer

Name the outcome in the title. Follow repository title rules and use recently merged titles as examples when the rules leave room, especially if the title becomes the squash subject. When writing a full body, read the [PR message template](PR_MESSAGE_TEMPLATE.md). The repository's own template takes precedence. Describe the resulting behavior in the repository's terms.

When a reviewer needs to understand a changed relationship, put the smallest structural view next to the explanation. Show a diff sketch for a changed contract or a small tree for ownership or execution order. Include surrounding context only when it changes how the reader interprets the sketch.

## Show the evidence and consequences

Name the check and what happened. Pair before and after when both were observed. Use captures for visible changes and executed checks for behavior. Link detailed output and identify material verification gaps.

When merge changes a contract, rollout, or persisted data, name the affected users or systems and the failure they could see. Explain what reverting the code restores, what requires a separate recovery step, and which effects are irreversible. Tie mitigations to evidence when available.

## Publish and verify

Inspect the fields and attachments being published for private material. For a new PR, check that the remote head matches the intended commit and that the remote base is the intended branch. If the head must be pushed, publish only the intended commits within the scope of the request and confirm the resulting remote head. If the remote base or head changed since reviewing the diff, recheck the diff before publishing.

Open the PR with the title and body or update only the requested fields of the existing PR. Read back the published fields and, for a new PR, verify the base repository and branch and the head repository, branch, and commit. Report any mismatch and return the PR link. Report the blocking error if publication fails.
