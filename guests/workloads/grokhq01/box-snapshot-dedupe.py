#!/usr/bin/env python3
"""Lossless hardlink deduplication of backup data.

Snapshots and Syncthing versions are separate domains. Live replica files are
never touched. Snapshot files with identical content, ownership, permissions
and xattrs may share an inode even if their mtimes differ; original mtimes are
recorded in each snapshot's .box-dedupe-mtimes.json.
"""
import collections
import hashlib
import json
import os
import re
import stat
import sys
import tempfile
import time

DST = os.environ.get("BOX_SNAPSHOT_DST", "/srv/box-snapshots")
SRC = os.environ.get("BOX_SNAPSHOT_SRC", "/srv/sync")
VERSIONS = [p for p in os.environ.get(
    "BOX_DEDUPE_VERSIONS",
    "/srv/sync/box-replica/home/.stversions:/srv/sync/box-replica/workspace/.stversions"
).split(":") if p]
CACHE = os.environ.get("BOX_DEDUPE_CACHE", "")
META = ".box-dedupe-mtimes.json"
MIN_SIZE = 16384

def err(msg):
    print("box-snapshot-dedupe: " + str(msg), file=sys.stderr)

def atomic_json(path, data):
    fd, tmp = tempfile.mkstemp(prefix=".box-dedupe-json-", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, separators=(",", ":"))
        os.replace(tmp, path)
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)

def load_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}

def snapshots():
    out = []
    if os.path.isdir(DST):
        for n in sorted(os.listdir(DST), reverse=True):
            p = os.path.join(DST, n)
            if re.fullmatch(r"20\d{6}-\d{4}", n) and os.path.isdir(p) and not os.path.islink(p):
                out.append(p)
    return out

def protected(name):
    low = name.lower()
    return ".kdbx" in low or low.endswith(".key") or name == META

def stable(s):
    return (s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_mode, s.st_uid, s.st_gid)

def xattrs(p):
    return tuple((n, os.getxattr(p, n, follow_symlinks=False).hex())
                 for n in sorted(os.listxattr(p, follow_symlinks=False)))

def no_symlink_parents(root, rel):
    cur = root
    for part in rel.split(os.sep)[:-1]:
        cur = os.path.join(cur, part)
        try:
            s = os.lstat(cur)
        except FileNotFoundError:
            return True
        if not stat.S_ISDIR(s.st_mode):
            return False
    return True

def preseed(prev, tmp):
    """Hardlink previous snapshot files whose content is unchanged but whose
    shared inode has a different mtime. Returns by writing the new sidecar."""
    os.mkdir(tmp, 0o700)
    carried = {}
    if not prev:
        return
    old = load_json(os.path.join(prev, META))
    for rel, info in old.items():
        try:
            if os.path.isabs(rel) or ".." in rel.split(os.sep):
                continue
            src = os.path.join(SRC, rel)
            previous = os.path.join(prev, rel)
            dst = os.path.join(tmp, rel)
            if not no_symlink_parents(SRC, rel) or not no_symlink_parents(prev, rel):
                continue
            s = os.lstat(src)
            p = os.lstat(previous)
            if not stat.S_ISREG(s.st_mode) or not stat.S_ISREG(p.st_mode):
                continue
            if p.st_ino != info["ino"] or p.st_size != info["size"]:
                continue
            if (s.st_size, s.st_mtime_ns, s.st_mode, s.st_uid, s.st_gid) != (
                info["size"], info["mtime"], p.st_mode, p.st_uid, p.st_gid):
                continue
            os.makedirs(os.path.dirname(dst), mode=0o700, exist_ok=True)
            os.link(previous, dst, follow_symlinks=False)
            carried[rel] = info
        except FileNotFoundError:
            continue
    if carried:
        atomic_json(os.path.join(tmp, META), carried)
    print(f"box-snapshot-dedupe: prelinked {len(carried)} unchanged files")

