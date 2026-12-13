import json
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

BUILD = Path(__file__).resolve().parents[2] / "Deployment/build.py"


class ConfiguredBuild(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)

    def build(self, environment, client, *options):
        result = subprocess.run(
            ["python3", BUILD, environment, client, self.root / environment, *options],
            capture_output=True, text=True,
        )
        log = result.stdout + result.stderr
        self.assertNotIn("dummy", log)
        return result.returncode, log

    def test_missing_production_download_never_uses_development(self):
        (self.root / "development.json").write_text(json.dumps(download("development")))
        status, log = self.build("production", self.root / "production.json")
        self.assertNotEqual(status, 0)
        self.assertIn("Missing or unreadable production Desktop client", log)
        self.assertFalse((self.root / "production/mbrelay").exists())

    def test_rejects_the_other_environments_wizard_download(self):
        path = self.root / "development.json"
        path.write_text(json.dumps(download("development")))
        status, log = self.build("production", path)
        self.assertNotEqual(status, 0)
        self.assertIn("Wrong environment", log)

    def test_invalid_download_fails_privately(self):
        path = self.root / "dummy-private.json"
        client = download("production")["installed"]
        for raw in [
            "dummy malformed", json.dumps({"web": client}),
            json.dumps({"installed": dict(client, client_secret=" ")}),
            json.dumps({"installed": dict(client, client_id="dummy")}),
            json.dumps({"installed": dict(client, project_id=42)}),
            json.dumps({"installed": client, "refresh_token": "dummy-grant"}),
            json.dumps({"installed": dict(client, access_token="dummy-grant")}),
        ]:
            path.write_text(raw)
            status, log = self.build("production", path)
            self.assertNotEqual(status, 0)
            self.assertIn("Invalid production Desktop client", log)

    def test_both_roles_use_only_the_selected_client(self):
        for environment in ["development", "production"]:
            path = self.root / (environment + ".json" if environment == "production" else "my client.json")
            path.write_text(json.dumps(download(environment)))
            status, log = self.build(environment, path, "--with-helper")
            self.assertEqual(status, 0, log)
            relay = self.root / environment / "mbrelay"
            helper = relay.with_name("mbrelay-keychain")
            self.assertEqual(subprocess.check_output([helper, "--environment"], text=True).strip(), environment)
            contents = relay.parent / "Mailbox Relay.app/Contents"
            info = plistlib.loads((contents / "Info.plist").read_bytes())
            suffix = "-dev" if environment == "development" else ""
            self.assertEqual(info["CFBundleIdentifier"], f"io.ankitgoyal.mbrelay{suffix}.notifications")
            self.assertEqual(info["CFBundleName"], "Mailbox Relay")
            self.assertTrue((contents / "MacOS" / info["CFBundleExecutable"]).is_file())
            self.assertEqual((contents / "Resources" / info["CFBundleIconFile"]).read_bytes(),
                             (BUILD.parents[1] / "brand/Mailbox Relay.icns").read_bytes())
            path.unlink()
            setup = subprocess.run([relay, "setup"], stdin=subprocess.DEVNULL, capture_output=True, text=True)
            self.assertEqual(setup.returncode, 1)
            self.assertIn("This build includes one Desktop client for both mailboxes.", setup.stdout)
            self.assertIn("Run login enrollment in an interactive terminal", setup.stderr)
            subprocess.run(["bash", BUILD.with_name("smoke-cli.sh"), environment, relay], check=True)
            self.assertEqual(subprocess.check_output([relay, "--environment"], text=True).strip(), environment)
            help_text = subprocess.check_output([relay, "--help"], text=True)
            self.assertNotIn("CLIENT_JSON", help_text)
            self.assertIn(f"mbrelay{suffix} status", help_text)
            self.assertIn(f"mbrelay{suffix} sync now", help_text)
            simulated = subprocess.run([relay, "--config", self.root / "absent.json", "disconnect"],
                                       capture_output=True, text=True)
            self.assertIn("Usage:", simulated.stderr)
            self.assertIn("enroll-login [--callback-port PORT]", help_text)
            for key in [None, "project_id", "client_id", "client_secret"]:
                candidate = download(environment)
                if key:
                    candidate["installed"][key] = "dummy-mismatch"
                result = subprocess.run(
                    [relay, "--verify-oauth-client"], input=json.dumps(candidate),
                    capture_output=True, text=True,
                )
                self.assertNotIn("dummy", result.stdout + result.stderr)
                self.assertEqual(result.returncode == 0, key is None)


def download(environment):
    return {"installed": {
        "project_id": "dummy-" + environment,
        "client_id": f"123-dummy-{environment}.apps.googleusercontent.com",
        "client_secret": "dummy-secret-" + environment,
    }}


if __name__ == "__main__":
    unittest.main()
