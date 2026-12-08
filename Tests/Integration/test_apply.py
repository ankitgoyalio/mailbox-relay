import json
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from fake_gmail import MESSAGES_PATH, PROFILE_PATH, Response, fake_gmail, message
from relay_cli import (
    PRIMARY_TOKEN,
    SECONDARY_TOKEN,
    fixture_configuration,
    relay_command,
    run_relay,
    write_configuration,
)
from test_history import HISTORY_PATH, HistoryMailbox, label


class ApplyMailbox(HistoryMailbox):
    def __init__(self):
        super().__init__()
        primary = self.messages[PRIMARY_TOKEN]
        primary["p-unread"] = message("p-unread", "<unread@example.test>")
        self.primary_pages = [["p-existing", "p-unread"]]
        secondary = self.messages[SECONDARY_TOKEN]
        for item in (
            message("s-read", "<existing@example.test>", "UNREAD", "STARRED"),
            message("s-unread", "<unread@example.test>"),
            message("s-other", "<independent@example.test>", "UNREAD"),
        ):
            secondary[item["id"]] = {**item, "threadId": "shared-thread"}
        self.searches = {"existing@example.test": [["s-read"]], "unread@example.test": [["s-unread"]]}

    def respond(self, request):
        if request.method == "POST":
            path = urlsplit(request.path).path
            if request.authorization != f"Bearer {SECONDARY_TOKEN}" or not path.endswith("/modify"):
                return Response(403, {})
            message_id = path.removesuffix("/modify").removeprefix(MESSAGES_PATH + "/")
            item = self.messages[SECONDARY_TOKEN].get(message_id)
            if item is None:
                return Response(404, {})
            body = json.loads(request.body)
            labels = set(item["labelIds"])
            labels.update(body.get("addLabelIds", []))
            labels.difference_update(body.get("removeLabelIds", []))
            item["labelIds"] = sorted(labels)
            return Response(200, {"id": message_id})
        response = super().respond(request)
        if urlsplit(request.path).path == HISTORY_PATH and response.status == 200:
            self.current_history_id = str(max(int(self.current_history_id), int(response.body["historyId"])))
        return response


