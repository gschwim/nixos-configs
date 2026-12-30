# Apply the mail01 Stalwart plan (listeners, Elasticsearch via the fuzzy
# proxy, local Domain upserts, split-domain relay through zimbra01, roles,
# sharing, and recipient validation).
# The LAN web UI OAuth client is applied separately by mail01-stalwart-bootstrap.
# Idempotent. Authenticates with a scoped Stalwart API key (service account
# mail01-apply@bitrail.com, role "Mail01 Apply") that agenix decrypts at
# activation to /run/agenix/mail01-stalwart-apply-api-key (root 0400, tmpfs).
# No admin password is stored or used.
set -euo pipefail

KEY_FILE="${STALWART_API_KEY_FILE:-/run/agenix/mail01-stalwart-apply-api-key}"
PLAN_FILE="${STALWART_PLAN_FILE:-/etc/stalwart-mail/plan.ndjson}"
URL="${STALWART_URL:-http://127.0.0.1:8080}"

die() { echo "stalwart-apply: $*" >&2; exit 1; }

[ -r "$KEY_FILE" ] || die "missing $KEY_FILE (agenix secret mail01-stalwart-apply-api-key; check activation logs)"
[ -r "$PLAN_FILE" ] || die "missing $PLAN_FILE"

STALWART_TOKEN="$(tr -d '\n' < "$KEY_FILE")"
export STALWART_TOKEN
[ -n "$STALWART_TOKEN" ] || die "$KEY_FILE is empty"

for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null "$URL/healthz/live" || curl -fsS -o /dev/null "$URL/"; then
    break
  fi
  sleep 1
done

stalwart-cli --url "$URL" apply --file "$PLAN_FILE"
if ! stalwart-cli --url "$URL" create Action/ReloadSettings --json '{}'; then
  die "plan applied, but reloading Stalwart settings failed"
fi

echo "stalwart-apply: plan applied. Restart stalwart-mail if listeners changed."
echo "stalwart-apply: local Domains upserted with allowRelaying and custom sub-addressing."

# Point Stalwart at the Let's Encrypt certificate from NixOS ACME, if issued.
bash "${STALWART_TLS_CERT_SCRIPT:-/etc/stalwart-mail/tls-cert.sh}"

# Install info@'s delivery Sieve script on the info@ group (declared in
# info-forward.sieve). Idempotent.
INFO_SIEVE_FILE="${INFO_SIEVE_FILE:-/etc/stalwart-mail/info-forward.sieve}"   python3 "${INFO_SIEVE_APPLY:-/etc/stalwart-mail/info-sieve-apply.py}"
