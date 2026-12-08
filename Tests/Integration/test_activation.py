import json
import tempfile
import unittest
from pathlib import Path
from urllib.parse import urlsplit

from fake_gmail import MESSAGES_PATH, Response, fake_gmail, message
from relay_cli import PRIMARY_TOKEN, SECONDARY_TOKEN, fixture_configuration, run_relay, write_configuration
from test_apply import ApplyMailbox
from test_history import label


class ActivationMailbox(ApplyMailbox):
    def __init__(self):
        super().__init__()
        self.messages[PRIMARY_TOKEN]["p-existing"]["labelIds"] = []
        self.inventory_available = True
        for case in ("forwarded", "directWithoutFilter", "directWithFilter"):
            identity = f"<{case}@example.test>"
            primary_id, secondary_id = f"p-{case}", f"s-{case}"
            self.messages[PRIMARY_TOKEN][primary_id] = message(primary_id, identity)
            self.messages[SECONDARY_TOKEN][secondary_id] = message(secondary_id, identity)
            self.primary_pages[0].append(primary_id)
            self.searches[f"{case}@example.test"] = [[secondary_id]]
        self.secondary_pages = [list(self.messages[SECONDARY_TOKEN])]
        self.history[("90", None)] = Response(200, {
            "historyId": "100",
            "history": [
                {"id": "91", "labelsRemoved": [label("p-forwarded", "UNREAD")]},
                {"id": "95", "labelsAdded": [label("p-forwarded", "UNREAD")]},
            ],
        })

    def respond(self, request):
        if (not self.inventory_available and urlsplit(request.path).path == MESSAGES_PATH
                and request.authorization == f"Bearer {PRIMARY_TOKEN}"):
            return Response(503, {})
        return super().respond(request)