def equal(a, b):
    fa = os.open(a, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        fb = os.open(b, os.O_RDONLY | os.O_NOFOLLOW)
    except BaseException:
        os.close(fa)
        raise
    with os.fdopen(fa, "rb") as x, os.fdopen(fb, "rb") as y:
        while True:
            bx = x.read(1024 * 1024)
            by = y.read(1024 * 1024)
            if bx != by:
                return False
            if not bx:
                return True

def dedupe(domain, dry=False):
    start = time.time()
    roots = snapshots() if domain == "snapshots" else [
        p for p in VERSIONS if os.path.isdir(p) and not os.path.islink(p)]
    cache = {}
    if CACHE:
        try:
            cache = load_json(CACHE)
        except (OSError, ValueError):
            cache = {}
    newcache = {}
    maps = {}
    if domain == "snapshots":
        for root in roots:
            # A corrupt sidecar must stop the run rather than lose metadata.
            maps[root] = load_json(os.path.join(root, META))

    groups = collections.defaultdict(lambda: collections.defaultdict(list))
    errors = 0
    for root in roots:
        for base, dirs, files in os.walk(root, followlinks=False):
            dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(base, d))]
            for name in files:
                if protected(name):
                    continue
                p = os.path.join(base, name)
                try:
                    s = os.lstat(p)
                    if not stat.S_ISREG(s.st_mode) or s.st_size < MIN_SIZE:
                        continue
                    if name.startswith(".box-dedupe-link-"):
                        if not dry:
                            os.unlink(p)
                        continue
                    key = [s.st_dev, s.st_size, s.st_mode, s.st_uid, s.st_gid]
                    if domain == "versions":
                        key.append(s.st_mtime_ns)
                    groups[tuple(key)][(s.st_dev, s.st_ino)].append((p, root, s))
                except FileNotFoundError:
                    continue
                except OSError as e:
                    errors += 1
                    err(e)

    def digest(p, s):
        k = f"{s.st_dev}:{s.st_ino}"
        sig = [s.st_size, s.st_mtime_ns]
        e = cache.get(k)
        if e and e[0] == sig:
            val = e[1]
        else:
            h = hashlib.blake2b(digest_size=20)
            fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW)
            with os.fdopen(fd, "rb") as f:
                for b in iter(lambda: f.read(1024 * 1024), b""):
                    h.update(b)
            val = h.hexdigest()
        newcache[k] = [sig, val]
        return val

    saved = 0
    count = 0
    pending_meta = collections.defaultdict(dict)

    def original(root, p, s):
        if domain == "snapshots":
            rel = os.path.relpath(p, root)
            m = maps[root].get(rel)
            if m and m["ino"] == s.st_ino and m["size"] == s.st_size:
                return m["mtime"]
        return s.st_mtime_ns

    # Planning phase: decide replacements, then persist metadata before changing
    # any snapshot. Each metadata entry records the intended canonical inode.
    plan = []
    for key, inodes in groups.items():
        if len(inodes) < 2:
            continue
        hashes = collections.defaultdict(list)
        for ik, paths in inodes.items():
            p, root, s = paths[0]
            try:
                hashes[(digest(p, s), xattrs(p))].append(paths)
            except OSError:
                errors += 1
        for same in hashes.values():
            if len(same) < 2:
                continue
            # Avoid exceeding the ext4 hardlink limit by splitting large groups.
            chunks = []
            chunk = []
            links = 0
            for paths in same:
                if chunk and links + len(paths) > 30000:
                    chunks.append(chunk)
                    chunk = []
                    links = 0
                chunk.append(paths)
                links += len(paths)
            if chunk:
                chunks.append(chunk)
            for chunk in chunks:
                canonical = chunk[0]
                for target in chunk[1:]:
                    plan.append((canonical, target))

    if dry:
        for canonical, target in plan:
            s = target[0][2]
            if s.st_nlink == len(target):
                saved += s.st_blocks * 512
            count += 1
        print(f"box-snapshot-dedupe: dry-run {domain}: {count} duplicates, {saved / 2**20:.1f} MiB, errors={errors}")
        return

    # Write metadata ahead of replacement. Keep a list of valid inodes so an
    # interrupted run can still recover either the old or the new inode.
    if domain == "snapshots":
        for canonical, target in plan:
            c = canonical[0][2]
            for p, root, s in target:
                rel = os.path.relpath(p, root)
                mtime = original(root, p, s)
                if mtime != c.st_mtime_ns:
                    maps[root][rel] = {
                        "ino": c.st_ino, "size": s.st_size, "mtime": mtime,
                        "previous_ino": s.st_ino,
                    }
        for root in roots:
            if maps[root]:
                atomic_json(os.path.join(root, META), maps[root])

    for canonical, target in plan:
        cp, croot, cs = canonical[0]
        changed = False
        try:
            # Canonical may itself have... no: canonical files are never replaced.
            if stable(os.lstat(cp)) != stable(cs):
                continue
            tp, troot, ts = target[0]
            if stable(os.lstat(tp)) != stable(ts):
                continue
            if not equal(cp, tp):
                continue
            for p, root, s in target:
                cur = os.lstat(p)
                if stable(cur) != stable(s):
                    continue
                parent = os.path.dirname(p)
                tmp = os.path.join(parent, f".box-dedupe-link-{os.getpid()}-{os.urandom(6).hex()}")
                try:
                    os.link(cp, tmp, follow_symlinks=False)
                    os.replace(tmp, p)
                    changed = True
                finally:
                    if os.path.lexists(tmp):
                        os.unlink(tmp)
            if changed:
                count += 1
                # Count only if no other links keep the old inode alive.
                if ts.st_nlink == len(target):
                    saved += ts.st_blocks * 512
        except OSError as e:
            errors += 1
            err(e)

    if domain == "snapshots":
        for root in roots:
            clean = {}
            for rel, m in maps[root].items():
                p = os.path.join(root, rel)
                try:
                    s = os.lstat(p)
                except FileNotFoundError:
                    continue
                if not stat.S_ISREG(s.st_mode) or s.st_size != m["size"]:
                    continue
                if s.st_ino in (m["ino"], m.get("previous_ino")) and s.st_mtime_ns != m["mtime"]:
                    clean[rel] = {"ino": s.st_ino, "size": s.st_size, "mtime": m["mtime"]}
            mp = os.path.join(root, META)
            if clean:
                atomic_json(mp, clean)
            elif os.path.lexists(mp):
                os.unlink(mp)

    if CACHE:
        try:
            os.makedirs(os.path.dirname(CACHE), exist_ok=True)
            atomic_json(CACHE, newcache)
        except OSError as e:
            err(f"cache not saved: {e}")

    print(f"box-snapshot-dedupe: {domain}: {count} duplicates, {saved / 2**20:.1f} MiB saved, "
          f"errors={errors}, {time.time() - start:.1f}s")

