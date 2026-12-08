#!/usr/bin/env python3
"""Read-only Syncthing health check for grokhq01 (timer: every 10 minutes).

Never prints or logs secrets, API keys, hashes, or credentials.
Exit 0 if the check itself ran (issues are recorded in status.json), 2 on checker failure.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

STATE_DIR = Path(os.environ.get("SYNCTHING_HEALTH_STATE", "/var/lib/syncthing-health"))
STATUS_PATH = STATE_DIR / "status.json"
LOG_PATH = STATE_DIR / "syncthing-health.log"
ALLOWLIST_PATH = Path(os.environ.get("SYNCTHING_HEALTH_ALLOWLIST", "/etc/syncthing-health/allowlist"))
CONFIG_XML = Path(os.environ.get("SYNCTHING_CONFIG_XML", "/srv/sync/.config/syncthing/config.xml"))
API_BASE = os.environ.get("SYNCTHING_API", "http://127.0.0.1:8384")
KDBX_CANONICAL = Path("/srv/sync/agents-keepass/agents.kdbx")
KDBX_BOX = Path("/srv/sync/box-replica/home/sand-data/shared/keepass/agents.kdbx")
WEBHOOK_ENV_CANDIDATES = [
    Path("/var/lib/syncthing-health/box-help-webhook.env"),
    Path("/srv/sync/box-replica/home/sand-data/shared/keepass-private/box-help-webhook.env"),
]
DISCONNECT_AFTER = timedelta(hours=2)  # based on Syncthing lastSeen, not checker first-sighting
UNSEEN_AFTER = timedelta(days=7)  # based on Syncthing lastSeen
NEED_AFTER = timedelta(hours=2)  # folder / device backlog, already persisted via need_since
PERSIST_AFTER = timedelta(minutes=15)  # first-sighting / transient conditions (errors, mismatch, API)
REALERT_AFTER = timedelta(hours=24)
SKIP_CONFLICT_PARTS = {
    ".stversions",
    ".stfolder",
    "shared-backups",
    "backups",
    "browser-autofill-backups",
    "bin-backup-20261007-170132",
    "backups-20260923-180903",
    "keepass-presync-20261117",
    "gs-conflicts-20261018",
}
TZ = timezone(timedelta(hours=-7))  # America/Phoenix standard (no DST)


def now() -> datetime:
    return datetime.now(TZ)


def iso(t: datetime) -> str:
    return t.isoformat(timespec="seconds")


def local_fmt(t: datetime) -> str:
    return t.astimezone(TZ).strftime("%Y-%m-%d %H:%M MST")


def short_id(device_id: str) -> str:
    return (device_id or "").split("-")[0]


def log(msg: str) -> None:
    line = "%s [syncthing-health] %s" % (now().strftime("%Y-%m-%d %H:%M:%S MST"), msg)
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        with LOG_PATH.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError as exc:
        print("log write failed: %s" % exc, file=sys.stderr)
    print(line)


def parse_dt(value: Any) -> datetime | None:
    if not value or not isinstance(value, str):
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=TZ)
    if dt.year < 2000:
        return None
    return dt


def persisted(
    prev_need: dict[str, Any],
    need_since: dict[str, str],
    key: str,
    after: timedelta,
) -> bool:
    """Record first-seen in need_since[key]; return True once the condition has lasted `after`.

    Call only while the condition is currently true. need_since is rebuilt each
    run, so omitting the call (or the key) clears it when the condition clears.
    """
    first = parse_dt(prev_need.get(key)) or now()
    need_since[key] = iso(first)
    return now() - first >= after


def load_json(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}


def load_allowlist(path: Path, today) -> dict[str, dict[str, str]]:
    """Map issue id -> {expires, note} for unexpired entries (expires end of date, Phoenix)."""
    out: dict[str, dict[str, str]] = {}
    if not path.is_file():
        return out
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 2)
        if len(parts) < 2:
            continue
        issue_id, expiry = parts[0], parts[1]
        note = parts[2] if len(parts) > 2 else ""
        try:
            exp = datetime.strptime(expiry, "%Y-%m-%d").date()
        except ValueError:
            continue
        if today <= exp:
            out[issue_id] = {"expires": expiry, "note": note}
    return out


def load_apikey(config_xml: Path) -> str:
    tree = ET.parse(config_xml)
    key = tree.findtext(".//gui/apikey") or ""
    if not key:
        raise RuntimeError("Syncthing config.xml has no gui apikey")
    return key


def api_get(apikey: str, path: str) -> tuple[int | None, Any, str | None]:
    req = urllib.request.Request(
        API_BASE + path,
        headers={"X-API-Key": apikey},
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            body = resp.read()
            if not body:
                return resp.status, None, None
            return resp.status, json.loads(body.decode("utf-8")), None
    except urllib.error.HTTPError as exc:
        err = exc.read().decode("utf-8", "replace")[:300]
        return exc.code, None, err
    except Exception as exc:  # noqa: BLE001 — surface any API/network failure as a check error
        return None, None, str(exc)


def device_name(devices: dict[str, dict[str, Any]], device_id: str) -> str:
    info = devices.get(device_id) or {}
    name = info.get("name") or short_id(device_id)
    return "%s (%s)" % (name, short_id(device_id))


def skip_conflict_path(path: Path, root: Path) -> bool:
    try:
        rel_parts = path.relative_to(root).parts
    except ValueError:
        rel_parts = path.parts
    for part in rel_parts[:-1]:
        lowered = part.lower()
        if part in SKIP_CONFLICT_PARTS or lowered in SKIP_CONFLICT_PARTS:
            return True
        if "backup" in lowered or part.startswith("keepass-presync"):
            return True
        if part in {".git", "snap"}:
            return True
    return False


def find_conflicts(root: Path, limit: int = 50) -> list[str]:
    found: list[str] = []
    if not root.is_dir():
        return found
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = [
            d
            for d in dirnames
            if d not in SKIP_CONFLICT_PARTS
            and "backup" not in d.lower()
            and not d.startswith("keepass-presync")
            and d not in {".git", "snap"}
        ]
        base = Path(dirpath)
        for name in filenames:
            if ".sync-conflict-" not in name:
                continue
            path = base / name
            if skip_conflict_path(path, root):
                continue
            try:
                rel = str(path.relative_to(root))
            except ValueError:
                rel = str(path)
            found.append(rel)
            if len(found) >= limit:
                return found
    return found


def file_meta(path: Path) -> dict[str, Any]:
    try:
        st = path.stat()
    except OSError as exc:
        return {"path": str(path), "exists": False, "error": str(exc)}
    return {
        "path": str(path),
        "exists": True,
        "size": st.st_size,
        "mtime": iso(datetime.fromtimestamp(st.st_mtime, TZ)),
    }


def sha256_file(path: Path) -> bytes | None:
    h = hashlib.sha256()
    try:
        with path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                h.update(chunk)
        return h.digest()
    except OSError:
        return None


def parse_env_file(path: Path) -> dict[str, str]:
    env: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        value = value.strip()
        if (value.startswith('"') and value.endswith('"')) or (
            value.startswith("'") and value.endswith("'")
        ):
            value = value[1:-1]
        env[key.strip()] = value
    return env


def post_alert(problem: str) -> tuple[bool, str]:
    env_path = next((p for p in WEBHOOK_ENV_CANDIDATES if p.is_file()), None)
    if env_path is None:
        return False, "no webhook env file"
    env = parse_env_file(env_path)
    url = env.get("BOX_HELP_WEBHOOK_URL") or ""
    auth = env.get("BOX_HELP_WEBHOOK_AUTH") or ""
    if not url or not auth:
        return False, "webhook env missing URL or AUTH"
    header_name, header_value = (auth.split(":", 1) + [""])[:2]
    header_name = header_name.strip()
    header_value = header_value.strip()
    payload = json.dumps(
        {
            "source": "syncthing-health",
            "host": "grokhq01",
            "time": now().strftime("%Y-%m-%d %H:%M %Z"),
            "problem": problem,
        }
    ).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=payload,
        method="POST",
        headers={
            header_name: header_value,
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            code = resp.status
            return 200 <= code < 300, "HTTP %s" % code
    except urllib.error.HTTPError as exc:
        return False, "HTTP %s" % exc.code
    except Exception as exc:  # noqa: BLE001
        return False, "request failed: %s" % exc.__class__.__name__


def issue(issue_id: str, message: str, extra: dict[str, Any] | None = None) -> dict[str, Any]:
    rec = {"id": issue_id, "message": message}
    if extra:
        rec.update(extra)
    return rec


def collect_issues(apikey: str, prev: dict[str, Any]) -> tuple[list[dict[str, Any]], dict[str, str], list[str]]:
    issues: list[dict[str, Any]] = []
    need_since: dict[str, str] = {}
    notes: list[str] = []
    prev_need = prev.get("need_since") or {}
    if not isinstance(prev_need, dict):
        prev_need = {}

    code, status, err = api_get(apikey, "/rest/system/status")
    if code != 200 or not isinstance(status, dict):
        if persisted(prev_need, need_since, "api-error", PERSIST_AFTER):
            issues.append(issue("api-error", "Syncthing REST /rest/system/status failed (%s): %s for > 15 min" % (code, err or "no body")))
        else:
            notes.append("Syncthing REST /rest/system/status failed (%s); waiting %s before alerting" % (code, PERSIST_AFTER))
        return issues, need_since, notes
    my_id = status.get("myID") or ""

    code, conf, err = api_get(apikey, "/rest/config")
    if code != 200 or not isinstance(conf, dict):
        if persisted(prev_need, need_since, "api-error", PERSIST_AFTER):
            issues.append(issue("api-error", "Syncthing REST /rest/config failed (%s): %s for > 15 min" % (code, err or "no body")))
        else:
            notes.append("Syncthing REST /rest/config failed (%s); waiting %s before alerting" % (code, PERSIST_AFTER))
        return issues, need_since, notes

    code, stats, err = api_get(apikey, "/rest/stats/device")
    if code != 200 or not isinstance(stats, dict):
        stats = {}
        if persisted(prev_need, need_since, "api-error", PERSIST_AFTER):
            issues.append(issue("api-error", "Syncthing REST /rest/stats/device failed (%s) for > 15 min" % code))
        else:
            notes.append("Syncthing REST /rest/stats/device failed (%s); waiting %s before alerting" % (code, PERSIST_AFTER))

    code, conns, err = api_get(apikey, "/rest/system/connections")
    conn_map: dict[str, Any] = {}
    if code == 200 and isinstance(conns, dict):
        raw = conns.get("connections", conns)
        if isinstance(raw, dict):
            conn_map = raw

    devices: dict[str, dict[str, Any]] = {}
    for dev in conf.get("devices") or []:
        did = dev.get("deviceID") or dev.get("id")
        if did:
            devices[did] = dev
    known_ids = set(devices)

    folders = []
    for folder in conf.get("folders") or []:
        fid = folder.get("id") or ""
        if not fid:
            continue
        folders.append(folder)

    # Device-level lastSeen / connected
    dead_ids: set[str] = set()
    disconnected_ids: set[str] = set()
    for did, dev in devices.items():
        if did == my_id:
            continue
        last = parse_dt((stats.get(did) or {}).get("lastSeen"))
        connected = bool((conn_map.get(did) or {}).get("connected"))
        name = device_name(devices, did)
        if connected:
            continue
        if last is None:
            age_label = "never seen"
            unseen = True
            disconnected = True
        else:
            age = now() - last
            age_label = "last seen %s" % local_fmt(last)
            unseen = age >= UNSEEN_AFTER
            disconnected = age >= DISCONNECT_AFTER
        on_folders = []
        for folder in folders:
            for entry in folder.get("devices") or []:
                if (entry.get("deviceID") or entry.get("id")) == did:
                    on_folders.append(folder.get("label") or folder.get("id"))
                    break
        folder_txt = (", folders: " + ", ".join(on_folders)) if on_folders else ""
        if unseen:
            dead_ids.add(did)
            issues.append(
                issue(
                    "device:%s:unseen-7d" % short_id(did),
                    "device %s %s (unseen > 7 days)%s" % (name, age_label, folder_txt),
                    {"device": short_id(did), "folders": on_folders},
                )
            )
        elif disconnected:
            disconnected_ids.add(did)
            issues.append(
                issue(
                    "device:%s:disconnected" % short_id(did),
                    "device %s disconnected > 2h (%s)%s" % (name, age_label, folder_txt),
                    {"device": short_id(did), "folders": on_folders},
                )
            )

    for folder in folders:
        fid = folder.get("id")
        label = folder.get("label") or fid
        path = Path(folder.get("path") or "")
        ftype = folder.get("type") or ""
        if folder.get("paused"):
            pause_key = "folder:%s:paused" % fid
            if persisted(prev_need, need_since, pause_key, PERSIST_AFTER):
                issues.append(
                    issue(
                        pause_key,
                        "folder %s (%s) is paused for > 15 min" % (label, fid),
                    )
                )

        code, db, err = api_get(apikey, "/rest/db/status?folder=%s" % urllib.request.quote(fid, safe=""))
        state = ""
        if code != 200 or not isinstance(db, dict):
            status_key = "folder:%s:status-error" % fid
            if persisted(prev_need, need_since, status_key, PERSIST_AFTER):
                issues.append(
                    issue(
                        status_key,
                        "folder %s (%s): db/status failed (%s) for > 15 min" % (label, fid, code),
                    )
                )
            db = {}
        else:
            state = db.get("state") or ""
            err_txt = (db.get("error") or "").strip()
            if state == "error" or err_txt or (db.get("errors") or 0) or (db.get("pullErrors") or 0):
                err_key = "folder:%s:state-error" % fid
                if persisted(prev_need, need_since, err_key, PERSIST_AFTER):
                    issues.append(
                        issue(
                            err_key,
                            "folder %s (%s) state=%s error=%s errors=%s pullErrors=%s for > 15 min"
                            % (label, fid, state or "?", err_txt or "none", db.get("errors"), db.get("pullErrors")),
                        )
                    )

            local_need_b = int(db.get("needBytes") or 0)
            local_need_i = int(db.get("needItems") or db.get("needFiles") or 0)
            need_key = "folder:%s:local:need" % fid
            if local_need_b > 0 or local_need_i > 0:
                first = parse_dt(prev_need.get(need_key)) or now()
                need_since[need_key] = iso(first)
                if now() - first >= NEED_AFTER:
                    issues.append(
                        issue(
                            need_key,
                            "folder %s (%s) local needBytes=%s needItems=%s for > 2h"
                            % (label, fid, local_need_b, local_need_i),
                        )
                    )
            # else: cleared, do not keep need_since

        folder_device_ids = []
        for entry in folder.get("devices") or []:
            did = entry.get("deviceID") or entry.get("id")
            if did:
                folder_device_ids.append(did)

        for did in folder_device_ids:
            if did == my_id:
                continue
            name = device_name(devices, did)
            if did not in known_ids:
                nid_key = "folder:%s:device:%s:not-in-devices" % (fid, short_id(did))
                if persisted(prev_need, need_since, nid_key, PERSIST_AFTER):
                    issues.append(
                        issue(
                            nid_key,
                            "folder %s (%s) lists device %s which is not in the Syncthing devices list for > 15 min"
                            % (label, fid, short_id(did)),
                        )
                    )
            # Per-folder unseen already covered by device-level issues when lastSeen is stale.
            # Still note a connected device that has not accepted / does not have the folder.
            q = "/rest/db/completion?folder=%s&device=%s" % (
                urllib.request.quote(fid, safe=""),
                urllib.request.quote(did, safe=""),
            )
            ccode, comp, cerr = api_get(apikey, q)
            if ccode != 200 or not isinstance(comp, dict):
                # Dead devices often still return 200 with remoteState=unknown; a hard
                # failure here is worth flagging.
                ce_key = "folder:%s:device:%s:completion-error" % (fid, short_id(did))
                if persisted(prev_need, need_since, ce_key, PERSIST_AFTER):
                    issues.append(
                        issue(
                            ce_key,
                            "folder %s (%s): completion for %s failed (%s) for > 15 min" % (label, fid, name, ccode),
                        )
                    )
                continue
            remote_state = (comp.get("remoteState") or "").lower()
            connected = bool((conn_map.get(did) or {}).get("connected"))
            if remote_state in {"unknown", "notsharing", "paused"} and connected:
                pa_key = "folder:%s:device:%s:pending-accept" % (fid, short_id(did))
                if persisted(prev_need, need_since, pa_key, PERSIST_AFTER):
                    issues.append(
                        issue(
                            pa_key,
                            "folder %s (%s) waiting on %s to accept or share (remoteState=%s) for > 15 min"
                            % (label, fid, name, remote_state),
                        )
                    )
            need_b = int(comp.get("needBytes") or 0)
            need_i = int(comp.get("needItems") or 0)
            need_key = "folder:%s:device:%s:need" % (fid, short_id(did))
            # remoteState unknown on a disconnected/dead device is not a backlog.
            if (need_b > 0 or need_i > 0) and remote_state not in {"unknown", "notsharing"} and did not in dead_ids:
                first = parse_dt(prev_need.get(need_key)) or now()
                need_since[need_key] = iso(first)
                if now() - first >= NEED_AFTER:
                    issues.append(
                        issue(
                            need_key,
                            "folder %s (%s): %s still needs %s bytes / %s items for > 2h"
                            % (label, fid, name, need_b, need_i),
                        )
                    )
            elif need_b > 0 or need_i > 0:
                notes.append(
                    "folder %s: %s needBytes=%s (remoteState=%s; not counted as a backlog)"
                    % (fid, short_id(did), need_b, remote_state or "n/a")
                )

        if path.is_dir():
            conflicts = find_conflicts(path)
            if conflicts:
                shown = conflicts[:8]
                more = " (+%s more)" % (len(conflicts) - 8) if len(conflicts) > 8 else ""
                cf_key = "folder:%s:conflicts" % fid
                if persisted(prev_need, need_since, cf_key, PERSIST_AFTER):
                    issues.append(
                        issue(
                            cf_key,
                            "folder %s (%s) has %s sync-conflict file(s) for > 15 min: %s%s"
                            % (label, fid, len(conflicts), "; ".join(shown), more),
                            {"count": len(conflicts), "examples": shown},
                        )
                    )

        notes.append("folder %s type=%s state=%s path=%s" % (fid, ftype, state or "?", path))

    # KeePass hash compare — never emit the digest
    meta_a = file_meta(KDBX_CANONICAL)
    meta_b = file_meta(KDBX_BOX)
    if not meta_a.get("exists") or not meta_b.get("exists"):
        missing = []
        if not meta_a.get("exists"):
            missing.append(str(KDBX_CANONICAL))
        if not meta_b.get("exists"):
            missing.append(str(KDBX_BOX))
        if persisted(prev_need, need_since, "kdbx-missing", PERSIST_AFTER):
            issues.append(
                issue(
                    "kdbx-missing",
                    "agents.kdbx missing on at least one side for > 15 min: %s" % ", ".join(missing),
                    {"canonical": meta_a, "box_replica": meta_b},
                )
            )
        else:
            notes.append("agents.kdbx missing on at least one side; waiting %s before alerting" % PERSIST_AFTER)
    else:
        digest_a = sha256_file(KDBX_CANONICAL)
        digest_b = sha256_file(KDBX_BOX)
        if digest_a is None or digest_b is None:
            if persisted(prev_need, need_since, "kdbx-unreadable", PERSIST_AFTER):
                issues.append(issue("kdbx-unreadable", "could not read one or both agents.kdbx files for comparison for > 15 min"))
            else:
                notes.append("agents.kdbx unreadable for comparison; waiting %s before alerting" % PERSIST_AFTER)
        elif digest_a != digest_b:
            if persisted(prev_need, need_since, "kdbx-mismatch", PERSIST_AFTER):
                issues.append(
                    issue(
                        "kdbx-mismatch",
                        "agents.kdbx sha256 differs between agents-keepass (size %s, mtime %s) and box replica (size %s, mtime %s) for > 15 min"
                        % (meta_a["size"], local_fmt(parse_dt(meta_a["mtime"]) or now()), meta_b["size"], local_fmt(parse_dt(meta_b["mtime"]) or now())),
                        {"canonical": meta_a, "box_replica": meta_b},
                    )
                )
            else:
                notes.append("agents.kdbx differs between agents-keepass and box replica; waiting %s before alerting" % PERSIST_AFTER)
        else:
            notes.append("agents.kdbx sha256 matches between agents-keepass and box replica")

    return issues, need_since, notes


def apply_allowlist(issues: list[dict[str, Any]], allow: dict[str, dict[str, str]]) -> None:
    for rec in issues:
        info = allow.get(rec["id"])
        if info:
            rec["allowlisted"] = True
            rec["allowlist_note"] = info.get("note") or ""
            rec["allowlist_expires"] = info.get("expires") or ""
            if rec["allowlist_note"]:
                rec["message"] = "%s (%s; allowlisted until %s)" % (
                    rec["message"],
                    rec["allowlist_note"],
                    rec["allowlist_expires"],
                )
        else:
            rec["allowlisted"] = False


def should_alert(issue_id: str, prev_alerts: dict[str, Any]) -> bool:
    last = parse_dt(prev_alerts.get(issue_id))
    if last is None:
        return True
    return now() - last >= REALERT_AFTER


def build_alert_text(issues: list[dict[str, Any]]) -> str:
    lines = ["syncthing-health: %s issue(s) on grokhq01" % len(issues)]
    for rec in issues:
        lines.append("- %s" % rec["message"])
    return "\n".join(lines)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Read-only Syncthing health check for grokhq01")
    p.add_argument("--no-alert", action="store_true", help="check and write state, do not POST alerts")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    prev = load_json(STATUS_PATH)
    prev_alerts = prev.get("alerts") if isinstance(prev.get("alerts"), dict) else {}
    allow = load_allowlist(ALLOWLIST_PATH, now().date())

    try:
        apikey = load_apikey(CONFIG_XML)
    except Exception as exc:  # noqa: BLE001
        rec = issue("config-unreadable", "cannot read Syncthing API key from config.xml: %s" % exc.__class__.__name__)
        rec["allowlisted"] = False
        status = {
            "checked_at": iso(now()),
            "ok": False,
            "issues": [rec],
            "need_since": {},
            "alerts": prev_alerts,
        }
        STATUS_PATH.write_text(json.dumps(status, indent=2, sort_keys=False) + "\n", encoding="utf-8")
        log("FAIL cannot read Syncthing config.xml (%s)" % exc.__class__.__name__)
        if not args.no_alert and should_alert(rec["id"], prev_alerts):
            ok, detail = post_alert("syncthing-health: cannot read Syncthing config.xml on grokhq01")
            log("alert %s: %s" % ("ok" if ok else "failed", detail))
            if ok:
                prev_alerts = dict(prev_alerts)
                prev_alerts[rec["id"]] = iso(now())
                status["alerts"] = prev_alerts
                STATUS_PATH.write_text(json.dumps(status, indent=2, sort_keys=False) + "\n", encoding="utf-8")
        return 2

    issues, need_since, notes = collect_issues(apikey, prev)
    apply_allowlist(issues, allow)
    # Drop stale alert timestamps for issues that have cleared (keep allowlisted history as-is)
    active_ids = {rec["id"] for rec in issues}
    alerts_out = {k: v for k, v in prev_alerts.items() if k in active_ids}

    actionable = [rec for rec in issues if not rec.get("allowlisted")]
    allowlisted = [rec for rec in issues if rec.get("allowlisted")]
    ok = not actionable
    status = {
        "checked_at": iso(now()),
        "ok": ok,
        "issues": issues,
        "need_since": need_since,
        "alerts": alerts_out,
        "notes": notes,
    }

    to_alert = [rec for rec in actionable if should_alert(rec["id"], prev_alerts)]
    if to_alert and not args.no_alert:
        text = build_alert_text(to_alert)
        sent, detail = post_alert(text)
        log("alert %s (%s issue(s)): %s" % ("ok" if sent else "failed", len(to_alert), detail))
        if sent:
            ts = iso(now())
            for rec in to_alert:
                alerts_out[rec["id"]] = ts
            status["alerts"] = alerts_out
    elif to_alert and args.no_alert:
        log("no-alert: would alert on %s issue(s)" % len(to_alert))
    elif actionable:
        log("issues still present, within 24h dedupe window")
    else:
        log("no unallowlisted issues")

    STATUS_PATH.write_text(json.dumps(status, indent=2, sort_keys=False) + "\n", encoding="utf-8")

    log(
        "check complete: %s issue(s) (%s actionable, %s allowlisted); need_since keys=%s"
        % (len(issues), len(actionable), len(allowlisted), len(need_since))
    )
    for rec in issues:
        flag = "ALLOWLIST" if rec.get("allowlisted") else "ISSUE"
        log("%s %s: %s" % (flag, rec["id"], rec["message"]))
    for note in notes:
        log("note %s" % note)
    # Exit 0 when the check ran; "ok" in status.json is the health signal.
    # Exit 1 would mark the hourly timer failed and look like the checker broke.
    return 0


if __name__ == "__main__":
    sys.exit(main())
