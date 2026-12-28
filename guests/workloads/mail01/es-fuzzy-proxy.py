#!/usr/bin/env python3
"""Loopback Elasticsearch reverse proxy that injects fuzzy match clauses.

Listens on 127.0.0.1:9201 and forwards to 127.0.0.1:9200. On _search
requests, every `match` clause gets fuzziness AUTO:5,8 and prefix_length 0
so 3-character tokens stay exact while 5+ character words tolerate typos.
"""
from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

LISTEN_HOST = os.environ.get("ES_FUZZY_LISTEN_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("ES_FUZZY_LISTEN_PORT", "9201"))
UPSTREAM = os.environ.get("ES_FUZZY_UPSTREAM", "http://127.0.0.1:9200").rstrip("/")
FUZZINESS = "AUTO:5,8"
PREFIX_LENGTH = 0
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}


def inject_match_fuzziness(node: Any) -> Any:
    """Walk a query body and add fuzziness to every match clause."""
    if isinstance(node, list):
        return [inject_match_fuzziness(item) for item in node]
    if not isinstance(node, dict):
        return node

    out: dict[str, Any] = {}
    for key, value in node.items():
        if key == "match" and isinstance(value, dict):
            out[key] = _fuzz_match_clause(value)
        else:
            out[key] = inject_match_fuzziness(value)
    return out


def _fuzz_match_clause(clause: dict[str, Any]) -> dict[str, Any]:
    fuzzed: dict[str, Any] = {}
    for field, spec in clause.items():
        if isinstance(spec, dict):
            updated = dict(spec)
            updated.setdefault("fuzziness", FUZZINESS)
            updated.setdefault("prefix_length", PREFIX_LENGTH)
            fuzzed[field] = updated
        else:
            fuzzed[field] = {
                "query": spec,
                "fuzziness": FUZZINESS,
                "prefix_length": PREFIX_LENGTH,
            }
    return fuzzed


def is_search_path(path: str) -> bool:
    bare = path.split("?", 1)[0]
    return bare.endswith("/_search") or bare == "/_search"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: Any) -> None:
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def do_GET(self) -> None:
        self._forward()

    def do_POST(self) -> None:
        self._forward()

    def do_PUT(self) -> None:
        self._forward()

    def do_DELETE(self) -> None:
        self._forward()

    def do_HEAD(self) -> None:
        self._forward()

    def _forward(self) -> None:
        length = int(self.headers.get("Content-Length", "0") or "0")
        body = self.rfile.read(length) if length else b""

        if body and is_search_path(self.path):
            try:
                parsed = json.loads(body.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                parsed = None
            if parsed is not None:
                body = json.dumps(inject_match_fuzziness(parsed)).encode("utf-8")

        headers = {
            key: value
            for key, value in self.headers.items()
            if key.lower() not in HOP_BY_HOP
        }
        if body:
            headers["Content-Type"] = self.headers.get(
                "Content-Type", "application/json"
            )

        req = urllib.request.Request(
            UPSTREAM + self.path,
            data=body if body else None,
            headers=headers,
            method=self.command,
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                payload = resp.read()
                self.send_response(resp.status)
                for key, value in resp.headers.items():
                    if key.lower() not in HOP_BY_HOP:
                        self.send_header(key, value)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(payload)
        except urllib.error.HTTPError as err:
            payload = err.read()
            self.send_response(err.code)
            for key, value in err.headers.items():
                if key.lower() not in HOP_BY_HOP:
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(payload)
        except urllib.error.URLError as err:
            payload = json.dumps({"error": str(err.reason)}).encode("utf-8")
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)


def main() -> None:
    server = ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler)
    print(
        f"es-fuzzy-proxy listening on {LISTEN_HOST}:{LISTEN_PORT} -> {UPSTREAM}",
        flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    main()
