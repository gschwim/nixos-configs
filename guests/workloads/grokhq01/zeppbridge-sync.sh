#!/usr/bin/env bash
# ZeppBridge sync + dated export for Doc. Runs as user zepp.
# The NixOS module reads this file via builtins.readFile.
set -euo pipefail

DATA_DIR="${ZEPPBRIDGE_DATA_DIR:-/var/lib/zeppbridge/data}"
STATE_DIR="${ZEPPBRIDGE_STATE_DIR:-/var/lib/zeppbridge}"
OUT_ROOT="${ZEPPBRIDGE_EXPORT_ROOT:-/srv/sync/health/zepp}"
CLI="${ZEPPBRIDGE_CLI:-zeppbridge-cli}"
TOKEN_ENV="${ZEPPBRIDGE_TOKEN_ENV:-${STATE_DIR}/token.env}"
MARKER="${STATE_DIR}/initial-history.done"
DAY="$(date +%F)"
OUT="${OUT_ROOT}/${DAY}"

umask 027
# Parents are created by systemd-tmpfiles. Do not mkdir the dated export
# directory until the cloud pull succeeds, so a failed run cannot leave an
# empty date folder.
[[ -d "$DATA_DIR" ]] || { echo "zeppbridge-sync: missing data dir $DATA_DIR" >&2; exit 1; }
[[ -d "$OUT_ROOT" ]] || { echo "zeppbridge-sync: missing export root $OUT_ROOT" >&2; exit 1; }
export ZEPPBRIDGE_DATA_DIR="$DATA_DIR"
export ZEPPBRIDGE_CREDENTIAL_STORE="${ZEPPBRIDGE_CREDENTIAL_STORE:-env}"

