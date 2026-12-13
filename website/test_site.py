"""Exercise the Pages artifact with an isolated Chrome profile."""
import unittest
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

from playwright.sync_api import sync_playwright


class Site(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        handler = partial(SimpleHTTPRequestHandler, directory=".build/pages")
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        Thread(target=server.serve_forever, daemon=True).start()
        cls.addClassCleanup(server.server_close)
        cls.addClassCleanup(server.shutdown)
        cls.origin = f"http://127.0.0.1:{server.server_port}"
        playwright = sync_playwright().start()
        cls.addClassCleanup(playwright.stop)
        cls.browser = playwright.chromium.launch(channel="chrome")
        cls.addClassCleanup(cls.browser.close)

    def setUp(self):
        self.page = self.browser.new_page()
        self.addCleanup(self.page.close)
        self.page.set_default_timeout(5000)
        self.requests = []
        self.page.on("request", lambda req: self.requests.append((req.method, req.url)))
        self.assertEqual(self.page.goto(self.origin).status, 200)

    def test_privacy_discloses_both_grants_and_retention(self):
        self.page.get_by_role("link", name="Privacy policy").click()
        policy = self.page.get_by_role("main").inner_text()
        for scope in ("gmail.metadata", "gmail.modify"):
            self.assertIn("https://www.googleapis.com/auth/" + scope, policy)
        self.assertIn("30 days", policy)
        self.assertIn("login Keychain", policy)
        for detail in ("inventory caches", "Spam and Trash", "disconnect", "backups"):
            self.assertIn(detail, policy)

    def test_setup_leads_to_offline_removal(self):
        self.page.get_by_role("link", name="Setup and removal").click()
        guide = self.page.get_by_role("main")
        for command in ("setup", "sync now", "status", "disconnect", "uninstall"):
            self.assertIn("mbrelay " + command, guide.inner_text())
        self.assertIn("15 minutes", guide.inner_text())
        self.assertIn("Type uninstall", guide.inner_text())
        self.assertEqual(guide.get_by_role("link", name="Google Account Connections")
                         .get_attribute("href"), "https://myaccount.google.com/connections")

    def test_public_navigation_fits_desktop_and_mobile(self):
        for width in (1280, 320):
            self.page.set_viewport_size({"width": width, "height": 800})
            for name in ("Terms", "Setup and removal", "Privacy policy", "Mailbox Relay"):
                self.page.get_by_role("link", name=name, exact=True).click()
                self.assertEqual(self.page.get_by_role("heading", level=1).count(), 1)
                self.assertLessEqual(self.page.evaluate("document.documentElement.scrollWidth"), width)

    def test_visits_load_only_public_assets_and_leave_no_site_data(self):
        pages = ["", "privacy.html", "terms.html", "setup.html"]
        for path in pages:
            self.assertEqual(self.page.goto(self.origin + "/" + path).status, 200)
            self.assertEqual(self.page.locator("script, form, iframe").count(), 0)
            self.assertEqual(self.page.evaluate("sessionStorage.length"), 0)
            self.assertEqual(self.page.evaluate("caches.keys()"), [])
            self.assertEqual(self.page.context.storage_state(indexed_db=True),
                             {"cookies": [], "origins": []})
            self.assertTrue(self.page.locator("header img").evaluate("img => img.naturalWidth > 0"))
        # Chrome versions differ in whether they expose favicon fetches.
        allowed = pages + ["mark.svg", "site.css", "favicon.png"]
        for method, url in self.requests:
            self.assertEqual(method, "GET")
            self.assertIn(url, [self.origin + "/" + item for item in allowed])
        icon = self.page.locator('link[rel="icon"]').get_attribute("href")
        self.assertEqual(icon, "favicon.png")
        self.assertTrue(self.page.request.get(self.origin + "/" + icon).ok)

    def test_home_explains_matching_and_local_control(self):
        home = self.page.get_by_role("main").inner_text()
        for term in ("Message-ID", "Mac", "disconnect"):
            self.assertIn(term, home)

    def test_home_explains_availability_before_setup(self):
        home = self.page.get_by_role("main").inner_text()
        self.assertIn("mbrelay", home)
        self.assertIn("not yet available", home)
        self.assertNotIn("brew install", home)
        self.assertEqual(self.page.get_by_role("link", name="support@ankitgoyal.io")
                         .get_attribute("href"), "mailto:support@ankitgoyal.io")


if __name__ == "__main__":
    unittest.main()
