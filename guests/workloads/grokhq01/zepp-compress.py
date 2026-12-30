#!/usr/bin/env python3
"""Compress older Zepp JSON/CSV exports losslessly; keep the newest day plain."""
import fcntl
import gzip
import hashlib
import os
import re
import stat
import sys
import tempfile

ROOT = os.environ.get("ZEPPBRIDGE_EXPORT_ROOT", "/srv/sync/health/zepp")

def hash_stream(f):
    h = hashlib.sha256()
    for b in iter(lambda: f.read(1024 * 1024), b""):
        h.update(b)
    return h.digest()

def sig(s):
    return (s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns)

def save_metadata(tmp, s):
    cur = os.stat(tmp)
    if (cur.st_uid, cur.st_gid) != (s.st_uid, s.st_gid):
        os.chown(tmp, s.st_uid, s.st_gid)
    os.chmod(tmp, stat.S_IMODE(s.st_mode))
    os.utime(tmp, ns=(s.st_atime_ns, s.st_mtime_ns))

def convert(src, dst, s, compress):
    fd, tmp = tempfile.mkstemp(prefix=".zepp-compress-", dir=os.path.dirname(src))
    try:
        with os.fdopen(fd, "wb") as raw:
            srcfd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW)
            with os.fdopen(srcfd, "rb") as base:
                inp = base if compress else gzip.GzipFile(fileobj=base, mode="rb")
                out = gzip.GzipFile(filename=os.path.basename(src), mode="wb", fileobj=raw,
                                    compresslevel=6, mtime=int(s.st_mtime)) if compress else raw
                h = hashlib.sha256()
                for b in iter(lambda: inp.read(1024 * 1024), b""):
                    h.update(b)
                    out.write(b)
                if compress:
                    out.close()
            raw.flush()
            os.fsync(raw.fileno())
        if compress:
            with gzip.open(tmp, "rb") as f:
                verified = hash_stream(f)
        else:
            with open(tmp, "rb") as f:
                verified = hash_stream(f)
        if verified != h.digest():
            raise RuntimeError("verification failed: " + src)
        if os.path.lexists(dst):
            ds = os.lstat(dst)
            if not stat.S_ISREG(ds.st_mode):
                raise RuntimeError("unexpected destination: " + dst)
            # Both exist after an interrupted run, or an older export was rewritten.
            # The source selected by the caller is authoritative.
        save_metadata(tmp, s)
        if sig(os.lstat(src)) != sig(s):
            raise RuntimeError("source changed during conversion: " + src)
        os.replace(tmp, dst)
        if sig(os.lstat(src)) != sig(s):
            raise RuntimeError("source changed before removal: " + src)
        os.unlink(src)
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)

def main():
    if not os.path.isdir(ROOT) or os.path.islink(ROOT):
        sys.exit("zepp-compress: invalid export root")
    lockfd = os.open(ROOT, os.O_RDONLY | os.O_DIRECTORY)
    fcntl.flock(lockfd, fcntl.LOCK_EX)
    days = []
    for n in sorted(os.listdir(ROOT)):
        p = os.path.join(ROOT, n)
        if re.fullmatch(r"\d{4}-\d{2}-\d{2}", n) and os.path.isdir(p) and not os.path.islink(p):
            days.append(n)
    if not days:
        return
    newest = days[-1]
    errors = 0
    saved = 0
    count = 0
    for day in days:
        d = os.path.join(ROOT, day)
        for name in ("export.json", "export.csv"):
            plain = os.path.join(d, name)
            packed = plain + ".gz"
            try:
                if day == newest:
                    if not os.path.lexists(plain) and os.path.lexists(packed):
                        s = os.lstat(packed)
                        if not stat.S_ISREG(s.st_mode):
                            raise RuntimeError("unexpected file: " + packed)
                        convert(packed, plain, s, False)
                        print("zepp-compress: restored " + plain)
                    continue
                if not os.path.lexists(plain):
                    continue
                s = os.lstat(plain)
                if not stat.S_ISREG(s.st_mode):
                    raise RuntimeError("unexpected file: " + plain)
                convert(plain, packed, s, True)
                saved += s.st_blocks * 512 - os.stat(packed).st_blocks * 512
                count += 1
                print("zepp-compress: compressed and verified " + plain)
            except Exception as e:
                errors += 1
                print("zepp-compress: " + str(e), file=sys.stderr)
    print(f"zepp-compress: newest day {newest}; {count} files compressed; "
          f"{saved / 2**20:.1f} MiB saved; errors={errors}")
    if errors:
        sys.exit(1)

if __name__ == "__main__":
    main()
