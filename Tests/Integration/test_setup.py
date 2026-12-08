import errno
import json
import os
import pty
import select
import signal
import subprocess
import tempfile
import tty
import unittest
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit


def run_setup(arguments=(), *, input_text="", cwd=None, environment=None):
    executable = Path(os.environ.get("MAILBOX_RELAY_BIN", ".build/debug/mailbox-relay")).absolute()
    return subprocess.run(
        [executable, *arguments],
        input=input_text,
        cwd=cwd,
        env=environment,
        capture_output=True,
        text=True,
        timeout=10,
    )


def write_client(directory, filename, project):
    path = Path(directory) / filename
    path.write_text(json.dumps({"installed": {
        "project_id": project,
        "client_id": f"{project}.apps.googleusercontent.com",
        "client_secret": "fixture-secret",
    }}))
    return path


class SetupTests(unittest.TestCase):
    def test_setup_is_available_before_a_relay_config_exists(self):
        with tempfile.TemporaryDirectory() as folder:
            help_result = run_setup(("--help",), cwd=folder)
            setup_result = run_setup(("setup",), cwd=folder)

        self.assertEqual(help_result.returncode, 0, help_result.stderr)
        self.assertIn("mailbox-relay setup", help_result.stdout)
        self.assertIn("Primary mailbox", setup_result.stdout)

    def test_personal_setup_prints_each_accounts_project_links_without_launching_a_browser(self):
        primary = "primary+relay@example.test"
        secondary = "secondary+relay@example.test"
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            primary_client = write_client(directory, "primary.json", "relay-primary")
            secondary_client = write_client(directory, "secondary.json", "relay-secondary")
            input_text = f"{primary}\n{secondary}\n{primary_client}\n{secondary_client}\n\nlater\n"
            launch_marker = directory / "browser-launched"
            for opener in ("open", "osascript", "xdg-open"):
                program = directory / opener
                program.write_text('#!/bin/sh\nprintf "called" > "$RELAY_TEST_BROWSER_MARKER"\n')
                program.chmod(0o700)
            environment = dict(os.environ)
            environment["PATH"] = f"{folder}{os.pathsep}{os.environ.get('PATH', os.defpath)}"
            environment["RELAY_TEST_BROWSER_MARKER"] = str(launch_marker)
            result = run_setup(("setup",), input_text=input_text, cwd=folder, environment=environment)
            self.assertFalse(launch_marker.exists())

        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertNotIn("\x1b", result.stdout)
        self.assertNotIn("/urls", result.stdout)
        self.assertIn("\n2/3  Enable Gmail API\n\n  • Click Enable", result.stdout)
        destinations = []
        for line in result.stdout.splitlines():
            if not line.strip().startswith("https://"):
                continue
            chooser = urlsplit(line.strip())
            query = parse_qs(chooser.query)
            destination = urlsplit(query["continue"][0])
            self.assertEqual(chooser.netloc, "accounts.google.com")
            self.assertEqual(destination.netloc, "console.cloud.google.com")
            destinations.append((query["Email"][0], destination.path, destination.query))
        self.assertEqual(destinations, [
            (primary, "/auth/overview/personal", ""),
            (secondary, "/auth/overview/personal", ""),
            (primary, "/apis/library/gmail.googleapis.com", "project=relay-primary"),
            (secondary, "/apis/library/gmail.googleapis.com", "project=relay-secondary"),
        ])
        self.assertIn("avoids the seven-day Testing expiry", result.stdout)
        self.assertIn("Choose Desktop app", result.stdout)
        self.assertIn("Primary mailbox  https://www.googleapis.com/auth/gmail.metadata", result.stdout)
        self.assertIn("Secondary mailbox  https://www.googleapis.com/auth/gmail.modify", result.stdout)
        self.assertIn("3/3  Authorize both Gmail accounts", result.stdout)
        self.assertIn("Setup installs the relay service and Keychain helper if needed.", result.stdout)
        self.assertIn("Press Enter to prepare the Mac and authorize, or type later", result.stdout)
        self.assertIn("Google Cloud setup complete", result.stdout)
        self.assertNotIn("mailbox project ID:", result.stdout)
        self.assertNotIn("fixture-secret", result.stdout)

    def test_personal_mode_requires_distinct_projects(self):
        with tempfile.TemporaryDirectory() as folder:
            client = write_client(folder, "client.json", "relay-shared")
            result = run_setup(
                ("setup",), input_text=f"primary@example.test\nsecondary@example.test\n{client}\n{client}\n"
            )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Choose a separate Personal mode Desktop client JSON for each mailbox", result.stderr)
        self.assertNotIn("/apis/library/gmail.googleapis.com", unquote(result.stdout))

    def test_rex_shows_full_urls_by_default_and_quits_on_interrupt(self):
        with tempfile.TemporaryDirectory() as folder:
            primary = write_client(folder, "primary.json", "relay-primary")
            secondary = write_client(folder, "secondary.json", "relay-secondary")
            master, terminal = pty.openpty()
            tty.setraw(terminal)
            executable = Path(os.environ.get("MAILBOX_RELAY_BIN", ".build/debug/mailbox-relay")).absolute()
            process = subprocess.Popen(
                [executable, "setup"],
                stdin=terminal,
                stdout=terminal,
                stderr=subprocess.PIPE,
                env={**os.environ, "TERM": "xterm-rex"},
            )
            os.close(terminal)
            try:
                inputs = f"primary@example.test\nsecondary@example.test\n{primary}\n{secondary}\n"
                os.write(master, inputs.encode())
                output = bytearray()
                while b"Press Enter when done:" not in output and select.select([master], [], [], 5)[0]:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError as error:
                        if error.errno != errno.EIO:
                            raise
                        break
                    if not chunk:
                        break
                    output.extend(chunk)
                if process.poll() is None:
                    process.send_signal(signal.SIGINT)
                _, stderr = process.communicate(timeout=5)
            finally:
                os.close(master)
                if process.poll() is None:
                    process.kill()
                    process.wait()

        transcript = output.decode()
        self.assertIn("Press Ctrl+C to quit.", transcript)
        self.assertIn("Primary mailbox email:   Secondary mailbox email: ", transcript)
        self.assertNotIn("/urls", transcript)
        self.assertNotIn("\x1b", transcript)
        lines = transcript.splitlines()
        links = [(label.strip(), url.strip()) for label, url in zip(lines, lines[1:])
                 if url.startswith("    https://accounts.google.com/AccountChooser?")]
        self.assertEqual([label for label, _ in links], [
            "Primary mailbox", "Secondary mailbox",
            "Primary mailbox · relay-primary", "Secondary mailbox · relay-secondary",
        ])
        destinations = [
            urlsplit(parse_qs(urlsplit(url).query)["continue"][0])
            for _, url in links
        ]
        self.assertEqual([destination.path for destination in destinations], [
            "/auth/overview/personal", "/auth/overview/personal",
            "/apis/library/gmail.googleapis.com", "/apis/library/gmail.googleapis.com",
        ])
        self.assertEqual([destination.query for destination in destinations], [
            "", "", "project=relay-primary", "project=relay-secondary",
        ])
        self.assertNotIn("Google Cloud setup complete.", transcript)
        self.assertEqual(process.returncode, -signal.SIGINT, stderr.decode())

    def test_refuses_to_continue_with_the_same_mailbox_twice(self):
        result = run_setup(("setup",), input_text="example@gmail.com\nExample@gmail.com\n")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("distinct", result.stderr.lower())
        self.assertNotIn("https://", result.stdout)

    def test_end_of_input_before_the_next_stage_stops_printing_setup_links(self):
        result = run_setup(
            ("setup",), input_text="primary@example.test\nsecondary@example.test\n"
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("stopped before completion", result.stderr.lower())
        self.assertNotIn("/apis/library/gmail.googleapis.com", unquote(result.stdout))
