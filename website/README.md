# Mailbox Relay website

Run from the repository root with Python 3 and Google Chrome installed.
Only the browser tests need Playwright. The build replaces `.build/pages`.

```sh
python3 website/build.py
python3 website/check.py
python3 -m venv .build/site-env
.build/site-env/bin/pip install playwright==1.66.0
.build/site-env/bin/python website/test_site.py
```

## Publish after domain verification

1. Confirm control of `ankitgoyal.io` and verify ownership for GitHub Pages
   and Google Search Console. Confirm the support inbox works and is selectable
   in Google's consent settings. Compare all four pages with the actual signed
   build using the [production checklist](../docs/oauth-verification.md).
2. With domain access authorized, select GitHub Actions as the repository's
   Pages source. Configure `mbrelay.ankitgoyal.io` in Pages settings and point
   its DNS CNAME to `ankitgoyalio.github.io`. Wait for DNS validation and
   certificate issuance, then enable Enforce HTTPS. Custom Actions deployments
   use the domain in Pages settings.
3. Set repository variable `MBRELAY_PAGES_VERIFIED` to `true` only after those
   checks. Run **Mailbox Relay website** on `main` for initial publication.
   Subsequent pushes to main affecting website, brand or workflow files deploy
   automatically. Pull requests only build and test. Clear the variable to
   suspend future deployments.
4. Check the deployment result, HTTPS and redirects from HTTP. In fresh desktop
   and mobile browser profiles open [the homepage](https://mbrelay.ankitgoyal.io/),
   [privacy](https://mbrelay.ankitgoyal.io/privacy.html),
   [terms](https://mbrelay.ankitgoyal.io/terms.html) and
   [setup](https://mbrelay.ankitgoyal.io/setup.html). Check keyboard navigation,
   zoom, all links, support email and artwork. Inspect Network and Storage
   for unexpected requests, cookies and persistent data. Confirm no OAuth
   callback is served. Record results before submitting to Google.
5. Keep the release notice until branding and both restricted scopes are
   approved and the official package is available. Update the availability
   test with the release copy.