# Reuse the ~30-day app token until it is near expiry or a sync is rejected.
# A re_login with app_name=com.huami.midong evicts the phone's Zepp session
# (one slot per app_name). When a refresh is actually required, use
# com.huami.webapp and a stable device_id that is not the phone. At most one
# re_login per run. Never logs token values.
refresh_app_token() {
  local force="${1:-}"
  if [[ ! -r "$TOKEN_ENV" ]]; then
    echo "zeppbridge-sync: no token.env; cannot refresh" >&2
    return 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "$TOKEN_ENV"
  set +a
  if [[ -z "${ZEPPBRIDGE_LOGIN_TOKEN:-}" ]]; then
    if [[ "$force" == "force" ]]; then
      echo "zeppbridge-sync: no ZEPPBRIDGE_LOGIN_TOKEN; cannot re_login" >&2
      return 1
    fi
    echo "zeppbridge-sync: no ZEPPBRIDGE_LOGIN_TOKEN; reusing existing app token"
    return 0
  fi
  if ! python3 - "$TOKEN_ENV" "$force" <<'PY'
import json, os, sys, time, urllib.parse, urllib.request, pathlib, tempfile, hashlib

path = pathlib.Path(sys.argv[1])
force = sys.argv[2] == "force"
# 3-day headroom on the usual 30-day app_ttl.
HEADROOM_S = 3 * 24 * 3600
DEFAULT_APP_TTL = 2592000
LOGIN_APP_NAME = "com.huami.webapp"
# Stable androidid for this host; not the phone, not the all-zero default.
STABLE_DEVICE_ID = hashlib.sha256(b"zeppbridge-grokhq01").hexdigest()[:16]

def load_vals(text):
    vals = {}
    for line in text.splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        vals[key] = value
    return vals

def write_vals(path, vals):
    fd, tmp = tempfile.mkstemp(prefix="token.env.", dir=str(path.parent))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as handle:
            for key, value in vals.items():
                handle.write(f"{key}={value}\n")
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise

raw = path.read_text()
vals = load_vals(raw)
mtime = int(path.stat().st_mtime)
changed = False

device_id = vals.get("ZEPPBRIDGE_DEVICE_ID") or ""
if not device_id or device_id == "00:00:00:00:00:00":
    vals["ZEPPBRIDGE_DEVICE_ID"] = STABLE_DEVICE_ID
    device_id = STABLE_DEVICE_ID
    changed = True

if not vals.get("ZEPPBRIDGE_APP_TOKEN_REFRESHED_AT"):
    vals["ZEPPBRIDGE_APP_TOKEN_REFRESHED_AT"] = str(mtime)
    changed = True
if not vals.get("ZEPPBRIDGE_APP_TTL"):
    vals["ZEPPBRIDGE_APP_TTL"] = str(DEFAULT_APP_TTL)
    changed = True
vals["ZEPPBRIDGE_LOGIN_APP_NAME"] = LOGIN_APP_NAME
if changed:
    write_vals(path, vals)

login = vals.get("ZEPPBRIDGE_LOGIN_TOKEN") or ""
app_token = vals.get("ZEPPBRIDGE_APP_TOKEN") or ""
if not login:
    print("zeppbridge-sync: no login token in token.env", file=sys.stderr)
    sys.exit(1)

try:
    refreshed_at = int(vals["ZEPPBRIDGE_APP_TOKEN_REFRESHED_AT"])
    app_ttl = int(vals.get("ZEPPBRIDGE_APP_TTL") or DEFAULT_APP_TTL)
except ValueError:
    refreshed_at = mtime
    app_ttl = DEFAULT_APP_TTL

now = int(time.time())
age = max(0, now - refreshed_at)
remaining = app_ttl - age
need = force or not app_token or remaining <= HEADROOM_S

if not need:
    print(
        f"zeppbridge-sync: reusing app token "
        f"(age_s={age} ttl_s={app_ttl} remaining_s={remaining} "
        f"login_app={LOGIN_APP_NAME})"
    )
    sys.exit(0)

if force:
    reason = "sync_auth_rejected"
elif not app_token:
    reason = "missing_app_token"
else:
    reason = "near_expiry"

print(
    f"zeppbridge-sync: re_login as {LOGIN_APP_NAME} "
    f"(reason={reason} remaining_s={remaining})",
    file=sys.stderr,
)

payload = urllib.parse.urlencode({
    "login_token": login,
    "app_name": LOGIN_APP_NAME,
    "device_id_type": "androidid",
    "device_id": device_id,
    "device_model": "android_phone",
}).encode()
request = urllib.request.Request(
    "https://account.zepp.com/v1/client/re_login",
    data=payload,
    method="POST",
    headers={
        "User-Agent": "Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0",
        "app_name": LOGIN_APP_NAME,
        "appname": LOGIN_APP_NAME,
        "origin": "https://user.zepp.com",
        "referer": "https://user.zepp.com/",
        "Accept": "application/json",
        "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
    },
)
try:
    with urllib.request.urlopen(request, timeout=20) as resp:
        status = resp.status
        body = resp.read()
except urllib.error.HTTPError as error:
    print(f"zeppbridge-sync: token refresh HTTP {error.code}", file=sys.stderr)
    sys.exit(1)
except Exception as error:
    print(f"zeppbridge-sync: token refresh error {type(error).__name__}", file=sys.stderr)
    sys.exit(1)
data = json.loads(body)
info = data.get("token_info") or {}
if data.get("result") != "ok" or not info.get("app_token") or not info.get("login_token"):
    print(
        f"zeppbridge-sync: token refresh rejected "
        f"result={data.get('result')!r} http={status} app={LOGIN_APP_NAME}",
        file=sys.stderr,
    )
    sys.exit(1)

vals["ZEPPBRIDGE_APP_TOKEN"] = info["app_token"]
vals["ZEPPBRIDGE_LOGIN_TOKEN"] = info["login_token"]
vals["ZEPPBRIDGE_APP_TOKEN_REFRESHED_AT"] = str(now)
if info.get("app_ttl"):
    vals["ZEPPBRIDGE_APP_TTL"] = str(info["app_ttl"])
vals["ZEPPBRIDGE_DEVICE_ID"] = device_id
vals["ZEPPBRIDGE_LOGIN_APP_NAME"] = LOGIN_APP_NAME
write_vals(path, vals)
print(
    f"zeppbridge-sync: refreshed app token via {LOGIN_APP_NAME} "
    f"(app_ttl={info.get('app_ttl')} ttl={info.get('ttl')})"
)
PY
  then
    return 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "$TOKEN_ENV"
  set +a
  return 0
}

run_cloud_sync() {
  # Keep errexit off through return: a non-zero `return` with set -e
  # aborts the whole script and would skip the single allowed re_login.
  set +e
  if [[ ! -f "$MARKER" ]]; then
    echo "zeppbridge-sync: first-run / incomplete history backfill (mode=history days=3650)"
    "$CLI" sync --mode history --days 3650 --max-chunks 24 --json
    rc=$?
    case "$rc" in
      0) touch "$MARKER"; echo "zeppbridge-sync: history coverage complete; marker written" ;;
      4) echo "zeppbridge-sync: history run incomplete/busy (rc=$rc); will export what we have and resume next timer" ;;
      3) echo "zeppbridge-sync: not authenticated (rc=3)" >&2 ;;
      8) echo "zeppbridge-sync: history sync failed rc=8 (auth expired)" >&2 ;;
      *) echo "zeppbridge-sync: history sync failed rc=$rc" >&2 ;;
    esac
    return "$rc"
  fi

  echo "zeppbridge-sync: incremental"
  "$CLI" sync --mode incremental --json
  rc=$?
  case "$rc" in
    0|4) ;;
    3) echo "zeppbridge-sync: not authenticated (rc=3)" >&2 ;;
    8) echo "zeppbridge-sync: incremental sync failed rc=8 (auth expired)" >&2 ;;
    *) echo "zeppbridge-sync: incremental sync failed rc=$rc" >&2 ;;
  esac
  return "$rc"
}

