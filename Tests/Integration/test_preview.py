import tempfile
import unittest
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from fake_gmail import MESSAGES_PATH, Mailboxes, Response, fake_gmail, message
from relay_cli import (
    SECONDARY_TOKEN,
    fixture_configuration,
    run_relay,
    write_configuration,
)


class PreviewTests(unittest.TestCase):
    def preview(self, mailboxes):
        with tempfile.TemporaryDirectory() as folder, fake_gmail(mailboxes.respond) as (base_url, requests):
            path = write_configuration(Path(folder) / "relay.json", fixture_configuration(base_url))
            result = run_relay(path, "preview", cwd=folder)
            self.assertEqual([file.name for file in Path(folder).iterdir()], ["relay.json"])
        self.assertTrue(all(request.method == "GET" and not request.body for request in requests))
        return result, requests

    def test_reports_both_read_status_mismatch_directions_including_archived_messages(self):
        mailboxes = Mailboxes(
            primary=[
                message("p-read", "<read+1=test@example.test>"),
                message("p-unread", "<unread@example.test>", "UNREAD", "INBOX"),
                message("p-agree", "<agree@example.test>", "UNREAD"),
            ],
            secondary=[
                message("s-unread", "<read+1=test@example.test>", "UNREAD", header_name="message-id"),
                message("s-read", "<unread@example.test>"),
                message("s-agree", "<agree@example.test>", "UNREAD"),
            ],
            primary_pages=[["p-read", "p-unread", "p-agree"]],
            searches={
                "unread@example.test": [["s-read"]],
                "agree@example.test": [["s-agree"]],
            },
            secondary_pages=[["s-unread", "s-read", "s-agree"]],
        )

        result, _ = self.preview(mailboxes)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Primary read, Secondary unread (1)", result.stdout)
        self.assertIn("p-read\ts-unread", result.stdout)
        self.assertIn("Primary unread, Secondary read (1)", result.stdout)
        self.assertIn("p-unread\ts-read", result.stdout)
        self.assertNotIn("p-agree", result.stdout)
        self.assertNotIn("@example.test", result.stdout)

    def test_checks_all_pages_and_counts_duplicates_in_spam_and_trash(self):
        mailboxes = Mailboxes(
            primary=[
                message("p-primary-duplicate", "<duplicate@example.test>"),
                message("p-trash-duplicate", " (copy) <duplicate@example.test> ", "TRASH"),
                message("p-secondary-duplicate", "<secondary-duplicate@example.test>"),
                message("p-unique", "<unique@example.test>"),
                message("p-spam", "<spam@example.test>", "SPAM"),
                message("p-excluded-match", "<excluded-match@example.test>"),
            ],
            secondary=[
                message("s-duplicate", "<duplicate@example.test>", "UNREAD"),
                message("s-live", "<secondary-duplicate@example.test>", "UNREAD"),
                message("s-spam-duplicate", "<secondary-duplicate@example.test>", "SPAM"),
                message("s-case-difference", "<Unique@example.test>", "UNREAD"),
                message("s-unique", "<unique@example.test>", "UNREAD"),
                message("s-trash", "<excluded-match@example.test>", "TRASH", "UNREAD"),
            ],
            primary_pages=[
                ["p-primary-duplicate", "p-secondary-duplicate", "p-unique"],
                ["p-trash-duplicate", "p-spam", "p-excluded-match", "p-unique"],
            ],
            searches={
                "duplicate@example.test": [["s-duplicate"]],
                "secondary-duplicate@example.test": [["s-live"], ["s-spam-duplicate"]],
                "unique@example.test": [["s-case-difference"], ["s-unique", "s-case-difference"]],
                "excluded-match@example.test": [["s-trash"]],
            },
        )

        result, requests = self.preview(mailboxes)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Primary read, Secondary unread (1)", result.stdout)
        self.assertIn("p-unique\ts-unique", result.stdout)
        self.assertIn("Primary messages with an ambiguous Primary identity: 1", result.stdout)
        self.assertIn("Primary messages with an ambiguous Secondary identity: 1", result.stdout)
        self.assertIn("Primary messages excluded for Spam or Trash: 2", result.stdout)
        self.assertIn("Exact Secondary matches excluded for Spam or Trash: 1", result.stdout)
        self.assertNotIn("s-duplicate", result.stdout)
        self.assertNotIn("s-live", result.stdout)
        self.assertNotIn("s-trash", result.stdout)
        secondary_searches = [
            parse_qs(urlsplit(request.path).query).get("q", [])
            for request in requests
            if request.authorization == f"Bearer {SECONDARY_TOKEN}"
        ]
        self.assertNotIn(["rfc822msgid:<duplicate@example.test>"], secondary_searches)

    def test_summarizes_missing_and_unusable_ids_and_search_results_without_exact_headers(self):
        malformed = message("p-malformed", "<two words@example.test>")
        repeated = message("p-repeated", "<one@example.test>")
        repeated["payload"]["headers"].append({"name": "Message-Id", "value": "<two@example.test>"})
        mailboxes = Mailboxes(
            primary=[
                message("p-missing", None),
                malformed,
                repeated,
                message("p-none", "<no-candidate@example.test>"),
                message("p-no-exact", "<no-exact@example.test>"),
            ],
            secondary=[
                message("s-missing", None, "UNREAD"),
                message("s-other", "<somewhere-else@example.test>", "UNREAD"),
            ],
            primary_pages=[["p-missing", "p-malformed", "p-repeated", "p-none", "p-no-exact"]],
            searches={"no-exact@example.test": [["s-missing"], ["s-other"]]},
        )

        result, requests = self.preview(mailboxes)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Primary messages missing a Message-ID header: 1", result.stdout)
        self.assertIn("Primary messages with an unusable Message-ID: 2", result.stdout)
        self.assertIn("Primary messages without an exact Secondary match: 2", result.stdout)
        self.assertIn("Primary read, Secondary unread (0)", result.stdout)
        self.assertIn("Primary unread, Secondary read (0)", result.stdout)
        self.assertFalse(any("two%20words" in request.path for request in requests))

    def test_matches_modern_message_ids_that_require_metadata_inventory(self):
        mailboxes = Mailboxes(
            primary=[
                message("p-atom", "<part|other{tag}@example.test>"),
                message("p-literal", "(source) <local@[x>@y:123]>"),
                message("p-invalid", "<local@[folded literal]>"),
            ],
            secondary=[
                message("s-near", "<local@[X>@y:123]>", "UNREAD"),
                message("s-literal", "<local@[x>@y:123]>", "UNREAD"),
                message("s-atom", "<part|other{tag}@example.test>", "UNREAD"),
                message("s-invalid", "<local@[folded literal]>", "UNREAD"),
            ],
            primary_pages=[["p-atom", "p-literal", "p-invalid"]],
            searches={},
            secondary_pages=[["s-near", "s-invalid"], ["s-literal", "s-atom"]],
        )

        result, requests = self.preview(mailboxes)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Primary read, Secondary unread (2)", result.stdout)
        self.assertIn("p-atom\ts-atom", result.stdout)
        self.assertIn("p-literal\ts-literal", result.stdout)
        self.assertIn("Primary messages with an unusable Message-ID: 1", result.stdout)
        secondary_lists = [
            parse_qs(urlsplit(request.path).query) for request in requests
            if request.authorization == f"Bearer {SECONDARY_TOKEN}" and urlsplit(request.path).path == MESSAGES_PATH
        ]
        self.assertTrue(secondary_lists)
        self.assertTrue(all("q" not in query for query in secondary_lists))

    def test_fails_instead_of_reporting_a_missing_match_when_search_is_unavailable(self):
        class FailedSearch(Mailboxes):
            def respond(self, request):
                if request.authorization == f"Bearer {SECONDARY_TOKEN}" and "rfc822msgid" in request.path:
                    return Response(503, {"error": "fixture authentication detail"})
                return super().respond(request)

        mailboxes = FailedSearch(
            primary=[message("p-read", "<read@example.test>")],
            secondary=[],
            primary_pages=[["p-read"]],
            searches={},
        )

        result, _ = self.preview(mailboxes)

        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("Secondary mailbox Gmail request returned HTTP 503", result.stderr)
        self.assertNotIn("fixture authentication detail", result.stderr)