class ApplyTests(unittest.TestCase):
    def successful(self, config, command):
        result = run_relay(config, command)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_applies_latest_changes_to_individual_secondary_messages(self):
        mailbox = ApplyMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
            self.assertIn("Pending updates: 0", self.successful(config, "apply"))
            self.assertFalse(any(request.method == "POST" for request in requests))

            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [
                    {"id": "101", "labelsAdded": [label("p-existing", "UNREAD")]},
                    {"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")],
                     "labelsAdded": [label("p-unread", "UNREAD")]},
                ],
            })
            self.assertIn("Pending updates: 0", self.successful(config, "apply"))
            self.assertIn("Checkpoint: 105", self.successful(config, "status"))
            writes = [request for request in requests if request.method != "GET"]
            self.assertEqual(
                [(request.method, urlsplit(request.path).path, request.authorization, json.loads(request.body))
                 for request in writes],
                [
                    ("POST", f"{MESSAGES_PATH}/s-read/modify", f"Bearer {SECONDARY_TOKEN}",
                     {"removeLabelIds": ["UNREAD"]}),
                    ("POST", f"{MESSAGES_PATH}/s-unread/modify", f"Bearer {SECONDARY_TOKEN}",
                     {"addLabelIds": ["UNREAD"]}),
                ],
            )
            self.assertEqual(mailbox.messages[SECONDARY_TOKEN]["s-read"]["labelIds"], ["STARRED"])
            self.assertEqual(mailbox.messages[SECONDARY_TOKEN]["s-other"]["labelIds"], ["UNREAD"])

            mailbox.messages[SECONDARY_TOKEN]["s-read"]["labelIds"].append("UNREAD")
            mailbox.history[("105", None)] = Response(200, {"historyId": "105"})
            requests.clear()
            self.successful(config, "apply")
            self.assertTrue(all(request.method == "GET" for request in requests))
            self.assertIn("UNREAD", mailbox.messages[SECONDARY_TOKEN]["s-read"]["labelIds"])

    def test_retries_empty_search_for_an_hour_and_later_change_reopens_lookup(self):
        class DelayedMailbox(ApplyMailbox):
            search_failure = False

            def respond(self, request):
                url = urlsplit(request.path)
                if url.path != MESSAGES_PATH or request.authorization != f"Bearer {SECONDARY_TOKEN}":
                    return super().respond(request)
                if self.search_failure:
                    return Response(503, {})
                response = super().respond(request)
                if response.body == {"messages": []}:
                    # A real Gmail response can be empty when the field mask
                    # omits the only returned field on a zero-match page.
                    if "resultSizeEstimate" in parse_qs(url.query).get("fields", [""])[0].split(","):
                        return Response(200, {"resultSizeEstimate": 0})
                    return Response(204, {})
                return response

        mailbox = DelayedMailbox()
        mailbox.searches.clear()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            configuration = fixture_configuration(url)
            config = Path(folder) / "relay.json"

            def at(timestamp):
                configuration["fixture"]["now"] = timestamp
                write_configuration(config, configuration)

            at("2026-06-01T12:00:00Z")
            self.successful(config, "apply")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            mailbox.history[("105", None)] = Response(200, {"historyId": "105"})
            status = self.successful(config, "apply")
            self.assertIn("Pending updates: 1", status)
            self.assertIn("Unmatched updates: 0", status)

            at("2026-06-01T12:59:59Z")
            self.assertIn("Pending updates: 1", self.successful(config, "apply"))
            at("2026-06-01T13:00:00Z")
            mailbox.search_failure = True
            failed = run_relay(config, "apply")
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("HTTP 503", failed.stderr)
            status = self.successful(config, "status")
            self.assertIn("Pending updates: 1", status)
            self.assertIn("Unmatched updates: 0", status)

            mailbox.search_failure = False
            mailbox.searches["existing@example.test"] = [["s-read"]]
            self.successful(config, "apply")
            status = self.successful(config, "status")
            self.assertIn("Pending updates: 0", status)
            self.assertIn("Unmatched updates: 1", status)
            self.assertTrue(all(request.method == "GET" for request in requests))

            mailbox.searches.clear()
            at("2026-06-01T13:05:00Z")
            mailbox.history[("105", None)] = Response(200, {
                "historyId": "110",
                "history": [{"id": "110", "labelsAdded": [label("p-existing", "UNREAD")]}],
            })
            mailbox.history[("110", None)] = Response(200, {"historyId": "110"})
            self.assertIn("Pending updates: 1", self.successful(config, "apply"))
            mailbox.searches["existing@example.test"] = [["s-read"]]
            at("2026-06-01T13:10:00Z")
            self.assertIn("Pending updates: 0", self.successful(config, "apply"))
            self.assertEqual([json.loads(request.body) for request in requests if request.method == "POST"],
                             [{"addLabelIds": ["UNREAD"]}])

    def test_transient_lookup_failure_does_not_mark_a_counterpart_missing(self):
        mailbox = ApplyMailbox()
        search_failure = True

        def respond(request):
            if (search_failure and urlsplit(request.path).path == MESSAGES_PATH
                    and request.authorization == f"Bearer {SECONDARY_TOKEN}"):
                return Response(503, {})
            return mailbox.respond(request)

        with tempfile.TemporaryDirectory() as folder, fake_gmail(respond) as (url, requests):
            configuration = fixture_configuration(url)
            configuration["fixture"]["now"] = "2026-06-01T12:00:00Z"
            config = write_configuration(Path(folder) / "relay.json", configuration)
            self.successful(config, "apply")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            self.assertIn("HTTP 503", run_relay(config, "apply").stderr)
            self.assertIn("Pending updates: 1", self.successful(config, "status"))

            search_failure = False
            mailbox.history[("105", None)] = Response(200, {"historyId": "105"})
            configuration["fixture"]["now"] = "2026-06-01T13:05:00Z"
            write_configuration(config, configuration)
            status = self.successful(config, "apply")
            self.assertIn("Pending updates: 0", status)
            self.assertIn("Unmatched updates: 0", status)
            self.assertEqual([json.loads(request.body) for request in requests if request.method == "POST"],
                             [{"removeLabelIds": ["UNREAD"]}])

    def test_retries_same_label_state_after_unusable_success_response(self):
        class InterruptedMailbox(ApplyMailbox):
            interrupt = True

            def respond(self, request):
                response = super().respond(request)
                if request.method == "POST" and self.interrupt:
                    self.interrupt = False
                    # Gmail accepted the change, but the relay cannot confirm the response.
                    return Response(200, {})
                return response

        mailbox = InterruptedMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            configuration = fixture_configuration(url)
            configuration["fixture"]["now"] = "2026-06-01T12:00:00Z"
            config = write_configuration(Path(folder) / "relay.json", configuration)
            initial = self.successful(config, "apply")
            last_success = next(line for line in initial.splitlines() if line.startswith("Last successful run:"))
            configuration["fixture"]["now"] = "2026-06-01T12:05:00Z"
            write_configuration(config, configuration)
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{
                    "id": "105",
                    "labelsRemoved": [label("p-existing", "UNREAD")],
                    "labelsAdded": [label("p-unread", "UNREAD")],
                }],
            })
            mailbox.history[("105", None)] = Response(200, {"historyId": "105"})

            failed = run_relay(config, "apply")
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("Invalid Gmail response", failed.stderr)
            status = self.successful(config, "status")
            self.assertIn("Checkpoint: 105", status)
            self.assertIn("Pending updates: 1", status)
            self.assertIn(last_success, status)
            self.assertEqual(mailbox.messages[SECONDARY_TOKEN]["s-read"]["labelIds"], ["STARRED"])

            status = self.successful(config, "apply")
            self.assertIn("Pending updates: 0", status)
            self.assertNotIn(last_success, status)
            self.assertEqual(
                [json.loads(request.body) for request in requests if request.method == "POST"],
                [{"removeLabelIds": ["UNREAD"]}, {"addLabelIds": ["UNREAD"]}, {"removeLabelIds": ["UNREAD"]}],
            )
            self.assertEqual(mailbox.messages[SECONDARY_TOKEN]["s-read"]["labelIds"], ["STARRED"])

    def test_skips_unusable_and_nonunique_pairs_including_spam_and_trash(self):
        mailbox = ApplyMailbox()
        primary = mailbox.messages[PRIMARY_TOKEN]
        for item in (
            message("p-duplicate", "<existing@example.test>", "TRASH"),
            message("p-unusable", "not-a-message-id"),
            message("p-spam", "<spam@example.test>", "SPAM"),
            message("p-trash-pair", "<trash-pair@example.test>"),
        ):
            primary[item["id"]] = item
        mailbox.primary_pages = [list(primary)]
        secondary = mailbox.messages[SECONDARY_TOKEN]
        secondary["s-duplicate"] = message("s-duplicate", "<unread@example.test>", "SPAM")
        secondary["s-trash"] = message("s-trash", "<trash-pair@example.test>", "TRASH")
        mailbox.searches["unread@example.test"].append(["s-duplicate"])
        mailbox.searches["trash-pair@example.test"] = [["s-trash"]]

        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
            self.successful(config, "poll")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{
                    "id": "105",
                    "labelsRemoved": [
                        label(item, "UNREAD")
                        for item in ("p-existing", "p-unread", "p-unusable", "p-spam", "p-trash-pair")
                    ],
                }],
            })
            self.successful(config, "apply")
            status = self.successful(config, "status")
            self.assertIn("Pending updates: 0", status)
            self.assertIn("Skipped updates: 5", status)
            self.assertIn("Unmatched updates: 0", status)
            self.assertTrue(all(request.method == "GET" for request in requests))

    def test_history_gap_preserves_already_queued_updates(self):
        mailbox = ApplyMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
            self.successful(config, "poll")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            self.assertIn("Pending updates: 1", self.successful(config, "poll"))
            mailbox.history[("105", None)] = Response(404, {})

            failed = run_relay(config, "apply")
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("History gap", failed.stderr)
            status = self.successful(config, "status")
            self.assertIn("Health: History gap", status)
            self.assertIn("Pending updates: 1", status)
            self.assertIn("p-existing\tread", status)
            self.assertTrue(all(request.method == "GET" for request in requests))

            requests.clear()
            mailbox.history[("105", None)] = Response(200, {"historyId": "105"})
            self.assertNotEqual(run_relay(config, "apply").returncode, 0)
            self.assertEqual(self.successful(config, "status"), status)
            self.assertEqual(requests, [])

    def test_apply_lock_covers_secondary_modify(self):
        modifying = threading.Event()
        release = threading.Event()
        competing_profile = threading.Event()

        class BlockingMailbox(ApplyMailbox):
            def respond(self, request):
                if request.method == "POST":
                    modifying.set()
                    release.wait(10)
                elif urlsplit(request.path).path == PROFILE_PATH and modifying.is_set():
                    competing_profile.set()
                return super().respond(request)

        mailbox = BlockingMailbox()
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailbox.respond) as (url, requests):
            config = write_configuration(Path(folder) / "relay.json", fixture_configuration(url))
            self.successful(config, "poll")
            mailbox.history[("100", None)] = Response(200, {
                "historyId": "105",
                "history": [{"id": "105", "labelsRemoved": [label("p-existing", "UNREAD")]}],
            })
            mailbox.history[("105", None)] = Response(200, {"historyId": "105"})

            command = relay_command(config, "apply")
            with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as first:
                try:
                    self.assertTrue(modifying.wait(5), "first apply never reached modify")
                    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as second:
                        try:
                            self.assertFalse(competing_profile.wait(0.5), "second apply bypassed the active lock")
                            self.assertIn("Pending updates: 1", self.successful(config, "status"))
                            release.set()
                            _, stderr = second.communicate(timeout=5)
                            self.assertEqual(second.returncode, 0, stderr)
                        finally:
                            if second.poll() is None:
                                second.kill()
                finally:
                    release.set()
                    try:
                        _, stderr = first.communicate(timeout=5)
                    except subprocess.TimeoutExpired:
                        first.kill()
                        raise
                    self.assertEqual(first.returncode, 0, stderr)

            self.assertTrue(competing_profile.is_set())
            self.assertEqual(sum(request.method == "POST" for request in requests), 1)
            self.assertIn("Pending updates: 0", self.successful(config, "status"))

    def test_apply_requires_a_loopback_fixture(self):
        with tempfile.TemporaryDirectory() as folder:
            configuration = fixture_configuration("https://gmail.googleapis.com")
            config = write_configuration(Path(folder) / "relay.json", configuration)
            result = run_relay(config, "apply")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("loopback", result.stderr)

            del configuration["fixture"]
            write_configuration(config, configuration)
            result = run_relay(config, "apply")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("loopback", result.stderr)
            self.assertEqual([file.name for file in Path(folder).iterdir()], ["relay.json"])
