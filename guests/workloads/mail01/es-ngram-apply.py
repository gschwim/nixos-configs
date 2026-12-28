#!/usr/bin/env python3
"""Idempotently apply a 3-12 char substr_ngram analyzer to Stalwart ES indices.

Safe to re-run. Index templates cover newly created st_* indices. Missing
indices are skipped (Stalwart creates them on first use). Existing indices
that already carry the analyzer and max_ngram_diff are left alone.

Elasticsearch 7.17 rejects an ngram tokenizer whose max_gram - min_gram
exceeds index.max_ngram_diff (default 1). 12 - 3 = 9, so every Stalwart
index and template sets index.max_ngram_diff to 9.
"""
from __future__ import annotations

import json
import sys
import time
import urllib.error
import urllib.request
from typing import Any

ES = "http://127.0.0.1:9200"
INDICES = ("st_email", "st_calendar", "st_contact", "st_file")
ANALYZER = "substr_ngram"
MIN_GRAM = 3
MAX_GRAM = 12
MAX_NGRAM_DIFF = MAX_GRAM - MIN_GRAM  # 9
TEMPLATE_PREFIX = "st_substr_ngram"
TEXT_FIELDS = {
    "st_email": (
        "from",
        "to",
        "cc",
        "bcc",
        "subj",
        "body",
        "attach",
    ),
    "st_calendar": ("title", "description", "location", "owner", "attendee"),
    "st_contact": (
        "name",
        "nickname",
        "organization",
        "email",
        "phone",
        "online",
        "address",
        "note",
    ),
    "st_file": ("name", "content"),
}

ANALYSIS = {
    "analysis": {
        "tokenizer": {
            ANALYZER: {
                "type": "ngram",
                "min_gram": MIN_GRAM,
                "max_gram": MAX_GRAM,
                "token_chars": ["letter", "digit"],
            }
        },
        "analyzer": {
            ANALYZER: {
                "type": "custom",
                "tokenizer": ANALYZER,
                "filter": ["lowercase"],
            }
        },
    }
}

INDEX_SETTINGS = {
    "index": {
        "max_ngram_diff": MAX_NGRAM_DIFF,
        "analysis": ANALYSIS["analysis"],
    }
}


def request(method: str, path: str, body: Any | None = None) -> tuple[int, Any]:
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        ES + path,
        data=data,
        method=method,
        headers={"Content-Type": "application/json"} if data else {},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read()
            parsed: Any = json.loads(raw.decode("utf-8")) if raw else {}
            return resp.status, parsed
    except urllib.error.HTTPError as err:
        raw = err.read()
        try:
            parsed = json.loads(raw.decode("utf-8")) if raw else {}
        except json.JSONDecodeError:
            parsed = {"error": raw.decode("utf-8", "replace")}
        return err.code, parsed


def wait_for_es(timeout: int = 120) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            status, _ = request("GET", "/")
            if status == 200:
                return
        except urllib.error.URLError:
            pass
        time.sleep(1)
    raise SystemExit("elasticsearch did not become ready")


def mapping_properties(name: str) -> dict[str, Any]:
    return {
        field: {"type": "text", "analyzer": ANALYZER, "search_analyzer": ANALYZER}
        for field in TEXT_FIELDS[name]
    }


def apply_template(name: str) -> None:
    """Install a composable template so fresh indices get ngrams cleanly."""
    body = {
        "index_patterns": [name],
        "priority": 500,
        "template": {
            "settings": INDEX_SETTINGS,
            "mappings": {"properties": mapping_properties(name)},
        },
    }
    status, resp = request("PUT", f"/_index_template/{TEMPLATE_PREFIX}_{name}", body)
    if status not in (200, 201):
        raise SystemExit(f"{name}: index template failed: {resp}")


def index_exists(name: str) -> bool:
    status, _ = request("HEAD", f"/{name}")
    if status == 200:
        return True
    status, _ = request("GET", f"/{name}")
    return status == 200


def _as_int(value: Any, default: int) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def has_ngram_config(name: str) -> bool:
    status, body = request("GET", f"/{name}/_settings")
    if status != 200:
        return False
    settings = body.get(name, {}).get("settings", {}).get("index", {})
    analyzers = settings.get("analysis", {}).get("analyzer", {})
    max_diff = _as_int(settings.get("max_ngram_diff"), 1)
    return ANALYZER in analyzers and max_diff >= MAX_NGRAM_DIFF


def apply_index(name: str) -> str:
    if not index_exists(name):
        return "missing"
    if has_ngram_config(name):
        return "already"

    status, body = request("POST", f"/{name}/_close")
    if status not in (200, 201):
        raise SystemExit(f"{name}: close failed: {body}")

    status, body = request("PUT", f"/{name}/_settings", INDEX_SETTINGS)
    if status not in (200, 201):
        request("POST", f"/{name}/_open")
        raise SystemExit(f"{name}: settings failed: {body}")

    status, body = request("PUT", f"/{name}/_mapping", {"properties": mapping_properties(name)})
    # Mapping updates that only add search_analyzer can succeed; a hard
    # analyzer change on an existing field may be rejected. Settings still
    # carry the analyzer for newly created fields / reindex.
    if status not in (200, 201):
        sys.stderr.write(f"{name}: mapping update skipped: {body}\n")

    status, body = request("POST", f"/{name}/_open")
    if status not in (200, 201):
        raise SystemExit(f"{name}: open failed: {body}")
    return "applied"


def main() -> None:
    wait_for_es()
    for name in INDICES:
        apply_template(name)
    results = {name: apply_index(name) for name in INDICES}
    print(json.dumps(results, sort_keys=True))
    if all(state == "missing" for state in results.values()):
        # Indices appear after Stalwart first indexes mail. Timer retries.
        sys.exit(0)


if __name__ == "__main__":
    main()
