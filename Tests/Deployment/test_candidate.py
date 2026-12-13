import hashlib
import io
import json
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

DEPLOYMENT = Path(__file__).resolve().parents[2] / "Deployment"


class Candidate(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        for name in ("mbrelay", "mbrelay-keychain", "development.json"):
            (self.root / name).write_text("dummy-" + name)
        self.app_files = ["Mailbox Relay.app/Contents/" + name for name in (
            "Info.plist", "MacOS/mbrelay-notify", "Resources/Mailbox Relay.icns", "_CodeSignature/CodeResources")]
        for name in self.app_files:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("dummy-" + name)
        (self.root / "Mailbox Relay.app/private.json").write_text("exclude")
        self.archive_name = "mbrelay-dev-1.2.3.tar.gz"

    def package(self):
        subprocess.run(["python3", DEPLOYMENT / "candidate.py", "package", "development",
                        "1.2.3", self.root, self.root / "candidate"], check=True)
        return self.root / "candidate"

    def test_archive_includes_only_signed_components_and_traceable_checksum(self):
        directory = self.package()
        archive = directory / self.archive_name
        with tarfile.open(archive) as package:
            self.assertCountEqual(package.getnames(), ["mbrelay", "mbrelay-keychain", *self.app_files])
        record = json.loads((directory / "manifest.json").read_text())
        self.assertEqual(record, {
            "environment": "development", "version": "1.2.3",
            "revision": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
            "sha256": hashlib.sha256(archive.read_bytes()).hexdigest(),
        })

    def test_local_formula_binds_service_and_helper_to_verified_archive(self):
        directory = self.package()
        command = ["python3", DEPLOYMENT / "candidate.py", "formula", directory]
        formula = subprocess.check_output(command, text=True)
        archive = directory / self.archive_name
        self.assertIn(f'url "{archive.resolve().as_uri()}"', formula)
        self.assertIn(f'sha256 "{hashlib.sha256(archive.read_bytes()).hexdigest()}"', formula)
        self.assertIn('libexec.install "mbrelay", "mbrelay-keychain", "Mailbox Relay.app"', formula)
        self.assertIn('Library/Application Support/MailboxRelay-dev', formula)
        self.assertIn('name macos: "sh.brew.mbrelay-dev"', formula)
        self.assertIn('run [opt_libexec/"mbrelay", "--config", directory/"relay.json", "sync"]', formula)
        self.assertIn("interval 900", formula)
        self.assertIn("run_at_load true", formula)
        self.assertIn('assert_equal "development"', formula)
        self.assertNotIn("__", formula)
        archive.write_text("tampered")
        result = subprocess.run(command, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(result.stdout)

    def test_only_recipient_can_recover_packaged_client(self):
        directory = self.package()
        cert, key = self.root / "recipient.pem", self.root / "private.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=dummy", "-keyout", key, "-out", cert], check=True, capture_output=True)
        delivery = self.root / "candidate.cms"
        subprocess.run(["python3", DEPLOYMENT / "candidate.py", "encrypt", directory, cert, delivery], check=True)
        self.assertNotIn(b"dummy-mbrelay", delivery.read_bytes())
        clear = subprocess.check_output(["openssl", "cms", "-decrypt", "-binary", "-inform", "DER",
                                         "-in", delivery, "-inkey", key, "-recip", cert])
        with tarfile.open(fileobj=io.BytesIO(clear)) as bundle:
            self.assertEqual(sorted(bundle.getnames()), ["manifest.json", self.archive_name])
            self.assertEqual(bundle.extractfile(self.archive_name).read(), (directory / self.archive_name).read_bytes())

    def test_missing_signing_input_stops_before_build_without_disclosing_client(self):
        result = subprocess.run(["bash", DEPLOYMENT / "release-candidate.sh", "development", "1.2.3"],
                                env={"RUNNER_TEMP": str(self.root), "DESKTOP_CLIENT": "dummy-client"},
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing protected release input", result.stderr)
        self.assertNotIn("dummy", result.stdout + result.stderr)
        self.assertFalse((self.root / "candidate.cms").exists())

    def test_unconfigured_release_fails_smoke_and_rejects_simulated_disconnect(self):
        build = ["swift", "build", "-c", "release", "--scratch-path", self.root / "build"]
        subprocess.run([*build, "--product", "mbrelay"], cwd=DEPLOYMENT.parent, check=True, capture_output=True)
        relay = Path(subprocess.check_output([*build, "--show-bin-path"], cwd=DEPLOYMENT.parent,
                                             text=True).strip()) / "mbrelay"
        self.assertNotIn("CLIENT_JSON", subprocess.check_output([relay, "--help"], text=True))
        result = subprocess.run(["bash", DEPLOYMENT / "smoke-cli.sh", "development", relay])
        self.assertNotEqual(result.returncode, 0)
        config = self.root / "relay.json"
        config.write_text(json.dumps({"primaryEmail": "a@example.test", "secondaryEmail": "b@example.test",
                                      "fixture": {"baseURL": "http://127.0.0.1:1"}}))
        result = subprocess.run([relay, "--config", config, "disconnect"], capture_output=True, text=True)
        self.assertIn("Usage:", result.stderr)
        self.assertFalse(list(self.root.glob("relay.json.*")))

    def test_signing_gate_rejects_ad_hoc_signatures_with_expected_identifiers(self):
        for name, suffix in [("mbrelay", ""), ("mbrelay-keychain", ".keychain")]:
            path = self.root / name
            shutil.copy("/usr/bin/true", path)
            subprocess.run(["codesign", "--force", "--sign", "-", "--identifier",
                            "io.ankitgoyal.mbrelay-dev" + suffix, path], check=True, capture_output=True)
        result = subprocess.run(["bash", DEPLOYMENT / "verify-signatures.sh", "development",
                                 self.root, "0" * 40], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unexpected candidate signature", result.stderr)
