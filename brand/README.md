# Mailbox Relay artwork

The envelope and check represent a read-status change. Keep the blue tile
behind both shapes on light and dark surfaces. Use **Mailbox Relay** for
the product, `mbrelay` for the command and `mailbox-relay` for the repository.

| Surface | Asset | Usage |
| --- | --- | --- |
| Website | [mark.svg](mark.svg) | Scale the original vector to fit the header. Use [favicon.png](favicon.png) for a 32 × 32 browser icon. |
| GitHub | [github.png](github.png) | Display the 256 × 256 export at 80 pixels above the README heading. Leave alt text empty when the name is adjacent. |
| Google OAuth | [oauth.png](oauth.png) | Use the 120 × 120 export as the [app logo](https://support.google.com/cloud/answer/15549049) with the app name Mailbox Relay. |
| macOS notifications | [Mailbox Relay.icns](Mailbox%20Relay.icns) | Use as the sending app’s bundle icon. It includes 16, 32, 128, 256 and 512 point sizes at 1× and 2×. |

## Visual review

These local mockups show the favicon at 16 pixels, the GitHub heading,
the Google sign-in logo and a notification with the 32-pixel app icon.
The envelope fold and green check remain distinct on both backgrounds.
The mockups do not document a live deployment or Google approval.

![Mailbox Relay on light and dark backgrounds](preview.png)

## Updating the artwork

Edit `mark.svg`, then run these commands from the repository root on macOS.

```sh
bash brand/export.sh
bash brand/check.sh
```

The scripts use the system tools `sips` and `iconutil`. The check renders
the SVG, inspects dimensions and alpha channels, checks the OAuth file
size and verifies the README branding. Review the exports at actual size
and refresh the mockup separately when the design changes.
