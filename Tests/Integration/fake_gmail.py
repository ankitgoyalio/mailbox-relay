"""Loopback Gmail REST server for tests that invoke the compiled CLI."""

import json
import threading
from contextlib import contextmanager
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

from relay_cli import PRIMARY_EMAIL, PRIMARY_TOKEN, SECONDARY_EMAIL, SECONDARY_TOKEN


@dataclass(frozen=True)
class Request:
    method: str
    path: str
    authorization: str | None
    body: bytes


@dataclass(frozen=True)
class Response:
    status: int
    body: dict
    headers: dict | None = None


@contextmanager
def fake_gmail(respond):
    requests = []

    class Handler(BaseHTTPRequestHandler):
        def reply(self):
            request = Request(
                self.command,
                self.path,
                self.headers.get("Authorization"),
                self.rfile.read(int(self.headers.get("Content-Length", 0))),
            )
            requests.append(request)
            response = respond(request)
            payload = b"" if response.status == 204 else json.dumps(response.body).encode()
            self.send_response(response.status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            for name, value in (response.headers or {}).items():
                self.send_header(name, value)
            self.end_headers()
            try:
                self.wfile.write(payload)
            except (BrokenPipeError, ConnectionResetError):
                # A test can terminate the CLI while it awaits a response.
                pass

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = reply

        def log_message(self, *_args):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", requests
        finally:
            server.shutdown()
            thread.join()


PROFILE_PATH = "/gmail/v1/users/me/profile"


def profiles(request):
    if request.authorization == f"Bearer {PRIMARY_TOKEN}":
        return Response(200, {"emailAddress": PRIMARY_EMAIL, "historyId": "100"})
    if request.authorization == f"Bearer {SECONDARY_TOKEN}":
        return Response(200, {"emailAddress": SECONDARY_EMAIL, "historyId": "50"})
    return Response(401, {"error": "unknown grant"})


MESSAGES_PATH = "/gmail/v1/users/me/messages"


def message(message_id, header, *labels, header_name="Message-ID"):
    return {
        "id": message_id,
        "labelIds": list(labels),
        "payload": {"headers": [{"name": header_name, "value": header}] if header is not None else []},
    }


class Mailboxes:
    def __init__(self, primary, secondary, primary_pages, searches, *, secondary_pages=None):
        self.messages = {
            PRIMARY_TOKEN: {item["id"]: item for item in primary},
            SECONDARY_TOKEN: {item["id"]: item for item in secondary},
        }
        self.primary_pages = primary_pages
        self.searches = searches
        self.secondary_pages = secondary_pages

    def respond(self, request):
        token = (request.authorization or "").removeprefix("Bearer ")
        url = urlsplit(request.path)
        if request.method != "GET" or request.body:
            return Response(405, {})
        if url.path == PROFILE_PATH:
            return profiles(request)
        if token not in self.messages:
            return Response(401, {})

        query = parse_qs(url.query)
        if url.path == MESSAGES_PATH:
            if query.get("includeSpamTrash") != ["true"] or "labelIds" in query:
                return Response(400, {})
            if token == PRIMARY_TOKEN:
                if "q" in query:
                    return Response(403, {})
                pages = self.primary_pages
            elif "q" not in query and self.secondary_pages is not None:
                pages = self.secondary_pages
            else:
                search = query.get("q", [""])[0]
                if not search.startswith("rfc822msgid:<") or not search.endswith(">"):
                    return Response(400, {})
                pages = self.searches.get(search[len("rfc822msgid:<"):-1], [[]])
            page = int(query.get("pageToken", ["0"])[0])
            result = {"messages": [{"id": item} for item in pages[page]]}
            if page + 1 < len(pages):
                result["nextPageToken"] = str(page + 1)
            return Response(200, result)

        if url.path.startswith(MESSAGES_PATH + "/"):
            if query.get("format") != ["METADATA"] or query.get("metadataHeaders") != ["Message-ID"]:
                return Response(400, {})
            if query.get("fields") != ["id,labelIds,payload(headers(name,value))"]:
                return Response(400, {})
            item = self.messages[token].get(url.path.rsplit("/", 1)[1])
            return Response(200, item) if item is not None else Response(404, {})
        return Response(404, {})
