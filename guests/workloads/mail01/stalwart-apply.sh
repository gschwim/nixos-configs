# Apply the mail01 Stalwart plan (listeners, Elasticsearch via the fuzzy
# proxy, local Domain upserts, split-domain relay through zimbra01).
# Idempotent. Credentials stay in a mode-600 file outside the Nix store.
set -euo pipefail

CRED_FILE="${STALWART_ADMIN_FILE:-/var/lib/stalwart-mail/secrets/admin}"
PLAN_FILE="${STALWART_PLAN_FILE:-/etc/stalwart-mail/plan.ndjson}"
URL="${STALWART_URL:-http://127.0.0.1:8080}"

die() { echo "stalwart-apply: $*" >&2; exit 1; }

[ -r "$CRED_FILE" ] || die "missing $CRED_FILE (mode 600, user:password; never commit)"
[ -r "$PLAN_FILE" ] || die "missing $PLAN_FILE"

cred="$(tr -d '\n' < "$CRED_FILE")"
user="${cred%%:*}"
pass="${cred#*:}"
if [ -z "$user" ] || [ -z "$pass" ] || [ "$user" = "$cred" ]; then
  die "$CRED_FILE must be user:password"
fi

for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null "$URL/healthz/live" || curl -fsS -o /dev/null "$URL/"; then
    break
  fi
  sleep 1
done

stalwart-cli --url "$URL" --user "$user" --password "$pass" apply --file "$PLAN_FILE"
stalwart-cli --url "$URL" --user "$user" --password "$pass" create Action/ReloadSettings || true

echo "stalwart-apply: plan applied. Restart stalwart-mail if listeners changed."
echo "stalwart-apply: local Domains upserted with allowRelaying and custom sub-addressing."
