## Agent skills

### Issue tracker

Use GitHub Issues through `gh`. See `docs/agents/issue-tracker.md` when reading or writing tickets.

### Triage labels

Use the default triage vocabulary. See `docs/agents/triage-labels.md` when applying a triage role.

### Domain docs

This repo uses a single-context layout. See `docs/agents/domain.md` before exploring domain code.

## Verification

Run focused tests during development and `make check` before handing off
changes. Report any skipped or failed checks. Use `make test` for the full
Swift suite so production isolation runs. Use `make format` to fix Swift
formatting. See [CONTRIBUTING.md](CONTRIBUTING.md) for individual checks.
Keep fixture checks separate from signed installs and live Gmail operations.
