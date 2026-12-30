# Ensure Stalwart serves the Let's Encrypt certificate that NixOS ACME keeps in
# CERT_DIR (see default.nix, "TLS certificate for IMAP/SMTP").
#
# Stalwart stores certificates as Certificate objects. A file-backed object
# points at fullchain.pem and key.pem, and Stalwart re-reads those files on
# the ReloadTlsCertificates action. Stalwart 1.2 exits on SIGHUP, so
# "systemctl reload stalwart-mail" runs that action (see ExecReload) instead of
# sending SIGHUP. This step only makes sure that exactly the
# object for CERT_DIR exists. It never copies key material into Stalwart.
#
# Certificate has no label property, so a plan upsert could not match it
# reliably and would create duplicates. This script matches on the file path.
#
# Skips (exit 0) while ACME is not configured or has not issued a real
# certificate yet: NixOS keeps a self-signed minica placeholder in CERT_DIR
# until then, and Stalwart keeps its built-in self-signed certificate.
# Idempotent. Uses the scoped API key already exported as STALWART_TOKEN, which
# needs sysCertificateGet/Query/Create/Update (Mail01 Apply role).
set -euo pipefail

URL="${STALWART_URL:-http://127.0.0.1:8080}"
CERT_DIR="${MAIL01_TLS_CERT_DIR:-/var/lib/acme/email.bitrail.com}"
CHAIN="$CERT_DIR/fullchain.pem"
KEY="$CERT_DIR/key.pem"

say() { echo "stalwart-apply: tls: $*"; }
fail() { echo "stalwart-apply: tls: $*" >&2; exit 1; }

if [ ! -e "$CERT_DIR/acme-success" ]; then
  say "no Let's Encrypt certificate in $CERT_DIR yet (ACME not configured or not issued); leaving Stalwart certificates unchanged."
  exit 0
fi
[ -r "$CHAIN" ] && [ -r "$KEY" ] || fail "$CERT_DIR/acme-success exists but fullchain.pem or key.pem is missing"

cli() { stalwart-cli --no-color --url "$URL" "$@"; }

if ! listing="$(cli query Certificate --json 2>&1)"; then
  case "$listing" in
    *forbidden*|*Forbidden*)
      fail "the apply API key may not read Certificate objects. Run: sudo mail01-stalwart-bootstrap --update-apply-role (adds the certificate permissions to Mail01 Apply), then rerun mail01-stalwart-apply." ;;
    *) fail "listing Certificate objects failed: $listing" ;;
  esac
fi

# Prints "<id> <chain path> <key path>" for every Certificate object.
# "query Certificate" only returns id and subjectAlternativeNames, not the
# file paths, so read each object with "get".
ids="$(printf '%s\n' "$listing" | jq -r 'select(type == "object") | .id // empty')" \
  || fail "could not parse the Certificate listing"
entries=""
for id in $ids; do
  obj="$(cli get Certificate "$id" --json)" || fail "reading Certificate $id failed"
  line="$(printf '%s\n' "$obj" | jq -r '
    select(type == "object")
    | [ (.id // ""),
        (if (.certificate | type) == "object" then (.certificate.filePath // "") else "" end),
        (if (.privateKey | type) == "object" then (.privateKey.filePath // "") else "" end) ]
    | @tsv')" || fail "could not parse Certificate $id"
  entries="${entries}${line}"$'\n'
done

matches="$(printf '%s\n' "$entries" | awk -F '\t' -v c="$CHAIN" '$2 == c { print $1 }')"
count="$(printf '%s' "$matches" | grep -c . || true)"

if [ "$count" -gt 1 ]; then
  # The apply key cannot destroy Certificate objects, so do not fail here:
  # identical file-backed objects serve the same files. Keep the first.
  say "warning: $count Certificate objects point at $CHAIN (ids: $(echo $matches)); using the first. An administrator can remove the extras."
  matches="$(printf '%s\n' "$matches" | head -n 1)"
  count=1
fi

body="$(jq -cn --arg c "$CHAIN" --arg k "$KEY" \
  '{certificate: {"@type": "File", filePath: $c}, privateKey: {"@type": "File", filePath: $k}}')"

changed=0
# If the ACME certificate was renamed, move its single existing object to the
# new files instead of creating a second object (the apply key cannot destroy
# Certificate objects). Other certificate objects are left alone.
previous="$(printf '%s\n' "$entries" | awk -F '\t' 'index($2, "/var/lib/acme/") == 1 && $2 ~ /\/fullchain\.pem$/ { print $1 }')"
if [ "$count" -eq 0 ] && [ "$(printf '%s' "$previous" | grep -c . || true)" -eq 1 ]; then
  cli update Certificate "$previous" --json "$body" >/dev/null || fail "updating Certificate $previous to $CHAIN failed"
  say "Certificate $previous now reads $CHAIN and $KEY."
  changed=1
elif [ "$count" -eq 0 ]; then
  cli create Certificate --json "$body" >/dev/null || fail "creating the file-backed Certificate object failed"
  say "created Certificate object reading $CHAIN and $KEY."
  changed=1
else
  id="$matches"
  keypath="$(printf '%s\n' "$entries" | awk -F '\t' -v i="$id" '$1 == i { print $3 }')"
  if [ "$keypath" != "$KEY" ]; then
    cli update Certificate "$id" --field "privateKey={\"@type\":\"File\",\"filePath\":\"$KEY\"}" >/dev/null \
      || fail "updating Certificate $id failed"
    say "Certificate $id now reads its key from $KEY."
    changed=1
  else
    say "Certificate $id already reads $CHAIN and $KEY."
  fi
fi

# Reload when the object changed, or when Stalwart does not serve this
# certificate yet (for example after the object was created earlier but the
# reload did not happen). Existing connections are not interrupted.
fingerprint() { openssl x509 -noout -fingerprint -sha256 2>/dev/null || true; }
served_fp() { echo | timeout 10 openssl s_client -connect 127.0.0.1:993 2>/dev/null | fingerprint; }
want="$(fingerprint < "$CHAIN")"
served="$(served_fp)"
if [ "$changed" -eq 1 ] || [ -z "$served" ] || [ "$served" != "$want" ]; then
  systemctl reload stalwart-mail.service || fail "systemctl reload stalwart-mail failed"
  sleep 1
  served="$(served_fp)"
  if [ -n "$want" ] && [ "$served" = "$want" ]; then
    say "Stalwart reloaded and serves the Let's Encrypt certificate on port 993."
  else
    fail "Stalwart reloaded but port 993 does not serve $CHAIN yet; check journalctl -u stalwart-mail for tls.* events"
  fi
else
  say "port 993 already serves the Let's Encrypt certificate."
fi