# Only re_login if the current app token is missing or near expiry.
if ! refresh_app_token; then
  echo "zeppbridge-sync: scheduled token refresh failed; will try existing app token once" >&2
fi

set +e
run_cloud_sync
sync_rc=$?
set -e

if [[ "$sync_rc" -eq 3 || "$sync_rc" -eq 8 ]]; then
  echo "zeppbridge-sync: sync auth failed rc=$sync_rc; attempting one re_login as com.huami.webapp" >&2
  if ! refresh_app_token force; then
    echo "zeppbridge-sync: re_login failed after auth error; not retrying midong (would log out the phone)" >&2
    exit "$sync_rc"
  fi
  set +e
  run_cloud_sync
  sync_rc=$?
  set -e
  if [[ "$sync_rc" -eq 3 || "$sync_rc" -eq 8 ]]; then
    echo "zeppbridge-sync: sync still unauthenticated after one re_login (rc=$sync_rc)" >&2
    exit "$sync_rc"
  fi
fi

if [[ "$sync_rc" -ne 0 && "$sync_rc" -ne 4 ]]; then
  exit "$sync_rc"
fi

mkdir -p "$OUT/fit"
chmod 2770 "$OUT" || true

FROM="$(date -d '90 days ago' +%F)"
TO="$DAY"
TYPES="heart_rate,hrv,hrv_rmssd,respiratory_rate,pai,lactate_threshold,daily_activity,sleep,workouts,recovery,steps,spo2,stress,training_load,vo2max,weight,food,blood_pressure"

set +e
"$CLI" export --format json --from "$FROM" --to "$TO" --types "$TYPES" --detail full \
  --out "$OUT/export.json"
json_rc=$?
"$CLI" export --format csv --from "$FROM" --to "$TO" --types "$TYPES" \
  --out "$OUT/export.csv"
csv_rc=$?
"$CLI" export --format fit --from "$FROM" --to "$TO" --out "$OUT/fit"
fit_rc=$?
set -e

chmod -R g+rX "$OUT" 2>/dev/null || true

if [[ "$json_rc" -ne 0 || "$csv_rc" -ne 0 || ! -s "$OUT/export.json" || ! -s "$OUT/export.csv" ]]; then
  echo "zeppbridge-sync: export failed json_rc=$json_rc csv_rc=$csv_rc fit_rc=$fit_rc" >&2
  if [[ ! -s "$OUT/export.json" && ! -s "$OUT/export.csv" ]]; then
    rmdir "$OUT/fit" 2>/dev/null || true
    rm -f "$OUT/export.json" "$OUT/export.csv"
    rmdir "$OUT" 2>/dev/null || true
  fi
  exit 1
fi

echo "zeppbridge-sync: exports under $OUT (fit_rc=$fit_rc)"

# Retention (2026-12-19, Greg: clean up grokhq01 disk instead of expanding it):
# keep only the latest 7 dated YYYY-MM-DD export folders under OUT_ROOT.
# Only immediate subdirectories whose name is strictly YYYY-MM-DD are ever
# considered; anything else in OUT_ROOT is left alone. A prune failure is
# logged but does not fail the sync.
prune_old_exports() {
  local keep=7
  local -a dated=() old=()
  local name
  while IFS= read -r name; do
    [[ "$name" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
    [[ -d "$OUT_ROOT/$name" && ! -L "$OUT_ROOT/$name" ]] || continue
    dated+=("$name")
  done < <(find "$OUT_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort)
  if (( ${#dated[@]} <= keep )); then
    echo "zeppbridge-sync: retention: ${#dated[@]} dated folder(s), nothing to prune (keep $keep)"
    return 0
  fi
  old=("${dated[@]:0:${#dated[@]}-keep}")
  for name in "${old[@]}"; do
    [[ "$name" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "zeppbridge-sync: retention: refusing unexpected name $name" >&2; continue; }
    if rm -rf --one-file-system -- "${OUT_ROOT:?}/$name"; then
      echo "zeppbridge-sync: retention: pruned $OUT_ROOT/$name"
    else
      echo "zeppbridge-sync: retention: failed to prune $OUT_ROOT/$name" >&2
    fi
  done
  echo "zeppbridge-sync: retention: pruned ${#old[@]} folder(s); kept ${dated[*]: -keep}"
}
prune_old_exports || echo "zeppbridge-sync: retention prune failed (ignored)" >&2
