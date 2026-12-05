import subprocess
import tempfile
import threading
import unittest
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from fake_gmail import MESSAGES_PATH, PROFILE_PATH, Mailboxes, Response, fake_gmail, message
from relay_cli import (
    PRIMARY_EMAIL,
    PRIMARY_TOKEN,
    fixture_configuration,
    relay_command,
    run_relay,
    write_configuration,
)


HISTORY_PATH = "/gmail/v1/users/me/history"


class HistoryMailbox(Mailboxes):
    def __init__(self):
        super().__init__(
            primary=[message("p-existing", "<existing@example.test>", "UNREAD")],
            secondary=[],
            primary_pages=[["p-existing"]],
            searches={},
        )
        self.current_history_id = "100"
        self.history = {}

    def respond(self, request):
        url = urlsplit(request.path)
        if request.method == "GET" and request.authorization == f"Bearer {PRIMARY_TOKEN}":
            if url.path == PROFILE_PATH:
                return Response(200, {"emailAddress": PRIMARY_EMAIL, "historyId": self.current_history_id})
            if url.path == HISTORY_PATH:
                query = parse_qs(url.query)
                start = query["startHistoryId"][0]
                token = query.get("pageToken", [None])[0]
                return self.history.get((start, token), Response(400, {}))
        return super().respond(request)


