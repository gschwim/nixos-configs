# Install and activate info@'s delivery Sieve script on the info@ group account.
# Runs as part of mail01-stalwart-apply. Signs in as the migration master
# account (password from agenix, never printed) through ted@, a member of the
# info@ group, which can manage the group's scripts. Idempotent: does nothing
# when the stored script already matches the declared file and is active.
import base64
import json
import os
import sys
import urllib.error
import urllib.request

URL = os.environ.get("STALWART_URL", "http://127.0.0.1:8080")
PW_FILE = os.environ.get("MIGRATE_PW_FILE", "/run/agenix/mail01-migrate-password")
SCRIPT_FILE = os.environ.get("INFO_SIEVE_FILE", "/etc/stalwart-mail/info-forward.sieve")
SCRIPT_NAME = "info-forward"
MEMBER = "ted@scottsdaleflyingclub.org"
GROUP = "info@scottsdaleflyingclub.org"
USING = ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:sieve"]


def die(msg):
    print("info-sieve-apply: " + msg, file=sys.stderr)
    sys.exit(1)


with open(PW_FILE) as f:
    pw = f.read().strip()
if not pw:
    die(PW_FILE + " is empty")
AUTH = "Basic " + base64.b64encode(f"{MEMBER}%mail01-migrate@bitrail.com:{pw}".encode()).decode()


def req(method, path, data=None, ctype="application/json"):
    r = urllib.request.Request(URL + path, data=data, method=method,
                               headers={"Authorization": AUTH, "Content-Type": ctype})
    try:
        with urllib.request.urlopen(r, timeout=60) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as e:
        die(f"{method} {path}: HTTP {e.code}")


def jmap(calls):
    out = req("POST", "/jmap/", json.dumps({"using": USING, "methodCalls": calls}).encode())
    for mr in out["methodResponses"]:
        if mr[0] == "error":
            die("JMAP error: " + json.dumps(mr[1]))
    return [mr[1] for mr in out["methodResponses"]]


session = req("GET", "/jmap/session")
gid = next((k for k, v in session["accounts"].items() if v.get("name", "").lower() == GROUP), None)
if gid is None:
    die(GROUP + " is not visible to " + MEMBER)

with open(SCRIPT_FILE, "rb") as f:
    want = f.read()

scripts = jmap([["SieveScript/get", {"accountId": gid, "ids": None}, "g"]])[0]["list"]
mine = [s for s in scripts if s.get("name") == SCRIPT_NAME]
others_active = [s["name"] for s in scripts if s.get("isActive") and s.get("name") != SCRIPT_NAME]
if others_active:
    die("another script is active on " + GROUP + ": " + ", ".join(others_active) + "; not changing it")

if len(mine) > 1:
    die("more than one script named " + SCRIPT_NAME)

if mine:
    sid = mine[0]["id"]
    blob = mine[0]["blobId"]
    have = urllib.request.urlopen(urllib.request.Request(
        f"{URL}/jmap/download/{gid}/{blob}/{SCRIPT_NAME}.sieve",
        headers={"Authorization": AUTH}), timeout=60).read()
    if have == want and mine[0].get("isActive"):
        print("info-sieve-apply: info@ Sieve script already current and active")
        sys.exit(0)
    if have != want:
        up = req("POST", f"/jmap/upload/{gid}/", want, "application/sieve")
        res = jmap([["SieveScript/set", {"accountId": gid, "update": {sid: {"blobId": up["blobId"]}},
                                         "onSuccessActivateScript": sid}, "s"]])[0]
        if res.get("notUpdated"):
            die("update failed: " + json.dumps(res["notUpdated"]))
        print("info-sieve-apply: info@ Sieve script updated and activated")
        sys.exit(0)
    res = jmap([["SieveScript/set", {"accountId": gid, "onSuccessActivateScript": sid}, "s"]])[0]
    print("info-sieve-apply: info@ Sieve script activated")
    sys.exit(0)

up = req("POST", f"/jmap/upload/{gid}/", want, "application/sieve")
res = jmap([["SieveScript/set", {"accountId": gid,
                                 "create": {"new": {"name": SCRIPT_NAME, "blobId": up["blobId"]}},
                                 "onSuccessActivateScript": "#new"}, "s"]])[0]
if res.get("notCreated"):
    die("create failed: " + json.dumps(res["notCreated"]))
print("info-sieve-apply: info@ Sieve script created and activated")
