# Write from the review diff

For an existing PR, identify the base and head commits from its metadata. For a new PR, use the intended branches, including the parent branch as the base in a stack. Compare the head with its merge base using `git diff BASE...HEAD`. Write from that diff and the user’s request.

If the local range is unavailable, use the exact review diff supplied by the user or request the missing commits or diff.

- **Title.** Name the outcome using the repository’s title format.
- **Full description.** Cover every material change in the review range using the [description guide](description.md).
