"""Build the environment-specific Mailbox Relay notification app for signing."""

import argparse
import plistlib
import shutil
import subprocess
from pathlib import Path


def build_notifications(environment, output):
    root = Path(__file__).resolve().parents[1]
    suffix = "-dev" if environment == "development" else ""
    contents = output / "Mailbox Relay.app/Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir()
    icon = "Mailbox Relay.icns"
    shutil.copy(root / "brand" / icon, contents / "Resources")
    info = dict(CFBundleIdentifier=f"io.ankitgoyal.mbrelay{suffix}.notifications",
                CFBundleExecutable="mbrelay-notify", CFBundleName="Mailbox Relay",
                CFBundlePackageType="APPL", CFBundleIconFile=icon, CFBundleVersion="1",
                CFBundleShortVersionString="1.0", LSUIElement=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    command = ["swiftc", "-O", "-o", contents / "MacOS" / info["CFBundleExecutable"],
               root / "Deployment/NotificationApp.swift",
               root / "Sources/MailboxRelay/Shared/Deployment/ReconnectNotice.swift"]
    if environment == "production":
        command.append("-DMBRELAY_PRODUCTION")
    subprocess.run(command, check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("environment", choices=["development", "production"])
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    build_notifications(args.environment, args.output)
