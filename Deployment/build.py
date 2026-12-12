"""Build a preconfigured mbrelay from one Google Desktop download."""

import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def desktop_client(raw):
    download = json.loads(raw)
    if not isinstance(download, dict) or set(download) != {"installed"}:
        raise ValueError
    client = download["installed"]
    allowed = {"project_id", "client_id", "client_secret", "auth_uri", "token_uri",
               "auth_provider_x509_cert_url", "redirect_uris"}
    if not isinstance(client, dict) or set(client) - allowed:
        raise ValueError
    patterns = {
        "project_id": r"[a-z][a-z0-9-]{4,28}[a-z0-9]",
        "client_id": r"[0-9]+-[a-zA-Z0-9_-]+\.apps\.googleusercontent\.com",
        "client_secret": r"[A-Za-z0-9_-]+",
    }
    for key, pattern in patterns.items():
        value = client.get(key)
        if not isinstance(value, str) or not re.fullmatch(pattern, value):
            raise ValueError
    return client


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("environment", choices=["development", "production"])
    parser.add_argument("client", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--with-helper", action="store_true", help="also build the matching Keychain helper and notification app")
    args = parser.parse_args()
    name = args.client.name.lower()
    if name in {"development.json", "production.json"} and name != args.environment + ".json":
        sys.exit("Wrong environment for this Desktop client filename.")
    try:
        raw = args.client.read_bytes()
    except OSError:
        sys.exit(f"Missing or unreadable {args.environment} Desktop client JSON.")
    try:
        client = desktop_client(raw)
    except (ValueError, RecursionError):
        sys.exit(f"Invalid {args.environment} Desktop client JSON. Use a Google Desktop download.")

    source = Path(__file__).resolve().parents[1]
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.resolve()) as scratch:
        # Isolate generated source and SwiftPM artifacts from ordinary builds.
        package = Path(scratch)
        shutil.copy(source / "Package.swift", package)
        shutil.copytree(source / "Sources", package / "Sources")
        shutil.copytree(source / "Tests", package / "Tests")
        generated = package / "Sources/MailboxRelay/ConfiguredClient.swift"
        generated.write_text(
            'extension DesktopOAuthClient {\n'
            '    static let configured: Self? = Self('
            f'projectID: "{client["project_id"]}", clientID: "{client["client_id"]}", '
            f'clientSecret: "{client["client_secret"]}")\n}}\n'
        )
        command = ["swift", "build", "-c", "release", "--product", "mbrelay", "-Xswiftc", "-DMBRELAY_CONFIGURED"]
        if args.environment == "production":
            command.extend(["-Xswiftc", "-DMBRELAY_PRODUCTION"])
        # Compiler diagnostics may include excerpts of generated source.
        result = subprocess.run(command, cwd=package, capture_output=True)
        if result.returncode:
            sys.exit("Configured build failed. Check the toolchain with swift build -c release.")
        relay = package / ".build/release/mbrelay"
        check = subprocess.run([relay, "--verify-oauth-client"], input=raw, capture_output=True)
        if check.returncode:
            sys.exit("Configured build failed the offline OAuth client check.")
        if args.with_helper:
            helper = package / "mbrelay-keychain"
            command = ["swiftc", "-O", "-I", "Sources/CLoginKeychain", "-o", helper,
                       "Deployment/KeychainTool.swift", "Sources/MailboxRelay/Shared/Deployment/LoginKeychain.swift"]
            if args.environment == "production":
                command.append("-DMBRELAY_PRODUCTION")
            if subprocess.run(command, cwd=source, capture_output=True).returncode:
                sys.exit("Keychain helper build failed.")
            subprocess.run([sys.executable, source / "Deployment/notifications.py", args.environment, args.output], check=True)
            helper.replace(args.output / helper.name)
        relay.replace(args.output / "mbrelay")


if __name__ == "__main__":
    main()
