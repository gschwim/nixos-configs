# box-replica-stignore: install the box-recovery kit .stignore copies into the grokhq01 replica
# folders and ask Syncthing to rescan a folder whose .stignore changed.
# Runs as the syncthing user from box-replica-stignore.service (boot/activation + kit-change path unit).
# Never prints the Syncthing API key. Never writes anything under the kit source directory.
import fcntl
import http.client
import json
import re
import os
import socket
import stat
import threading
import time
from datetime import datetime, timezone
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

SRC_DIR = os.environ.get("BRS_SRC_DIR", "/srv/sync/box-recovery/stignore")
CONFIG_XML = os.environ.get("BRS_CONFIG_XML", "/srv/sync/.config/syncthing/config.xml")
API_BASE = os.environ.get("BRS_API", "http://127.0.0.1:8384")
RUN_DIR = os.environ.get("BRS_RUN_DIR", "/run/box-replica-stignore")
STATE_DIR = os.environ.get("BRS_STATE_DIR", "/var/lib/box-replica-stignore")
DEFAULT_MODE = 0o644

# (Syncthing folder id, kit source file, replica folder root)
PAIRS = [
    ("box-home", "box-home.stignore", os.environ.get("BRS_REPLICA_HOME", "/srv/sync/box-replica/home")),
    ("box-workspace", "box-workspace.stignore", os.environ.get("BRS_REPLICA_WORKSPACE", "/srv/sync/box-replica/workspace")),
]

problems = 0


def log(msg):
    print("box-replica-stignore: " + msg, flush=True)


def warn(msg):
    global problems
    problems += 1
    print("box-replica-stignore: WARN " + msg, file=sys.stderr, flush=True)


def read_bytes(path):
    with open(path, "rb") as fh:
        return fh.read()


def pending_path(fid):
    return os.path.join(STATE_DIR, "rescan-pending." + fid)


def install(fid, src, root):
    """Copy src -> root/.stignore if different. Returns True if a rescan is owed."""
    dst = os.path.join(root, ".stignore")
    pend = pending_path(fid)

    if not os.path.isfile(src):
        log("%s: kit source %s missing; leaving %s untouched" % (fid, src, dst))
        return os.path.exists(pend)
    data = read_bytes(src)
    if not data.strip() or not any(l.strip() and not l.lstrip().startswith(b"//") for l in data.splitlines()):
        warn("%s: kit source %s is empty or comments-only; leaving %s untouched" % (fid, src, dst))
        return os.path.exists(pend)
    if not os.path.isdir(root):
        warn("%s: replica folder %s missing; nothing installed" % (fid, root))
        return os.path.exists(pend)
    if os.path.islink(dst):
        warn("%s: %s is a symlink; refusing to replace it" % (fid, dst))
        return os.path.exists(pend)

    if os.path.isfile(dst) and read_bytes(dst) == data:
        log("%s: %s already matches %s" % (fid, dst, src))
        return os.path.exists(pend)

    st = os.stat(dst) if os.path.exists(dst) else None
    # Temp name in Syncthing's own temp-file form so a concurrent scan ignores it.
    fd, tmp = tempfile.mkstemp(prefix=".syncthing.stignore.", suffix=".tmp", dir=root)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        if st is not None:
            os.chmod(tmp, stat.S_IMODE(st.st_mode))
            cur = os.stat(tmp)
            if (cur.st_uid, cur.st_gid) != (st.st_uid, st.st_gid):
                os.chown(tmp, st.st_uid, st.st_gid)  # same user normally; fails loudly otherwise
        else:
            os.chmod(tmp, DEFAULT_MODE)  # owner = syncthing (this service's user)
        # Mark the rescan as owed BEFORE the rename, so a crash in between is retried next run.
        with open(pend, "w") as fh:
            fh.write(fid + "\n")
        os.replace(tmp, dst)  # atomic within the same directory
        tmp = None
    finally:
        if tmp is not None and os.path.exists(tmp):
            os.unlink(tmp)
    if read_bytes(dst) != data:
        warn("%s: %s does not match %s after install" % (fid, dst, src))
    else:
        log("%s: installed %s from %s (%d bytes)" % (fid, dst, src, len(data)))
    return True


def api_key():
    key = ET.parse(CONFIG_XML).findtext(".//gui/apikey") or ""
    if not key:
        raise RuntimeError("config.xml has no gui apikey")
    return key


# Rescan handling (2026-12-08 fix 2). Syncthing's POST /rest/db/scan blocks until the scan has
# finished; box-home is large, so the old 30 s client timeout fired while the scan was still running
# and the unit failed. The POST now runs in a background thread (fire-and-forget). If it has not
# answered within SCAN_POST_WAIT, that counts as "accepted, scan running" and we confirm by polling
# GET /rest/db/status?folder=<id>: confirmed when the folder is scanning, or when its stateChanged
# moved past the value read before the POST and the folder is idle again (scan finished).
# Real errors (connection refused, HTTP 4xx/5xx) are failures. The pending marker is cleared only
# once the scan is confirmed.
SCAN_POST_WAIT = float(os.environ.get("BRS_SCAN_POST_WAIT", "10"))        # s to wait for the POST reply
SCAN_CONFIRM_WAIT = float(os.environ.get("BRS_SCAN_CONFIRM_WAIT", "120"))  # s to poll db/status
SCAN_POLL_INTERVAL = float(os.environ.get("BRS_SCAN_POLL_INTERVAL", "2"))
HTTP_TIMEOUT = 30  # per-request socket timeout for status reads and for the background POST


