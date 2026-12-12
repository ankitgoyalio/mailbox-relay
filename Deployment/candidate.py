"""Package a private mbrelay candidate or render its local Homebrew formula."""

import argparse
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
from pathlib import Path

DEPLOYMENT = Path(__file__).resolve().parent


def revision():
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=DEPLOYMENT, text=True).strip()


def archive_path(directory, environment, version):
    if environment not in ("development", "production") or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        sys.exit("Expected development or production and a numeric X.Y.Z version.")
    name = "mbrelay-dev" if environment == "development" else "mbrelay"
    return directory / f"{name}-{version}.tar.gz"


def package(args):
    archive = archive_path(args.directory, args.environment, args.version)
    args.directory.mkdir(mode=0o700)
    with tarfile.open(archive, "x:gz") as bundle:
        for name in ("mbrelay", "mbrelay-keychain", "Mailbox Relay.app/Contents/Info.plist",
                     "Mailbox Relay.app/Contents/MacOS/mbrelay-notify",
                     "Mailbox Relay.app/Contents/Resources/Mailbox Relay.icns",
                     "Mailbox Relay.app/Contents/_CodeSignature/CodeResources"):
            path = args.binaries / name
            if path.is_symlink() or not path.is_file():
                sys.exit("Missing candidate component.")
            bundle.add(path, arcname=name)
    record = dict(environment=args.environment, version=args.version, revision=revision(),
                  sha256=hashlib.sha256(archive.read_bytes()).hexdigest())
    (args.directory / "manifest.json").write_text(json.dumps(record) + "\n")


def verified_archive(args):
    record = json.loads((args.directory / "manifest.json").read_text())
    environment = record["environment"]
    archive = archive_path(args.directory, environment, record["version"])
    if revision() != record["revision"] or hashlib.sha256(archive.read_bytes()).hexdigest() != record["sha256"]:
        sys.exit("Candidate source revision or checksum mismatch.")
    return record, archive


def encrypt(args):
    _, archive = verified_archive(args)
    clear = io.BytesIO()
    with tarfile.open(fileobj=clear, mode="w") as bundle:
        for path in (archive, args.directory / "manifest.json"):
            bundle.add(path, arcname=path.name)
    subprocess.run(["openssl", "cms", "-encrypt", "-binary", "-aes-256-cbc", "-outform", "DER",
                    "-out", args.output, args.recipient], input=clear.getvalue(), check=True)


def formula(args):
    record, archive = verified_archive(args)
    environment = record["environment"]
    development = environment == "development"
    template = (DEPLOYMENT / "mbrelay.rb.in").read_text()
    for key, value in {
        "CLASS": "MbrelayDev" if development else "Mbrelay",
        "RESOURCE_SUFFIX": "-dev" if development else "-production",
        "SUFFIX": "-dev" if development else "",
        "ENVIRONMENT": environment,
        "MAILBOX_RELAY_VERSION": record["version"],
        "MAILBOX_RELAY_SHA256": record["sha256"],
        "MAILBOX_RELAY_ARCHIVE": archive.resolve().as_uri(),
    }.items():
        template = template.replace(f"__{key}__", value)
    print(template, end="")


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    build = commands.add_parser("package")
    build.add_argument("environment")
    build.add_argument("version")
    build.add_argument("binaries", type=Path)
    build.add_argument("directory", type=Path)
    build.set_defaults(run=package)
    render = commands.add_parser("formula")
    render.add_argument("directory", type=Path)
    render.set_defaults(run=formula)
    delivery = commands.add_parser("encrypt")
    delivery.add_argument("directory", type=Path)
    delivery.add_argument("recipient", type=Path)
    delivery.add_argument("output", type=Path)
    delivery.set_defaults(run=encrypt)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
