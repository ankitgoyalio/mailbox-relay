# Working on Mailbox Relay

Use a Mac with Xcode or Command Line Tools providing Swift 6 and Make.
Install Python 3 with venv and pip. Google Chrome is needed for the website
tests. From the repository root, run `make check` before opening a PR.

The first run downloads tools from GitHub and PyPI into `.build/checks`.
It reuses SwiftFormat 0.64.8 if available. The scripts verify downloaded
SwiftFormat and actionlint archives against pinned SHA-256 checksums.
Ruff, ShellCheck and Playwright use project-local virtual environments.
No global Python installation changes are needed.

## Choose a command

| Command | What it does |
| --- | --- |
| `make build` | Compile the debug CLI without a Desktop client. |
| `make test` | Build a separate production variant, then run Swift unit and CLI tests with the isolation test enabled. |
| `make test-deployment` | Build both configured release variants with dummy clients, test private packaging and validate brand assets. |
| `make lint` | Check Swift formatting, Python, shell scripts and Actions workflows. |
| `make format` | Rewrite Swift files using the same formatter as CI. |
| `make website` | Regenerate the site and run static checks and Chrome tests over loopback. |
| `make check` | Run lint, Swift tests, deployment tests and website checks. |
| `make clean` | Remove only `.build/checks` and `.build/pages`. |

For a single Swift test, run `swift test --scratch-path .build/checks/development --filter ApplyCLITests`.
Use `make test` for complete coverage. The cross-environment test needs
`MBRELAY_PRODUCTION_BIN`, which the Makefile sets automatically.

## What runs on GitHub

Pull requests and pushes to main run `make lint-tools` on Linux,
`make lint-swift` and `make test` on one Mac, and `make test-deployment`
on another. The [website workflow](.github/workflows/pages.yml) runs
`make website` when the site, artwork, Makefile or website workflow changes.
Local `make check` always includes the website.

These checks use temporary fixtures and dummy credentials. They do not
need Gmail consent, a configured installation or release signing secrets.
They leave the installed relay and its approval alone. Keep real OAuth
downloads and signing files outside the checkout. For separate live checks,
see [deployment validation](docs/deployment-validation.md) and
[private candidates](docs/private-candidates.md).

For an optional live performance check and an offline reporting fixture, see
[the indexing benchmark](docs/indexing-benchmark.md).
