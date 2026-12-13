import json
import subprocess
import unittest
from pathlib import Path

REPORT = Path(__file__).resolve().parents[2] / "Deployment/indexing_benchmark.py"


class IndexingBenchmark(unittest.TestCase):
    def setUp(self):
        self.sample = json.loads(Path(__file__).with_name("indexing-fixture.json").read_text())

    def report(self, **changes):
        return subprocess.run(["python3", REPORT], input=json.dumps(dict(self.sample, **changes)),
                              capture_output=True, text=True)

    def test_fixture_separates_parallel_scans_and_validation_from_interactive_wait(self):
        result = self.report()
        self.assertEqual(result.returncode, 0, result.stderr)
        for line in (
            "Fixture only. Live targets and free tier unverified.",
            "Interactive setup 59.999s (<60s) PASS",
            "Cold indexing 4200.000s (<=4200s) PASS",
            "Interruptions 2 totaling 40.000s (included in cold indexing)",
            "Cached validation 9.999s (<10s) PASS",
            "Primary 18300 indexed, 500 resumed, 18300 cached, final refresh 0.850s",
            "Secondary 290 indexed, 0 resumed, 290 cached, final refresh 0.310s",
        ):
            self.assertIn(line, result.stdout.splitlines())

    def test_records_misses_even_when_secondary_finishes_last(self):
        self.sample.update(source="live", tier="paid", setupMs=151000, validationMs=10000)
        self.sample["secondary"]["scanEndMs"] = 4200001
        result = self.report()
        self.assertEqual(result.returncode, 0, result.stderr)
        for line in (
            "Operator-reported live run. Free tier MISS (paid).",
            "Interactive setup 60.000s (<60s) MISS",
            "Cold indexing 4200.001s (<=4200s) MISS",
            "Cached validation 10.000s (<10s) MISS",
        ):
            self.assertIn(line, result.stdout.splitlines())

    def test_incomplete_or_impossible_observations_never_produce_passes(self):
        for changes in (
            {"source": "other"}, {"consentMs": 151000}, {"interruptionsMs": [-1]},
            {"primary": {}}, {"validationMs": True}, {"secondary": None}, {"validationMs": 800},
            {"primary": dict(self.sample["primary"], cachedMessages=0)},
        ):
            with self.subTest(changes=changes):
                result = self.report(**changes)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertIn("Invalid benchmark", result.stderr)
