# Commit message template

Use the repository's required template when available. Otherwise apply this layout. Write a plain imperative subject or use `<type>(<scope>): <imperative outcome>` for Conventional Commits. Omit the scope and its parentheses when it adds no useful location information. Use the repository's breaking-change marker when applicable.

Include the body when the reason, tradeoff, or constraint needs explanation. For a breaking Conventional Commit that needs migration instructions, use a `BREAKING CHANGE:` footer that states who is affected and what they must change. Replace placeholders, remove unused blocks, and leave a blank line between the blocks you keep.

```text
<Imperative subject in the repository's format>

<Reason, tradeoff, or constraint>

BREAKING CHANGE: <impact and migration step>
```
