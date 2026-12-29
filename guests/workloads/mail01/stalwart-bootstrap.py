# Apply the Stalwart objects that require a superuser, using a temporary
# recovery administrator that exists only in /run for this invocation.
import argparse
import base64
import fcntl
import json
import os
import secrets
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

URL = "http://127.0.0.1:8080"
SERVICE = "stalwart-mail"
DROP_DIR = "/run/systemd/system/stalwart-mail.service.d"
DROP = DROP_DIR + "/zz-mail01-stalwart-bootstrap.conf"
ENV_FILE = "/run/mail01-stalwart-bootstrap.env"
LOCK = "/run/mail01-stalwart-bootstrap.lock"
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
# Avoid sending local credentials through an HTTP proxy.
HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def say(message, error=False):
    print("stalwart-bootstrap: " + message, file=sys.stderr if error else sys.stdout, flush=True)


def run(args, timeout=120, env=None):
    p = subprocess.run(
        args, capture_output=True, text=True, stdin=subprocess.DEVNULL,
        timeout=timeout, env=env,
    )
    return p


def system(*args):
    p = run(list(args))
    if p.returncode:
        raise RuntimeError("command failed: " + " ".join(args) + ": " + p.stderr.strip())
    return p.stdout


def process_env():
    pid = system("systemctl", "show", "-p", "MainPID", "--value", SERVICE).strip()
    if not pid or pid == "0":
        return None
    with open("/proc/" + pid + "/environ", "rb") as f:
        return f.read().split(b"\0")


def recovery_entries(entries):
    return [e for e in (entries or []) if e.startswith(b"STALWART_RECOVERY_")]


def request(path, user=None, password=None):
    headers = {}
    if user is not None:
        raw = (user + ":" + password).encode()
        headers["Authorization"] = "Basic " + base64.b64encode(raw).decode()
    req = urllib.request.Request(URL + path, headers=headers)
    try:
        with HTTP.open(req, timeout=3) as r:
            if user is not None:
                # Stalwart also answers anonymous session requests with 200.
                session = json.load(r)
                if not session.get("username") or not session.get("primaryAccounts"):
                    return 401
            return r.status
    except urllib.error.HTTPError as e:
        e.close()
        return e.code
    except (urllib.error.URLError, OSError):
        return None


def wait_ready(user=None, password=None):
    for _ in range(90):
        if user is not None:
            if request("/jmap/session", user, password) == 200:
                return
        elif request("/healthz/live") == 200:
            return
        time.sleep(1)
    raise RuntimeError("Stalwart did not become ready at " + URL)


def create(path, content, created):
    # Block signals so ownership is recorded before an interruption is handled.
    old = signal.pthread_sigmask(signal.SIG_BLOCK, SIGNALS)
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        created.append(path)
        with os.fdopen(fd, "w") as f:
            f.write(content)
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, old)


def cleanup(paths):
    for sig in SIGNALS:
        signal.signal(sig, signal.SIG_IGN)
    errors = []
    for path in reversed(paths):
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
        except OSError as e:
            errors.append("could not remove " + path + ": " + str(e))
    # Always try to restart normally, even if one cleanup step fails.
    restarted = False
    try:
        system("systemctl", "daemon-reload")
        system("systemctl", "restart", SERVICE)
        restarted = True
    except Exception as e:
        errors.append(str(e))
    try:
        entries = process_env()
        if entries is not None and recovery_entries(entries):
            errors.append("running Stalwart still has STALWART_RECOVERY_* environment variables")
        elif entries is None:
            errors.append("Stalwart is not running after cleanup")
        if restarted:
            wait_ready()
            entries = process_env()
            if entries is None:
                errors.append("Stalwart is not running after cleanup")
            elif recovery_entries(entries):
                errors.append("running Stalwart still has STALWART_RECOVERY_* environment variables")
    except Exception as e:
        errors.append(str(e))
    if errors:
        raise RuntimeError("cleanup problem: " + "; ".join(dict.fromkeys(errors)))
    say("temporary recovery administrator removed; Stalwart restarted normally with no STALWART_RECOVERY_* environment variables.")


def interrupted(sig, _frame):
    raise InterruptedError("interrupted by signal " + signal.Signals(sig).name)


