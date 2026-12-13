"""Build a fresh, static Pages artifact from the repository root."""
from pathlib import Path
from shutil import copy, rmtree

output = Path(".build/pages")
if output.exists():
    rmtree(output)
output.mkdir(parents=True)
copy("website/site.css", output)
copy("brand/mark.svg", output)
copy("brand/favicon.png", output)
layout = Path("website/layout.html").read_text()
pages = {
    "index": "Read status for Gmail",
    "privacy": "Privacy policy",
    "setup": "Setup and removal",
    "terms": "Terms",
}
for name, title in pages.items():
    content = Path(f"website/{name}.html").read_text()
    (output / f"{name}.html").write_text(layout.format(title=title, content=content))
