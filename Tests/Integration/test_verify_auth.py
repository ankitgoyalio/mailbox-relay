import tempfile
import unittest
from pathlib import Path

from fake_gmail import Request, Response, fake_gmail
from relay_cli import (
    PRIMARY_EMAIL,
    PRIMARY_TOKEN,
    SCOPE_PREFIX,
    SECONDARY_EMAIL,
    SECONDARY_TOKEN,
    fixture_configuration,
    run_relay,
    write_configuration,
)


PROFILE_PATH = "/gmail/v1/users/me/profile"


def profiles(request):
    match request.authorization:
        case "Bearer primary-fixture-token":
            return Response(200, {"emailAddress": PRIMARY_EMAIL, "historyId": "100"})
        case "Bearer secondary-fixture-token":
            return Response(200, {"emailAddress": SECONDARY_EMAIL, "historyId": "50"})
        case _:
            return Response(401, {"error": "unknown grant"})


class VerifyAuthTests(unittest.TestCase):
    def verify(self, configuration):
        with tempfile.TemporaryDirectory() as folder:
            path = write_configuration(Path(folder) / "relay.json", configuration)
            return run_relay(path, "verify-auth")

    def test_verifies_both_mailboxes_through_read_only_profile_requests(self):
        with fake_gmail(profiles) as (base_url, requests):
            result = self.verify(fixture_configuration(base_url))

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(PRIMARY_EMAIL, result.stdout)
        self.assertIn(SECONDARY_EMAIL, result.stdout)
        self.assertNotIn(PRIMARY_TOKEN, result.stdout + result.stderr)
        self.assertNotIn(SECONDARY_TOKEN, result.stdout + result.stderr)
        self.assertEqual(
            requests,
            [
                Request("GET", PROFILE_PATH, f"Bearer {PRIMARY_TOKEN}", b""),
                Request("GET", PROFILE_PATH, f"Bearer {SECONDARY_TOKEN}", b""),
            ],
        )

    def test_reports_when_both_grants_are_swapped(self):
        def swapped_profiles(request):
            email = {
                f"Bearer {PRIMARY_TOKEN}": SECONDARY_EMAIL,
                f"Bearer {SECONDARY_TOKEN}": PRIMARY_EMAIL,
            }[request.authorization]
            return Response(200, {"emailAddress": email, "historyId": "42"})

        with fake_gmail(swapped_profiles) as (base_url, requests):
            result = self.verify(fixture_configuration(base_url))

        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("Both Gmail grants are swapped", result.stderr)
        self.assertEqual([request.method for request in requests], ["GET", "GET"])

    def test_reports_the_account_mismatch_without_printing_the_profile_response(self):
        def mismatched_profile(request):
            if request.authorization == f"Bearer {SECONDARY_TOKEN}":
                return Response(200, {"emailAddress": "another@example.test", "historyId": "50"})
            return profiles(request)

        with fake_gmail(mismatched_profile) as (base_url, requests):
            result = self.verify(fixture_configuration(base_url))

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"Secondary mailbox grant does not match configured account {SECONDARY_EMAIL}", result.stderr)
        self.assertNotIn("another@example.test", result.stdout + result.stderr)
        self.assertEqual([request.method for request in requests], ["GET", "GET"])

    def test_requires_both_grants_before_contacting_gmail(self):
        with fake_gmail(profiles) as (base_url, requests):
            configuration = fixture_configuration(base_url)
            del configuration["fixture"]["secondary"]
            result = self.verify(configuration)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing grant for the Secondary mailbox", result.stderr)
        self.assertEqual(requests, [])

    def test_requires_the_exact_scope_for_each_mailbox(self):
        for role, mailbox, incorrect_scopes, required_scope in [
            ("primary", "Primary", ["gmail.metadata", "gmail.modify"], "gmail.metadata"),
            ("secondary", "Secondary", ["gmail.metadata"], "gmail.modify"),
        ]:
            with self.subTest(role=role), fake_gmail(profiles) as (base_url, requests):
                configuration = fixture_configuration(base_url)
                configuration["fixture"][role]["scopes"] = [SCOPE_PREFIX + scope for scope in incorrect_scopes]
                result = self.verify(configuration)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"{mailbox} mailbox grant must have exactly the {required_scope} scope", result.stderr)
                self.assertEqual(requests, [])

    def test_reports_rejected_grant_without_echoing_the_http_response_body(self):
        with fake_gmail(lambda _: Response(401, {"error": PRIMARY_TOKEN})) as (base_url, requests):
            result = self.verify(fixture_configuration(base_url))

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Gmail rejected the Primary mailbox grant (HTTP 401)", result.stderr)
        self.assertNotIn(PRIMARY_TOKEN, result.stdout + result.stderr)
        self.assertEqual([request.method for request in requests], ["GET"])

    def test_rejects_fixture_urls_outside_a_loopback_http_origin(self):
        for url in [
            "https://gmail.googleapis.com",
            "http://localhost:8080",
            "http://127.0.0.1:8080@192.0.2.1:8080",
            "http://user@127.0.0.1:8080",
            "http://127.0.0.1",
            "http://127.0.0.1:8080/path",
            "http://127.0.0.1:8080?different=origin",
            "http://127.0.0.1:8080/#fragment",
        ]:
            with self.subTest(url=url):
                result = self.verify(fixture_configuration(url))

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("must be a loopback HTTP origin", result.stderr)

    def test_does_not_follow_a_fixture_redirect(self):
        with fake_gmail(profiles) as (redirect_url, redirected_requests):
            def redirect(_):
                return Response(307, {}, {"Location": redirect_url + PROFILE_PATH})

            with fake_gmail(redirect) as (base_url, requests):
                result = self.verify(fixture_configuration(base_url))

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HTTP 307", result.stderr)
        self.assertEqual(len(requests), 1)
        self.assertEqual(redirected_requests, [])