class ActivationTests(unittest.TestCase):
    def run_successfully(self, config, *arguments):
        result = run_relay(config, *arguments)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def mailbox_evidence(self, config):
        plan = config.with_name("plan.json")
        plan.write_text(json.dumps({
            "startHistoryId": "90",
            "samples": {
                case: {"primaryMessageID": f"<{case}@example.test>",
                       "secondaryMessageID": f"<{case}@example.test>"}
                for case in ("forwarded", "directWithoutFilter", "directWithFilter")
            },
        }))
        evidence = config.with_name("mailboxes.json")
        evidence.write_text(self.run_successfully(config, "validate-mailboxes", plan))
        self.assertEqual(json.loads(evidence.read_text())["preview"]["primaryReadSecondaryUnread"], 1)
        return evidence

    def test_sync_starts_at_activation_and_never_applies_the_old_queue_or_mismatches(self):
        mailbox = ActivationMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
            evidence = self.mailbox_evidence(config)
            self.run_successfully(config, "poll")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            self.assertIn("Pending updates: 1", self.run_successfully(config, "poll"))
            self.assertIn("Activation: inactive", self.run_successfully(config, "sync"))
            self.assertNotEqual(run_relay(config, "activate", "--approve").returncode, 0)
            self.assertNotEqual(run_relay(config, "activate", "--fixture-evidence", evidence).returncode, 0)

            mailbox.current_history_id = "110"
            before = self.run_successfully(config, "status")
            mailbox.inventory_available = False
            rejected = run_relay(config, "activate", "--approve", "--fixture-evidence", evidence)
            self.assertIn("HTTP 503", rejected.stderr)
            self.assertEqual(self.run_successfully(config, "status"), before)
            mailbox.inventory_available = True
            self.run_successfully(config, "activate", "--approve", "--fixture-evidence", evidence)
            status = self.run_successfully(config, "status")
            self.assertIn("Activation: active", status)
            self.assertIn("Checkpoint: 110", status)
            self.assertIn("Pending updates: 0", status)
            mailbox.history[("110", None)] = Response(200, {"historyId": "110"})
            self.run_successfully(config, "sync")
            self.assertTrue(all(request.method == "GET" for request in requests))

            mailbox.history[("110", None)] = Response(200, {
                "historyId": "115",
                "history": [{"id": "115", "labelsAdded": [label("p-unread", "UNREAD")]}],
            })
            mailbox.current_history_id = "115"
            self.assertIn("Checkpoint: 110", self.run_successfully(
                config, "activate", "--approve", "--fixture-evidence", evidence
            ))
            self.run_successfully(config, "sync")
            writes = [request for request in requests if request.method == "POST"]
            self.assertEqual([
                (urlsplit(request.path).path, request.authorization, json.loads(request.body)) for request in writes
            ], [(f"{MESSAGES_PATH}/s-unread/modify", f"Bearer {SECONDARY_TOKEN}", {"addLabelIds": ["UNREAD"]})])

    def test_live_activation_rejects_the_fixture_evidence_option_before_loading_credentials(self):
        mailbox = ActivationMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            configuration = fixture_configuration(url)
            config = write_configuration(Path(folder) / "relay.json", configuration)
            evidence = self.mailbox_evidence(config)
            del configuration["fixture"]
            write_configuration(config, configuration)
            requests.clear()

            rejected = run_relay(config, "activate", "--approve", "--fixture-evidence", evidence)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn("Fixture evidence cannot authorize live activation", rejected.stderr)
            self.assertEqual(requests, [])
            self.assertFalse(config.with_suffix(".json.sqlite3").exists())

    def test_successful_fixture_evidence_is_bound_to_its_gmail_origin(self):
        mailbox = ActivationMailbox()
        with (tempfile.TemporaryDirectory() as folder,
              fake_gmail(mailbox.respond) as (validated_url, _),
              fake_gmail(mailbox.respond) as (other_url, other_requests)):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(validated_url))
            evidence = self.mailbox_evidence(config)
            write_configuration(config, fixture_configuration(other_url))

            rejected = run_relay(config, "activate", "--approve", "--fixture-evidence", evidence)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn("successful validation for this Gmail fixture and mailbox pair", rejected.stderr)
            self.assertEqual(other_requests, [])
            self.assertFalse(config.with_suffix(".json.sqlite3").exists())

    def test_scheduled_failure_survives_status_until_the_next_success(self):
        mailbox = ActivationMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, _):
            configuration = fixture_configuration(url)
            configuration["fixture"]["now"] = "2026-06-01T12:00:00Z"
            config = write_configuration(Path(folder) / "relay.json", configuration)
            evidence = self.mailbox_evidence(config)
            self.run_successfully(config, "activate", "--approve", "--fixture-evidence", evidence)
            mailbox.history[("100", None)] = Response(200, {"historyId": "100"})
            self.assertIn("Last successful run: 2026-06-01T12:00:00", self.run_successfully(config, "sync"))

            configuration["fixture"]["now"] = "2026-06-01T12:05:00Z"
            write_configuration(config, configuration)
            mailbox.history[("100", None)] = Response(503, {"error": "private mailbox details"})
            self.assertNotEqual(run_relay(config, "sync").returncode, 0)
            status = self.run_successfully(config, "status")
            self.assertIn("Health: Failed", status)
            self.assertIn("Scheduled sync failure: Primary mailbox Gmail request returned HTTP 503.", status)
            self.assertIn("Last successful run: 2026-06-01T12:00:00", status)
            self.assertNotIn("private mailbox details", status)

            mailbox.history[("100", None)] = Response(200, {"historyId": "100"})
            status = self.run_successfully(config, "sync")
            self.assertIn("Health: Ready", status)
            self.assertIn("Last successful run: 2026-06-01T12:05:00", status)
            self.assertNotIn("Scheduled sync failure:", self.run_successfully(config, "status"))

    def test_scheduled_sync_defers_intent_when_primary_changes_during_pair_lookup(self):
        class ConcurrentChange(ActivationMailbox):
            change = None

            def respond(self, request):
                if (self.change and urlsplit(request.path).path == MESSAGES_PATH
                        and request.authorization == f"Bearer {SECONDARY_TOKEN}"):
                    change, self.change = self.change, None
                    self.current_history_id = "110"
                    record = {"id": "110"}
                    if change == "duplicate":
                        self.messages[PRIMARY_TOKEN]["p-duplicate"] = message(
                            "p-duplicate", "<existing@example.test>", "TRASH"
                        )
                        record["messagesAdded"] = [{"message": {"id": "p-duplicate"}}]
                    else:
                        record["labelsAdded"] = [label("p-existing", "UNREAD")]
                    self.history[("105", None)] = Response(200, {"historyId": "110", "history": [record]})
                return super().respond(request)

        for change in ("duplicate", "superseding"):
            with self.subTest(change=change):
                mailbox = ConcurrentChange()
                with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
                    config = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
                    evidence = self.mailbox_evidence(config)
                    self.run_successfully(config, "activate", "--approve", "--fixture-evidence", evidence)
                    mailbox.history[("100", None)] = Response(200, {
                        "historyId": "105",
                        "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
                    })
                    mailbox.change = change
                    deferred = run_relay(config, "sync")
                    self.assertNotEqual(deferred.returncode, 0)
                    self.assertIn("Primary mailbox history advanced", deferred.stderr)
                    status = self.run_successfully(config, "status")
                    self.assertIn("Scheduled sync failure: Primary mailbox history advanced", status)
                    self.assertIn("Checkpoint: 105", status)
                    self.assertIn("Pending updates: 1", status)
                    self.assertIn("Last successful run: none", status)
                    self.assertTrue(all(request.method == "GET" for request in requests))

                    status = self.run_successfully(config, "sync")
                    self.assertIn("Checkpoint: 110", status)
                    self.assertIn("Pending updates: 0", status)
                    self.assertIn("Health: Ready", status)
                    writes = [json.loads(request.body) for request in requests if request.method == "POST"]
                    if change == "duplicate":
                        self.assertIn("Skipped updates: 1", status)
                        self.assertEqual(writes, [])
                    else:
                        self.assertEqual(writes, [{"addLabelIds": ["UNREAD"]}])

    def test_scheduled_sync_waits_for_approved_gap_recovery(self):
        mailbox = ActivationMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
            evidence = self.mailbox_evidence(config)
            self.assertIn("Activation: inactive", self.run_successfully(config, "sync"))
            self.assertFalse(config.with_suffix(".json.sqlite3").exists())
            activation = ("activate", "--approve", "--fixture-evidence", evidence)
            self.run_successfully(config, *activation)

            mailbox.searches.pop("existing@example.test")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            self.assertIn("Pending updates: 1", self.run_successfully(config, "sync"))
            mailbox.history[("105", None)] = Response(503, {})
            self.assertNotEqual(run_relay(config, "sync").returncode, 0)
            self.assertIn("Health: Failed", self.run_successfully(config, "status"))
            mailbox.history[("105", None)] = Response(404, {})
            self.assertIn("History gap", run_relay(config, "sync").stderr)
            status = self.run_successfully(config, "status")
            self.assertIn("Health: History gap", status)
            self.assertIn("Scheduled sync failure: Primary mailbox Gmail request returned HTTP 503.", status)

            mailbox.searches["existing@example.test"] = [["s-read"]]
            mailbox.history[("105", None)] = Response(200, {"historyId": "120"})
            mailbox.current_history_id = "120"
            self.assertIn("Health: History gap", self.run_successfully(config, "sync"))
            self.assertNotEqual(run_relay(config, *activation).returncode, 0)
            self.assertIn("Pending updates to retire: 1", self.run_successfully(config, "recovery-report"))
            self.assertNotEqual(run_relay(config, "recover").returncode, 0)
            self.assertIn("Retired Pending updates: 1", self.run_successfully(config, "recover", "--approve"))
            mailbox.history[("120", None)] = Response(200, {
                "historyId": "124",
                "history": [{"id": "124", "labelsAdded": [label("p-unread", "UNREAD")]}],
            })
            self.assertTrue(all(request.method == "GET" for request in requests))
            status = self.run_successfully(config, "sync")
            self.assertIn("Activation: active", status)
            self.assertIn("Checkpoint: 124", status)
            self.assertIn("Pending updates: 0", status)
            self.assertNotIn("Scheduled sync failure:", status)
            self.assertEqual([urlsplit(request.path).path for request in requests if request.method == "POST"],
                             [f"{MESSAGES_PATH}/s-unread/modify"])
