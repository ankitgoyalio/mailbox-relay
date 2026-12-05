import json
import sys
import tempfile
import unittest
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from fake_gmail import Mailboxes, Response, fake_gmail, message
from relay_cli import fixture_configuration, run_relay, write_configuration


class ReadOnlyValidationTests(unittest.TestCase):
    def validate(self, history, *, ambiguous=False, third_match="<direct-with-filter@example.test>"):
        cases = ("forwarded", "directWithoutFilter", "directWithFilter")
        primary = [
            message(f"primary-{case}", f"<{identity}@example.test>", "UNREAD")
            for case, identity in zip(cases, ("forwarded", "direct", "direct-with-filter"))
        ]
        secondary = [
            message("secondary-forwarded", "<forwarded@example.test>"),
            message("secondary-directWithoutFilter", "<direct@example.test>", "UNREAD"),
            message("secondary-directWithFilter", third_match),
        ]

        searches = {
            "forwarded@example.test": [["secondary-forwarded"]],
            "direct@example.test": [["secondary-directWithoutFilter"]],
            "direct-with-filter@example.test": [["secondary-directWithFilter"]],
        }
        if ambiguous:
            secondary.append(message("secondary-duplicate", "<direct@example.test>", "TRASH"))
            searches["direct@example.test"].append(["secondary-duplicate"])

        class ValidationMailboxes(Mailboxes):
            def respond(self, request):
                url = urlsplit(request.path)
                if request.method == "GET" and url.path.endswith("/history"):
                    self_test.assertEqual(parse_qs(url.query)["startHistoryId"], ["100"])
                    return Response(200, {"history": history, "historyId": "108"})
                return super().respond(request)

        self_test = self
        mailboxes = ValidationMailboxes(primary, secondary, [[item["id"] for item in primary]], searches)
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailboxes.respond) as (base_url, requests):
            path = write_configuration(Path(folder) / "relay.json", fixture_configuration(base_url))
            samples = Path(folder) / "samples.json"
            samples.write_text(json.dumps({
                "startHistoryId": "100",
                "samples": {
                    case: {"primaryMessageID": f"<{identity}@example.test>",
                           "secondaryMessageID": f"<{identity}@example.test>"}
                    for case, identity in zip(cases, ("forwarded", "direct", "direct-with-filter"))
                },
            }))
            result = run_relay(path, "validate-mailboxes", samples)
            self.assertEqual(sorted(file.name for file in Path(folder).iterdir()), ["relay.json", "samples.json"])
        self.assertTrue(all(request.method == "GET" and not request.body for request in requests))
        return result

    @staticmethod
    def event(record, kind):
        return {
            "id": str(record),
            kind: [{"message": {"id": "primary-forwarded"}, "labelIds": ["UNREAD"]}],
        }

    def test_reports_redacted_counts_and_both_history_transitions(self):
        result = self.validate([self.event(101, "labelsRemoved"), self.event(108, "labelsAdded")])

        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["environment"], "fixture")
        self.assertTrue(report["passed"])
        self.assertEqual(report["forwardedTransitions"], ["read", "unread"])
        self.assertEqual(report["preview"]["primaryUnreadSecondaryRead"], 2)
        self.assertTrue(all(
            sample["primaryMatches"] == sample["secondaryMatches"] == 1 and sample["paired"]
            for sample in report["samples"].values()
        ))
        for secret in ("example.test", "primary-forwarded", "secondary-forwarded", "fixture-token"):
            self.assertNotIn(secret, result.stdout + result.stderr)

    def test_does_not_pass_ambiguous_delivery_or_treat_initial_labels_as_a_transition(self):
        delivery = self.event(101, "labelsRemoved")
        delivery["messagesAdded"] = [{"message": {"id": "primary-forwarded"}}]
        result = self.validate([delivery, self.event(108, "labelsAdded")], ambiguous=True)

        self.assertNotEqual(result.returncode, 0)
        report = json.loads(result.stdout)
        self.assertFalse(report["passed"])
        self.assertEqual(report["samples"]["directWithoutFilter"], {
            "outcome": "ambiguous", "paired": False, "primaryMatches": 1, "secondaryMatches": 2,
        })
        self.assertEqual(report["forwardedTransitions"], ["unread"])
        self.assertTrue(report["forwardedExampleChangedMembership"])

    def test_rejects_a_gmail_search_result_with_a_different_header(self):
        result = self.validate(
            [self.event(101, "labelsRemoved"), self.event(108, "labelsAdded")],
            third_match="<Direct-with-filter@example.test>",
        )

        self.assertNotEqual(result.returncode, 0)
        match = json.loads(result.stdout)["samples"]["directWithFilter"]
        self.assertEqual(match["outcome"], "noExactSecondaryMatch")
        self.assertEqual(match["secondaryMatches"], 0)

    def test_deployment_verification_rejects_fixtures_without_network_requests(self):
        with tempfile.TemporaryDirectory() as folder, fake_gmail(lambda _: Response(500, {})) as (url, requests):
            path = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
            result = run_relay(path, "verify-deployment")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires live Gmail configuration", result.stderr)
        self.assertEqual(requests, [])

    @unittest.skipUnless(sys.platform == "darwin", "macOS service identity check")
    def test_live_poll_checks_the_installed_identity_before_creating_state(self):
        with tempfile.TemporaryDirectory() as folder:
            configuration = fixture_configuration("http://127.0.0.1:8080")
            del configuration["fixture"]
            path = write_configuration(Path(folder) / "relay.json", configuration)

            result = run_relay(path, "poll")

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("System Keychain lookup was not attempted", result.stderr)
            self.assertEqual([file.name for file in Path(folder).iterdir()], ["relay.json"])

    @unittest.skipUnless(sys.platform == "darwin", "macOS service identity check")
    def test_rejects_live_credentials_before_keychain_lookup_for_a_non_service_user(self):
        with tempfile.TemporaryDirectory() as folder:
            configuration = fixture_configuration("http://127.0.0.1:8080")
            del configuration["fixture"]
            path = write_configuration(Path(folder) / "relay.json", configuration)
            result = run_relay(path, "verify-auth")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("System Keychain lookup was not attempted", result.stderr)