class HistoryTests(unittest.TestCase):
    @contextmanager
    def relay(self, mailbox):
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (base_url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(base_url))
            yield lambda command: run_relay(config, command, cwd=folder), requests
        self.assertTrue(all(request.method == "GET" and not request.body for request in requests))

    def successful(self, relay, command):
        result = relay(command)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_first_poll_records_checkpoint_before_inventory_without_queuing_snapshot(self):
        class ConcurrentDelivery(HistoryMailbox):
            def respond(self, request):
                if urlsplit(request.path).path == MESSAGES_PATH:
                    self.current_history_id = "104"
                    self.messages[PRIMARY_TOKEN]["p-delivered"] = message(
                        "p-delivered", "<delivered@example.test>", "UNREAD"
                    )
                    self.primary_pages = [["p-existing", "p-delivered"]]
                return super().respond(request)

        mailbox = ConcurrentDelivery()
        mailbox.history[("100", None)] = Response(200, {
            "historyId": "104",
            "history": [
                {
                    "id": "102",
                    "messagesAdded": [{"message": {"id": "p-delivered"}}],
                    "labelsAdded": [label("p-delivered", "UNREAD")],
                },
                {"id": "104", "labelsRemoved": [label("p-existing", "UNREAD")]},
            ],
        })
        with self.relay(mailbox) as (relay, requests):
            self.assertIn("Last successful run: none", self.successful(relay, "status"))
            self.assertEqual(requests, [])
            self.successful(relay, "poll")
            status = self.successful(relay, "status")
            self.assertIn("Checkpoint: 100", status)
            self.assertIn("Pending updates: 0", status)
            self.assertRegex(status, r"Last successful run: \d{4}-\d\d-\d\dT")
            paths = [urlsplit(request.path).path for request in requests]
            self.assertLess(paths.index(PROFILE_PATH), paths.index(MESSAGES_PATH))
            self.assertNotIn(HISTORY_PATH, paths)

            status = self.successful(relay, "poll")
            self.assertIn("Checkpoint: 104", status)
            self.assertIn("Pending updates: 1", status)
            self.assertIn("p-existing\tread", status)
            self.assertNotIn("p-delivered", status)

    def test_failed_page_preserves_progress_then_retry_queues_latest_typed_changes(self):
        mailbox = HistoryMailbox()
        mailbox.primary_pages = [["p-existing", "p-unread"]]
        primary = mailbox.messages[PRIMARY_TOKEN]
        primary["p-unread"] = message("p-unread", "<mark-unread@example.test>")
        with self.relay(mailbox) as (relay, requests):
            self.successful(relay, "poll")
            initial_status = self.successful(relay, "status")
            # These metadata snapshots conflict with the target states in history.
            primary["p-new"] = message("p-new", "<new@example.test>", "UNREAD")
            mailbox.current_history_id = "110"
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "109",
                "nextPageToken": "second",
                "history": [
                    {
                        "id": "101",
                        "messagesAdded": [{"message": {"id": "p-new"}}],
                        "labelsAdded": [label("p-new", "UNREAD"), label("p-unread", "UNREAD")],
                    },
                    {"id": "102", "labelsAdded": [label("p-existing", "UNREAD")]},
                ],
            })
            mailbox.history[("100", "second")] = Response(503, {})
            failed = relay("poll")
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("HTTP 503", failed.stderr)
            self.assertEqual(self.successful(relay, "status"), initial_status)

            mailbox.history[("100", "second")] = Response(200, {
                "historyId": "110",
                "history": [
                    {"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]},
                    {
                        "id": "109",
                        "messages": [{"id": "p-existing", "labelIds": ["UNREAD"]}],
                        "labelsAdded": [label("p-existing", "STARRED")],
                    },
                ],
            })
            self.successful(relay, "poll")
            status = self.successful(relay, "status")
            self.assertIn("Checkpoint: 110", status)
            self.assertIn("Pending updates: 2", status)
            self.assertIn("p-existing\tread", status)
            self.assertIn("p-unread\tunread", status)
            self.assertNotIn("p-new", status)

            mailbox.history[("110", None)] = Response(200, {
                "historyId": "114",
                "history": [
                    {"id": "111", "labelsRemoved": [label("p-new", "UNREAD")]},
                    {"id": "113", "labelsRemoved": [label("p-unread", "UNREAD")]},
                ],
            })
            self.successful(relay, "poll")
            status = self.successful(relay, "status")
            self.assertIn("Checkpoint: 114", status)
            self.assertIn("Pending updates: 3", status)
            self.assertIn("p-new\tread", status)
            self.assertIn("p-unread\tread", status)
            self.assertNotIn("p-unread\tunread", status)

        history_queries = [
            parse_qs(urlsplit(request.path).query)
            for request in requests
            if urlsplit(request.path).path == HISTORY_PATH
        ]
        self.assertEqual(
            [(query["startHistoryId"][0], query.get("pageToken", [None])[0]) for query in history_queries],
            [("100", None), ("100", "second"), ("100", None), ("100", "second"), ("110", None)],
        )


    def test_deletion_retires_pending_change_and_removes_message_from_index(self):
        mailbox = HistoryMailbox()
        with self.relay(mailbox) as (relay, _):
            self.successful(relay, "poll")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "104",
                "history": [{"id": "104", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            self.assertIn("Pending updates: 1", self.successful(relay, "poll"))
            del mailbox.messages[PRIMARY_TOKEN]["p-existing"]
            mailbox.history[("104", None)] = Response(200, {
                "historyId": "115",
                "history": [
                    {"id": "112", "messagesDeleted": [{"message": {"id": "p-existing"}}]},
                    {"id": "115", "labelsAdded": [label("p-existing", "UNREAD")]},
                ],
            })
            status = self.successful(relay, "poll")
            self.assertIn("Checkpoint: 115", status)
            self.assertIn("Pending updates: 0", status)
            self.assertNotIn("p-existing", status)

    def test_expired_checkpoint_latches_gap_with_pending_updates(self):
        mailbox = HistoryMailbox()
        with self.relay(mailbox) as (relay, requests):
            self.successful(relay, "poll")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "107",
                "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            self.successful(relay, "poll")
            before_gap = self.successful(relay, "status")
            mailbox.history[("107", None)] = Response(404, {})

            failed = relay("poll")
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("History gap", failed.stderr)
            status = self.successful(relay, "status")
            self.assertIn("Health: History gap", status)
            self.assertIn("Checkpoint: 107", status)
            self.assertIn("Pending updates: 1", status)
            self.assertIn("p-existing\tread", status)
            last_run = next(line for line in before_gap.splitlines() if line.startswith("Last successful run:"))
            self.assertIn(last_run, status)

            requests.clear()
            mailbox.history[("107", None)] = Response(200, {"historyId": "120"})
            still_paused = relay("poll")
            self.assertNotEqual(still_paused.returncode, 0)
            self.assertIn("History gap", still_paused.stderr)
            self.assertEqual(self.successful(relay, "status"), status)
            self.assertEqual(requests, [])


    def test_second_process_waits_and_replays_after_interrupted_poll(self):
        waiting_on_page = threading.Event()
        competing_request = threading.Event()
        release_first_response = threading.Event()

        class InterruptedMailbox(HistoryMailbox):
            def respond(self, request):
                url = urlsplit(request.path)
                if url.path == HISTORY_PATH:
                    token = parse_qs(url.query).get("pageToken")
                    if token is None and waiting_on_page.is_set():
                        competing_request.set()
                    if token == ["blocked"] and not waiting_on_page.is_set():
                        waiting_on_page.set()
                        release_first_response.wait(10)
                return super().respond(request)

        mailbox = InterruptedMailbox()
        mailbox.history[("100", None)] = Response(200, {
            "historyId": "108",
            "nextPageToken": "blocked",
            "history": [{"id": "102", "labelsRemoved": [label("p-existing", "UNREAD")]}],
        })
        mailbox.history[("100", "blocked")] = Response(200, {"historyId": "110"})
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (base_url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(base_url))
            relay = lambda command: run_relay(config, command, cwd=folder)
            self.successful(relay, "poll")
            initial_status = self.successful(relay, "status")

            command = relay_command(config, "poll")
            first = subprocess.Popen(command, cwd=folder, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            second = None
            try:
                self.assertTrue(waiting_on_page.wait(5), "first poll never reached the second history page")
                second = subprocess.Popen(command, cwd=folder, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                self.assertFalse(competing_request.wait(0.5), "the second process bypassed the active poll")
                self.assertEqual(self.successful(relay, "status"), initial_status)

                first.kill()
                first.wait(timeout=5)
                release_first_response.set()
                _, stderr = second.communicate(timeout=5)
                self.assertEqual(second.returncode, 0, stderr)
            finally:
                release_first_response.set()
                for process in (first, second):
                    if process is not None:
                        if process.poll() is None:
                            process.kill()
                        process.communicate(timeout=5)

            status = self.successful(relay, "status")
            self.assertIn("Checkpoint: 110", status)
            self.assertIn("Pending updates: 1", status)
            self.assertIn("p-existing\tread", status)
            self.assertTrue(competing_request.is_set())
            self.assertTrue(all(request.method == "GET" and not request.body for request in requests))

    def test_state_path_rejects_account_or_environment_changes(self):
        mailbox = HistoryMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (base_url, requests):
            config_path = Path(folder) / "relay.json"
            config = fixture_configuration(base_url)
            config["statePath"] = "shared.sqlite3"
            write_configuration(config_path, config)
            relay = lambda command: run_relay(config_path, command, cwd=folder)
            self.successful(relay, "poll")
            self.assertTrue((Path(folder) / "shared.sqlite3").is_file())
            requests.clear()

            for overrides in (
                {"secondaryEmail": "different@example.test"},
                {"fixture": None},
                {"fixture": {**config["fixture"], "baseURL": "http://127.0.0.1:1"}},
            ):
                with self.subTest(overrides=overrides):
                    write_configuration(config_path, {**config, **overrides})
                    for command in ("status", "poll"):
                        result = relay(command)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("different mailbox pair or Gmail environment", result.stderr)
                    self.assertEqual(requests, [])


def label(message_id, *labels):
    return {"message": {"id": message_id}, "labelIds": list(labels)}
