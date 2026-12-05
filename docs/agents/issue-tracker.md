# GitHub Issues

Use `gh` for issues and specs. Resolve the repository from the checkout.
Before creating the first issue in a session, run `gh repo view --json nameWithOwner`.
If `gh` resolves to an upstream repository the user does not own, confirm the target.

## Issues

- Publish with `gh issue create --title "..." --body-file <path>`.
- Fetch with `gh issue view <number> --json number,title,body,labels,comments`.
- Find issues with `gh issue list` and the relevant `--state` and `--label` filters.
- Comment with `gh issue comment <number> --body-file <path>`.
- Apply or remove labels with `gh issue edit <number> --add-label <label>` or `--remove-label <label>`.
- To close an issue with an explanation, post the comment first, then run `gh issue close <number>`.

## Parent issues and blockers

- Link a child with `gh issue create --parent <parent>` or `gh issue edit <parent> --add-sub-issue <child>`.
- Record a blocker with `gh issue create --blocked-by <blocker>` or `gh issue edit <child> --add-blocked-by <blocker>`.
- When native links are unavailable, put `Part of #<parent>` or `Blocked by: #<blocker>` at the top of the child body.
- Count open blockers with `gh api 'repos/{owner}/{repo}/issues/<n>' --jq .issue_dependencies_summary.blocked_by`. For body-only blockers, read each linked issue. A ticket is unblocked when every blocker is closed.

## Pull requests as a triage surface

**PRs as a request surface: no.**

When enabled, discover open PRs whose author association is outside `OWNER`, `MEMBER`, and `COLLABORATOR`. Use `gh pr view`, `gh pr view --comments`, and `gh pr diff` to read a PR. Use `gh pr comment`, `gh pr edit`, and `gh pr close` to apply the outcome. Resolve bare references with `gh pr view <number>`, falling back to `gh issue view <number>`.

## Wayfinding

- Keep the map in one issue labeled `wayfinder:map`. Record Notes, Decisions-so-far, and Fog in its body.
- Link tickets as sub-issues and label each `wayfinder:research`, `wayfinder:prototype`, `wayfinder:grilling`, or `wayfinder:task`. If sub-issues are unavailable, track children in the map's task list and use `Part of #<map>` in the child body.
- Find the first open, unassigned child with zero open blockers in map order. Claim it with `gh issue edit <number> --add-assignee @me` before other writes.
- Resolve a ticket by posting the answer, closing the issue, and adding a short decision and link to the map.
