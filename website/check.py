"""Reject unexpected files and stale branding before uploading to Pages."""
from pathlib import Path

output = Path(".build/pages")
expected = {"index.html", "setup.html", "privacy.html", "terms.html",
            "site.css", "mark.svg", "favicon.png"}
actual = {entry.name for entry in output.iterdir()}
if actual != expected:
    raise SystemExit(f"Unexpected or missing Pages entries: {actual ^ expected}")
for asset in ("mark.svg", "favicon.png"):
    if (output / asset).read_bytes() != (Path("brand") / asset).read_bytes():
        raise SystemExit(f"Wrong artwork: {asset}")
