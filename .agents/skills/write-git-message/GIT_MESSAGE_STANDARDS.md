# Git message standards

## Select one logical change

Use the request to select the change and the diff to establish what it does. For a staged-only request, use the staged diff. If it is empty, report that there are no staged changes to commit. When the request leaves scope open, prefer the staged diff and fall back to the task's working-tree changes, including relevant untracked files, only when the staged diff is empty. Preserve unrelated index entries and unstaged hunks. If several independent changes fit the request and context cannot resolve the choice, ask which to commit.

## Write for the Git log

Start the subject with an imperative verb and name the outcome. Include the triggering condition when it distinguishes the change. Use the exact flag, command, or symbol when it helps someone find the change later. Use the same term for the same thing throughout the message. Include a count, speedup, or compatibility claim only when the evidence supports it for the changes being committed.

## Apply the repository's format

Read the [commit message template](GIT_MESSAGE_TEMPLATE.md) when writing the message. Prefer the repository's documented format or a consistent pattern in recent commits. In a Conventional Commits repository, choose the type by effect. A change that restores expected behavior is a `fix`, even if most of the diff reorganizes code. Use a stable local scope when it identifies the affected area.

## Add context that will matter later

Give each body sentence one point. Use the body to record decisions a reader could miss in the diff.

## Create the commit

Stage only the selected changes. Commit from the index only when its diff matches the intended change. A path-limited commit uses the working-tree contents of the selected paths, so use it only when all changes in those paths are in scope. When selected hunks share a file with unrelated changes, isolate the selected patch while preserving the existing staging. Stop and report what prevents isolation if the result is uncertain.

Save the verified patch before committing. Compare the new commit's changes with that patch, then report the hash, subject, and any differences. If the commit fails, report the error and any changes to staging. Reverse only staging changes you made and can safely identify. Amend or push only on explicit request.