class ScanPost(threading.Thread):
    """POST /rest/db/scan in the background. result: None (no answer yet) | ("ok", code) | ("error", detail)."""

    def __init__(self, fid, key):
        super().__init__(daemon=True)
        self.fid = fid
        self.key = key
        self.result = None

    def run(self):
        url = API_BASE + "/rest/db/scan?folder=" + urllib.parse.quote(self.fid, safe="")
        req = urllib.request.Request(url, data=b"", method="POST", headers={"X-API-Key": self.key})
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT * 40) as resp:
                self.result = ("ok", resp.status) if 200 <= resp.status < 300 else ("error", "HTTP %s" % resp.status)
        except urllib.error.HTTPError as exc:
            self.result = ("error", "HTTP %s" % exc.code)
        except (socket.timeout, TimeoutError):
            self.result = ("timeout", "no reply")
        except urllib.error.URLError as exc:
            if isinstance(exc.reason, (socket.timeout, TimeoutError)):
                self.result = ("timeout", "no reply")
            else:
                self.result = ("error", exc.reason.__class__.__name__)
        except (http.client.HTTPException, OSError) as exc:
            self.result = ("error", exc.__class__.__name__)


def parse_ts(value):
    """Parse a Syncthing RFC3339 timestamp (nanosecond precision) to aware datetime, or None."""
    if not value or not isinstance(value, str):
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    # Trim fractional seconds to microseconds for datetime.fromisoformat.
    m = re.match(r"^(.*T\d\d:\d\d:\d\d)(\.\d+)?(.*)$", text)
    if m:
        frac = (m.group(2) or "")[:7]
        text = m.group(1) + frac + m.group(3)
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    if dt.year < 2000:  # Go zero time = never
        return None
    return dt


def moved_forward(before, after):
    b, a = parse_ts(before), parse_ts(after)
    return b is not None and a is not None and a > b


def _api_json(path, key):
    req = urllib.request.Request(API_BASE + path, headers={"X-API-Key": key})
    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
            return json.loads(resp.read().decode("utf-8") or "{}")
    except Exception:  # noqa: BLE001
        return None


def folder_status(fid, key):
    """Return (state, stateChanged) or (None, None) on failure."""
    d = _api_json("/rest/db/status?folder=" + urllib.parse.quote(fid, safe=""), key)
    if not isinstance(d, dict):
        return None, None
    return d.get("state"), d.get("stateChanged")


def folder_last_scan(fid, key):
    """Return lastScan for the folder from /rest/stats/folder, or None."""
    d = _api_json("/rest/stats/folder", key)
    if not isinstance(d, dict):
        return None
    entry = d.get(fid)
    if not isinstance(entry, dict):
        return None
    return entry.get("lastScan")


def rescan(fid, key):
    """Request a rescan and confirm it started or finished. Returns (confirmed, detail).

    Confirmed when any of:
      - the POST returns 2xx (Syncthing answers when the scan has finished);
      - db/status state is scanning / scan-waiting;
      - db/status stateChanged moved forward and the state is idle or syncing
        (box-home is often syncing because of search-index.db / dbsnap churn);
      - /rest/stats/folder lastScan moved forward, in any state.
    """
    before_state, before_changed = folder_status(fid, key)
    before_scan = folder_last_scan(fid, key)
    post = ScanPost(fid, key)
    post.start()
    post.join(SCAN_POST_WAIT)
    if post.result is not None and post.result[0] == "error":
        return False, "scan request failed (%s)" % post.result[1]
    if post.result is not None and post.result[0] == "ok":
        return True, "scan finished (HTTP %s)" % post.result[1]

    # No reply yet: fire-and-forget. Confirm through db/status and stats/folder.
    deadline = time.monotonic() + SCAN_CONFIRM_WAIT
    state = None
    while True:
        if post.result is not None:
            if post.result[0] == "ok":
                return True, "scan finished (HTTP %s)" % post.result[1]
            if post.result[0] == "error":
                return False, "scan request failed (%s)" % post.result[1]
            # background POST hit its own socket timeout: fall through to status polling
        state, changed = folder_status(fid, key)
        if state in ("scanning", "scan-waiting"):
            return True, "scan running (state=%s)" % state
        if state in ("idle", "syncing") and moved_forward(before_changed, changed):
            return True, "stateChanged moved forward (state=%s)" % state
        last_scan = folder_last_scan(fid, key)
        if moved_forward(before_scan, last_scan):
            return True, "lastScan moved forward (state=%s)" % state
        if time.monotonic() >= deadline:
            return False, "scan not confirmed within %ds (state=%s, before=%s)" % (
                SCAN_CONFIRM_WAIT, state, before_state)
        time.sleep(SCAN_POLL_INTERVAL)


def main():
    os.makedirs(RUN_DIR, exist_ok=True)
    os.makedirs(STATE_DIR, exist_ok=True)
    lock = open(os.path.join(RUN_DIR, "lock"), "w")
    fcntl.flock(lock, fcntl.LOCK_EX)  # serialize overlapping path-unit triggers

    owed = []
    for fid, name, root in PAIRS:
        try:
            if install(fid, os.path.join(SRC_DIR, name), root):
                owed.append(fid)
        except OSError as exc:
            warn("%s: install failed: %s" % (fid, exc.__class__.__name__ + ": " + str(exc.strerror)))

    if owed:
        try:
            key = api_key()
        except Exception as exc:  # noqa: BLE001
            warn("cannot read Syncthing API key (%s); rescans stay pending" % exc.__class__.__name__)
            return 1
        for fid in owed:
            confirmed, detail = rescan(fid, key)
            if confirmed:
                try:
                    os.unlink(pending_path(fid))
                except FileNotFoundError:
                    pass
                log("%s: rescan confirmed: %s" % (fid, detail))
            else:
                warn("%s: rescan not confirmed: %s; marker kept, will retry on next run" % (fid, detail))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
