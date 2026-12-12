# PR message template

Follow the repository's required template when present. Otherwise use this layout. Include the issue link when available, the change outline when a visual helps, and merge risk when it affects review. In Verification, report the observed result and pair it with a baseline when available. Replace placeholders and remove unused sections before publishing.

```markdown
<Relevant issue or design link>

## Summary

<One sentence on the problem or goal, followed by the resulting behavior. Include reviewer notes here when they explain a constraint or decision.>

## Change outline

<Brief caption and a compact diff sketch, tree, or diagram showing the changed relationship.>

## Verification

- **Before:** <Observed baseline and how it was captured>
- **After:** <Observed result and the check that produced it>
- **Gap:** <Any missing check or evidence that affects review>

## Merge risk

- **Blast radius:** <Affected users, systems, or data and the failure they could see>
- **Rollback:** <What a revert restores, plus any migration, separate recovery step, or irreversible effect>
```
