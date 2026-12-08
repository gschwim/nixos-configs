# box-replica-stignore: install the box-recovery kit .stignore copies into the grokhq01 replica
# folders and ask Syncthing to rescan a folder whose .stignore changed.
# Runs as the syncthing user from box-replica-stignore.service (boot/activation + kit-change path unit).
# Never prints the Syncthing API key. Never writes anything under the kit source directory.
import fcntl
import os
import shutil
import stat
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


def rescan(fid, key):
    url = API_BASE + "/rest/db/scan?folder=" + urllib.parse.quote(fid, safe="")
    req = urllib.request.Request(url, data=b"", method="POST", headers={"X-API-Key": key})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return 200 <= resp.status < 300, resp.status
    except urllib.error.HTTPError as exc:
        return False, exc.code
    except Exception as exc:  # noqa: BLE001
        return False, exc.__class__.__name__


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
            ok, detail = rescan(fid, key)
            if ok:
                try:
                    os.unlink(pending_path(fid))
                except FileNotFoundError:
                    pass
                log("%s: rescan requested (HTTP %s)" % (fid, detail))
            else:
                warn("%s: rescan failed (%s); will retry on next run" % (fid, detail))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
