"""Configuration and subprocess helpers for Mailbox Relay CLI tests."""

import json
import os
import subprocess
from pathlib import Path


PRIMARY_EMAIL = "primary@example.test"
SECONDARY_EMAIL = "secondary@example.test"
PRIMARY_TOKEN = "primary-fixture-token"
SECONDARY_TOKEN = "secondary-fixture-token"
SCOPE_PREFIX = "https://www.googleapis.com/auth/"


def fixture_configuration(base_url):
    return {
        "primaryEmail": PRIMARY_EMAIL,
        "secondaryEmail": SECONDARY_EMAIL,
        "fixture": {
            "baseURL": base_url,
            "primary": {
                "accessToken": PRIMARY_TOKEN,
                "scopes": [SCOPE_PREFIX + "gmail.metadata"],
            },
            "secondary": {
                "accessToken": SECONDARY_TOKEN,
                "scopes": [SCOPE_PREFIX + "gmail.modify"],
            },
        },
    }


def write_configuration(path, configuration):
    path.write_text(json.dumps(configuration))
    return path


def relay_command(config_path, *arguments):
    executable = Path(os.environ.get("MAILBOX_RELAY_BIN", ".build/debug/mailbox-relay")).absolute()
    return [executable, "--config", config_path, *arguments]


def run_relay(config_path, *arguments, cwd=None):
    return subprocess.run(
        relay_command(config_path, *arguments),
        cwd=cwd,
        capture_output=True,
        text=True,
        timeout=10,
    )