if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "preseed":
        preseed(sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] != "-" else "", sys.argv[3])
    elif len(sys.argv) >= 2 and sys.argv[1] in ("snapshots", "versions"):
        dedupe(sys.argv[1], "--dry-run" in sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "restore-mtimes":
        # copy a snapshot first; run this on the restored copy.
        snapshot, restored = sys.argv[2], sys.argv[3]
        real = os.path.realpath(restored)
        if real == os.path.realpath(DST) or real.startswith(os.path.realpath(DST) + os.sep):
            sys.exit("restore-mtimes must be run on a separate restored copy")
        data = load_json(os.path.join(snapshot, META))
        for rel, m in data.items():
            if os.path.isabs(rel) or ".." in rel.split(os.sep):
                sys.exit("invalid metadata path")
            p = os.path.join(restored, rel)
            s = os.lstat(p)
            original = os.lstat(os.path.join(snapshot, rel))
            if (s.st_dev, s.st_ino) == (original.st_dev, original.st_ino):
                sys.exit("restored file is hardlinked to the snapshot: " + p)
            if s.st_nlink > 1:
                # Split hardlinks preserved by the restore so each path gets its own time.
                import shutil
                fd, tmp = tempfile.mkstemp(prefix=".restore-", dir=os.path.dirname(p))
                os.close(fd)
                try:
                    shutil.copy2(p, tmp)
                    os.chown(tmp, s.st_uid, s.st_gid)
                    for attr, value in xattrs(p):
                        os.setxattr(tmp, attr, bytes.fromhex(value))
                    os.utime(tmp, ns=(s.st_atime_ns, m["mtime"]))
                    os.replace(tmp, p)
                finally:
                    if os.path.lexists(tmp):
                        os.unlink(tmp)
            else:
                os.utime(p, ns=(s.st_atime_ns, m["mtime"]), follow_symlinks=False)
    else:
        sys.exit("usage: box-snapshot-dedupe.py snapshots|versions [--dry-run] | preseed PREV TMP | restore-mtimes SNAPSHOT RESTORED")
