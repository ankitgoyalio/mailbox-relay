# Isolate a partial commit

Record which changes are staged and unstaged before selecting a method.

- **Whole files with unrelated staging elsewhere.** A path-limited commit includes the working-tree contents of each named file. Review those paths against HEAD and use this method only when every change in them belongs in the commit.
- **Mixed hunks.** Isolate the selected patch in a temporary index based on HEAD. Review its staged diff against the selection. Plan how to preserve unrelated staged hunks and leave excluded working-tree edits unstaged. Stop if you cannot separate them reliably.

Return to the main workflow for message and verification. After a temporary-index commit, reconcile only the committed hunks in the original index against the new HEAD. Verify that remaining staged and unstaged hunks match their original assignments.
