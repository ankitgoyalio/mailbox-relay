---
name: audit-feature-coverage
description: Find missing entry points, inconsistent feature behavior across clients or integrations, and changes users cannot find or undo.
license: MIT
---

# Audit feature coverage

Audit the named feature or current change read-only. Clarify an ambiguous target.

**Who can reach which outcome?** Derive expected paths from requirements and public contracts. Search beyond the diff for alternate callers, shortcuts and automation. Similar features suggest paths but cannot establish scope.

Trace each expected path from registration to observable result. Check for missing callers even when the shared handler works. For clients, providers, access rules, operating modes, state changes or guidance, apply the matching [coverage checks](references/coverage-checks.md).

Group gaps by cause. Cite the expectation and where each path breaks, the user impact and whether evidence comes from code or runtime. Account for remaining paths as verified, intentionally excluded or unknown. Name the missing evidence for each unknown.
