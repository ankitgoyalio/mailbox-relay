import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor, TimeoutError
from contextlib import contextmanager
from pathlib import Path

from fake_gmail import MESSAGES_PATH, Response, fake_gmail, message
from relay_cli import PRIMARY_TOKEN, SECONDARY_TOKEN, fixture_configuration, run_relay, write_configuration
from test_history import HistoryMailbox, label


class RecoveryTests(unittest.TestCase):
    @contextmanager
    def relay_with_gap(self, mailbox=None):
        mailbox = mailbox or HistoryMailbox()
        mailbox.messages[SECONDARY_TOKEN]["s-existing"] = message(
            "s-existing", "<existing@example.test>", "UNREAD"
        )
        mailbox.searches["existing@example.test"] = [["s-existing"]]

        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (base_url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(base_url))

            def relay(*arguments):
                return run_relay(config, *arguments, cwd=folder)

            self.successful(relay, "poll")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "107",
                "history": [{"id": "107", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            self.successful(relay, "poll")
            mailbox.history[("107", None)] = Response(404, {})
            failed = relay("poll")
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("History gap", failed.stderr)

            mailbox.current_history_id = "200"
            mailbox.messages[PRIMARY_TOKEN]["p-existing"]["labelIds"] = []
            yield relay, mailbox, requests

        self.assertTrue(all(request.method == "GET" and not request.body for request in requests))

    def successful(self, relay, *arguments):
        result = relay(*arguments)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_recovery_report_shows_pending_retirement_and_mismatch_without_resuming(self):
        with self.relay_with_gap() as (relay, _, requests):
            before = self.successful(relay, "status")
            self.assertIn("Health: History gap", before)

            report = self.successful(relay, "recovery-report")
            self.assertIn("Checkpoint: 107", report)
            self.assertRegex(report, r"History gap detected: \d{4}-\d\d-\d\dT")
            self.assertIn("Pending updates to retire: 1", report)
            self.assertRegex(report, r"p-existing\tread\t\d{4}-\d\d-\d\dT")
            self.assertIn("Primary read, Secondary unread (1)\np-existing\ts-existing", report)

            requests.clear()
            paused = relay("poll")
            self.assertNotEqual(paused.returncode, 0)
            self.assertIn("History gap", paused.stderr)
            self.assertEqual(self.successful(relay, "status"), before)
            self.assertEqual(requests, [])

    def test_approved_recovery_retires_old_updates_and_only_queues_later_changes(self):
        with self.relay_with_gap() as (relay, mailbox, requests):
            before = self.successful(relay, "status")
            requests.clear()
            refused = relay("recover")
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("--approve", refused.stderr)
            self.assertEqual(self.successful(relay, "status"), before)
            self.assertEqual(requests, [])

            # This message arrived during the History gap and must enter the rebuilt index.
            mailbox.messages[PRIMARY_TOKEN]["p-during-gap"] = message(
                "p-during-gap", "<during-gap@example.test>", "UNREAD"
            )
            mailbox.primary_pages[0].append("p-during-gap")

            recovered = self.successful(relay, "recover", "--approve")
            self.assertIn("Retired Pending updates: 1", recovered)
            status = self.successful(relay, "status")
            self.assertIn("Health: Ready", status)
            self.assertIn("Checkpoint: 200", status)
            self.assertIn("Pending updates: 0", status)

            mailbox.history[("200", None)] = Response(200, {
                "historyId": "205",
                "history": [{"id": "205", "labelsRemoved": [label("p-during-gap", "UNREAD")]}],
            })
            status = self.successful(relay, "poll")
            self.assertIn("Checkpoint: 205", status)
            self.assertIn("Pending updates: 1", status)
            self.assertIn("p-during-gap\tread", status)
            self.assertNotIn("p-existing", status)

    def test_failed_inventory_leaves_the_gap_and_pending_updates_intact(self):
        class UnavailableInventory(HistoryMailbox):
            def respond(self, request):
                if self.current_history_id == "200" and request.path.startswith(MESSAGES_PATH + "?"):
                    return Response(503, {})
                return super().respond(request)

        with self.relay_with_gap(UnavailableInventory()) as (relay, mailbox, _):
            before = self.successful(relay, "status")
            failed = relay("recover", "--approve")
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("HTTP 503", failed.stderr)
            self.assertEqual(self.successful(relay, "status"), before)

            mailbox.current_history_id = "201"
            recovered = self.successful(relay, "recover", "--approve")
            self.assertIn("Fresh checkpoint: 201", recovered)
            self.assertIn("Retired Pending updates: 1", recovered)

    def test_poll_waits_for_recovery_then_uses_fresh_checkpoint(self):
        inventory_requested = threading.Event()
        release_inventory = threading.Event()

        class SlowInventory(HistoryMailbox):
            def respond(self, request):
                if self.current_history_id == "200" and request.path.startswith(MESSAGES_PATH + "?"):
                    inventory_requested.set()
                    release_inventory.wait(5)
                return super().respond(request)

        with self.relay_with_gap(SlowInventory()) as (relay, mailbox, _), ThreadPoolExecutor(2) as workers:
            mailbox.history[("200", None)] = Response(200, {"historyId": "205"})
            recovery = workers.submit(relay, "recover", "--approve")
            try:
                self.assertTrue(inventory_requested.wait(5), "recovery did not reach inventory")
                poll = workers.submit(relay, "poll")
                with self.assertRaises(TimeoutError):
                    poll.result(timeout=0.5)
                self.assertIn("Health: History gap", self.successful(relay, "status"))
            finally:
                release_inventory.set()

            recovered = recovery.result(timeout=5)
            self.assertEqual(recovered.returncode, 0, recovered.stderr)
            polled = poll.result(timeout=5)
            self.assertEqual(polled.returncode, 0, polled.stderr)
            self.assertIn("Checkpoint: 205", polled.stdout)
