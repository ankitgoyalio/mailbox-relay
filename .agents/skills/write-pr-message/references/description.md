# Write the description

Use the local repository template when present. Otherwise use the headings below, omitting empty sections. Include issue or design links supplied by the user.

## Summary

Connect the problem to the resulting behavior in repository terms. Explain constraints that affect review.

## Change outline

Illustrate a relationship when prose alone leaves it unclear. Place a small diff beside a changed contract or a tree beside an explanation of ownership or execution order.

## Verification

Name each check and its observed result. Pair before and after when both were observed. Use captures for visible changes and executed checks for behavior. Link detailed evidence and identify material gaps.

## Merge risk

For changes to a contract, rollout, or persisted data, identify who could experience which failure. Distinguish what a revert restores, what requires separate recovery, and which effects are irreversible. Tie mitigations to evidence.