def main():
    parser = argparse.ArgumentParser(
        prog="mail01-stalwart-bootstrap",
        description="Apply mail01's superuser-only Stalwart configuration. "
        "Restarts stalwart-mail twice (before and after applying).",
    )
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument(
        "--update-apply-role", action="store_true",
        help="also apply the Mail01 Apply role declared in the everyday plan",
    )
    modes.add_argument(
        "--initialize", action="store_true",
        help="also apply the entire everyday plan (first boot or granting new user-role permissions)",
    )
    modes.add_argument(
        "--cleanup", action="store_true",
        help="remove credentials left by a forcibly killed run and restart Stalwart",
    )
    args = parser.parse_args()
    if os.geteuid() != 0:
        say("run as root, for example with sudo", error=True)
        return 1
    os.umask(0o077)

    lock_fd = os.open(LOCK, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(lock_fd)
        say("another bootstrap is already running", error=True)
        return 1

    try:
        if args.cleanup:
            leftover = [p for p in (ENV_FILE, DROP) if os.path.lexists(p)]
            if not leftover:
                say("no temporary bootstrap files found; nothing changed")
                return 0
            cleanup(leftover)
            return 0

        with open(BOOTSTRAP_PLAN) as f:
            plan = f.read()
        if args.update_apply_role:
            roles = []
            with open(EVERYDAY_PLAN) as f:
                for line in f:
                    if not line.strip():
                        continue
                    op = json.loads(line)
                    if op.get("object") == "Role" and "mail01-apply" in op.get("value", {}):
                        roles.append({
                            "@type": "upsert",
                            "object": "Role",
                            "matchOn": op["matchOn"],
                            "value": {"mail01-apply": op["value"]["mail01-apply"]},
                        })
            if len(roles) != 1:
                raise RuntimeError("expected exactly one Mail01 Apply role in " + EVERYDAY_PLAN)
            plan = json.dumps(roles[0], separators=(",", ":")) + "\n" + plan
        if args.initialize:
            with open(EVERYDAY_PLAN) as f:
                plan = plan.rstrip("\n") + "\n" + f.read()

        # Also avoid overlapping with manual recovery sessions using the older paths.
        legacy = (
            "/run/stalwart-temp-recovery-admin.env",
            DROP_DIR + "/zz-temp-recovery-admin.conf",
        )
        for path in (ENV_FILE, DROP, *legacy):
            if os.path.lexists(path):
                raise RuntimeError(path + " already exists; refusing to replace another temporary administrator")
        entries = process_env()
        if entries is None:
            raise RuntimeError(SERVICE + " is not running")
        if recovery_entries(entries):
            raise RuntimeError("Stalwart already has STALWART_RECOVERY_* environment variables; refusing to override them")

        user = "mail01-bootstrap-" + secrets.token_hex(8)
        password = secrets.token_hex(32)
        env = {k: v for k, v in os.environ.items() if not k.startswith("STALWART_")}
        env.update(STALWART_URL=URL, STALWART_USER=user, STALWART_PASSWORD=password)

        def cli(*cli_args):
            p = run(["stalwart-cli", "--no-color", "--url", URL, *cli_args], timeout=300, env=env)
            for stream, target in ((p.stdout, sys.stdout), (p.stderr, sys.stderr)):
                if stream:
                    target.write(stream.replace(password, "[REDACTED]"))
                    target.flush()
            if p.returncode:
                raise RuntimeError("stalwart-cli " + cli_args[0] + " failed")

        for sig in SIGNALS:
            signal.signal(sig, interrupted)
        created = []
        failed = False
        with tempfile.TemporaryDirectory(prefix="mail01-stalwart-bootstrap-", dir="/run") as tmp:
            plan_path = os.path.join(tmp, "plan.ndjson")
            with open(plan_path, "x") as f:
                f.write(plan)
            try:
                if not os.path.isdir(DROP_DIR):
                    os.makedirs(DROP_DIR, mode=0o755, exist_ok=True)
                    os.chmod(DROP_DIR, 0o755)
                create(ENV_FILE, "STALWART_RECOVERY_ADMIN=" + user + ":" + password + "\n", created)
                create(DROP, "[Service]\nEnvironmentFile=" + ENV_FILE + "\n", created)
                system("systemctl", "daemon-reload")
                system("systemctl", "restart", SERVICE)
                wait_ready()
                wait_ready(user, password)
                cli("apply", "--file", plan_path)
                cli("create", "Action/ReloadSettings", "--json", "{}")
            except Exception as e:
                failed = True
                for sig in SIGNALS:
                    signal.signal(sig, signal.SIG_IGN)
                say(str(e).replace(password, "[REDACTED]"), error=True)
            finally:
                for sig in SIGNALS:
                    signal.signal(sig, signal.SIG_IGN)
                if created:
                    try:
                        cleanup(created)
                    except Exception as e:
                        failed = True
                        say(str(e).replace(password, "[REDACTED]"), error=True)
        if failed:
            return 1
        say("bootstrap plan applied.")
        return 0
    except Exception as e:
        say(str(e), error=True)
        return 1
    finally:
        os.close(lock_fd)


if __name__ == "__main__":
    sys.exit(main())
