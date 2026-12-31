# Verify every host key sshd is configured to serve against its public key on disk.
deadline=$((SECONDS + 30))

while true; do
  failures=""
  checked=""
  report=""

  if cfg="$(sshd -T 2>/dev/null)"; then
    keys="$(printf '%s\n' "$cfg" | awk '/^hostkey /{print $2}')"
    port="$(printf '%s\n' "$cfg" | awk '/^port / && !p {p=$2} END {print (p ? p : 22)}')"
    if [ -z "$keys" ]; then
      failures="sshd -T reported no host keys"
    fi

    while IFS= read -r key; do
      [ -n "$key" ] || continue
      pub="$key.pub"
      pubtype="$(awk 'NR == 1 {print $1}' "$pub" 2>/dev/null || true)"
      case "$pubtype" in
        ssh-ed25519) type=ed25519 ;;
        ssh-rsa) type=rsa ;;
        ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) type=ecdsa ;;
        ssh-dss) type=dsa ;;
        *) type="" ;;
      esac

      disk="$(ssh-keygen -lf "$pub" 2>/dev/null | awk 'NR == 1 {print $2}' || true)"
      served=""
      ok=false
      if [ -n "$type" ]; then
        scan="$(ssh-keyscan -T 2 -p "$port" -t "$type" localhost 2>/dev/null || true)"
        if [ -n "$scan" ]; then
          served="$(printf '%s\n' "$scan" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | sort -u | paste -sd, - || true)"
        fi
        if [ -n "$disk" ] && [ "$served" = "$disk" ]; then
          ok=true
        fi
      fi

      if [ "$ok" = true ]; then
        checked="$checked $type=$disk"
      else
        report="$report [$key type=${type:-unknown} served=${served:-none} disk=${disk:-none}]"
      fi
    done <<EOF_KEYS
$keys
EOF_KEYS

    if [ -n "$report" ]; then
      failures="SSH host key mismatch or unavailable:$report"
    fi
  else
    failures="unable to read sshd configuration with sshd -T"
  fi

  if [ -z "$failures" ]; then
    echo "SSH host keys OK:$checked"
    exit 0
  fi

  remaining=$((deadline - SECONDS))
  if [ "$remaining" -le 0 ]; then
    break
  fi
  if [ "$remaining" -gt 3 ]; then
    sleep 3
  else
    sleep "$remaining"
  fi
done

echo "ERROR: $(hostname): $failures" | systemd-cat -p err -t ssh-hostkey-check
exit 1
