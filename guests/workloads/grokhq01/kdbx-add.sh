#!/usr/bin/env bash
# kdbx-add — add or overwrite one entry in the grokhq01 master agents.kdbx.
# The entry password/secret is read from stdin only. It is never printed,
# never placed in argv, and never exported to the environment.
#
# keepassxc-cli replaces the database file (new inode) on every write, so
# this wrapper applies all changes on a work copy and then overwrites the
# live file in place, preserving owner, group, and mode for Syncthing.
set +x
set -euo pipefail

PROG=kdbx-add
DEFAULT_DB=/srv/sync/agents-keepass/agents.kdbx
DEFAULT_KEY=/var/lib/agent-secrets/agents.key
DEFAULT_PASSFILE=/var/lib/agent-secrets/agents-master-passphrase
PREFERRED_BACKUP_DIR=/var/lib/agent-secrets/kdbx-backups
KEEP_BACKUPS=30
LOCK_WAIT=60

DB=
KEY=${KDBX_ADD_KEY:-$DEFAULT_KEY}
PASSFILE=${KDBX_ADD_PASSFILE:-$DEFAULT_PASSFILE}
BACKUP_DIR=${KDBX_ADD_BACKUP_DIR:-}
BACKUP_DIR_FALLBACK=0
OVERWRITE=0
NOTES_STDIN=0
USERNAME=
URL=
ENTRY=
WORKDIR=
SECRET_FILE=
NOTES_FILE=
LOCK_FD=

usage() {
  cat <<'EOF'
Usage:
  kdbx-add [--overwrite] [--username U] [--url URL] [--notes-stdin] "Group/Path/Title"

Add an entry to the grokhq01 master KeePass database
(/srv/sync/agents-keepass/agents.kdbx). Members of group agentsecrets only.

The entry password/secret is read from stdin, never from argv:
  default         first line of stdin is the password (required, non-empty)
  --notes-stdin   first line is the password (may be empty); the rest is notes

  --overwrite     replace an existing entry (keepassxc-cli edit); refuse if missing
  --username U    set the entry username
  --url URL       set the entry URL

If the entry already exists, the command refuses unless --overwrite is given.
Missing groups in the path are created. Writes are flock-serialized, the live
file is backed up first, and owner/group/mode (expected finn:agentsecrets 660)
are preserved.

Do not pass secrets on the command line or in the environment. Usernames, URLs,
and notes are passed through to keepassxc-cli argv (briefly visible in /proc),
which is an accepted limitation of keepassxc-cli; the password and the master
passphrase are not.
EOF
}

die() { echo "$PROG: $*" >&2; exit 1; }

cleanup() {
  # Best-effort wipe of secret material, then remove the work dir.
  if [[ -n "${SECRET_FILE:-}" && -f "$SECRET_FILE" ]]; then
    python3 -c '
import os, sys
p = sys.argv[1]
try:
    n = os.path.getsize(p)
    fd = os.open(p, os.O_WRONLY)
    try:
        os.write(fd, b"\0" * n)
        os.fsync(fd)
    finally:
        os.close(fd)
except OSError:
    pass
' "$SECRET_FILE" 2>/dev/null || true
  fi
  if [[ -n "${NOTES_FILE:-}" && -f "$NOTES_FILE" ]]; then
    python3 -c '
import os, sys
p = sys.argv[1]
try:
    n = os.path.getsize(p)
    fd = os.open(p, os.O_WRONLY)
    try:
        os.write(fd, b"\0" * n)
        os.fsync(fd)
    finally:
        os.close(fd)
except OSError:
    pass
' "$NOTES_FILE" 2>/dev/null || true
  fi
  if [[ -n "${WORKDIR:-}" && -d "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
  if [[ -n "${LOCK_FD:-}" ]]; then
    eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
  fi
}
trap cleanup EXIT

in_group() {
  local g
  for g in $(id -nG); do
    [[ "$g" == "agentsecrets" ]] && return 0
  done
  return 1
}

resolve_backup_dir() {
  if [[ -n "$BACKUP_DIR" ]]; then
    return 0
  fi
  if [[ -d "$PREFERRED_BACKUP_DIR" && -w "$PREFERRED_BACKUP_DIR" ]]; then
    BACKUP_DIR=$PREFERRED_BACKUP_DIR
    return 0
  fi
  # Preferred path is the right shared location, but may not exist yet
  # (needs root/tmpfiles). Fall back to a per-user directory.
  BACKUP_DIR="${HOME}/kdbx-backups"
  BACKUP_DIR_FALLBACK=1
}

# Emit the database passphrase as a single stdin line (file has no trailing newline).
# Optional following files are appended as additional stdin lines / raw bytes.
# Never prints the contents.
emit_unlock() {
  python3 - "$PASSFILE" "$@" <<'PY'
import sys
out = sys.stdout.buffer
p = open(sys.argv[1], "rb").read()
if p.endswith(b"\r\n"):
    p = p[:-2]
elif p.endswith(b"\n"):
    p = p[:-1]
# first line only, then a delimiter newline so further stdin fields can follow
if b"\n" in p or b"\r" in p:
    p = p.splitlines()[0]
out.write(p + b"\n")
for path in sys.argv[2:]:
    with open(path, "rb") as f:
        out.write(f.read())
PY
}

kpxc() {
  # Run keepassxc-cli quietly with keyfile; passphrase (and optional extra stdin
  # files, after the passphrase line) are fed on stdin. Extra files are paths
  # following --stdin-files.
  local extra=()
  if [[ "${1:-}" == --stdin-files ]]; then
    shift
    while [[ $# -gt 0 && "$1" != -- ]]; do
      extra+=("$1")
      shift
    done
    if [[ "${1:-}" == -- ]]; then
      shift
    fi
  fi
  local subcmd=$1
  shift
  emit_unlock "${extra[@]+"${extra[@]}"}" | keepassxc-cli "$subcmd" -q -k "$KEY" "$@"
}

entry_exists() {
  local db=$1 path=$2
  kpxc show "$db" "$path" >/dev/null 2>&1
}

group_exists() {
  local db=$1 path=$2
  kpxc ls "$db" "$path" >/dev/null 2>&1
}

ensure_groups() {
  local db=$1 entry=$2
  local -a parts=()
  local accum="" part i limit
  IFS=/ read -r -a parts <<<"$entry"
  # last component is the title
  limit=$((${#parts[@]} - 1))
  if [[ "$limit" -lt 1 ]]; then
    return 0
  fi
  for ((i = 0; i < limit; i++)); do
    part=${parts[$i]}
    [[ -n "$part" ]] || die "invalid entry path (empty group): $entry"
    if [[ -z "$accum" ]]; then
      accum=$part
    else
      accum="$accum/$part"
    fi
    if ! group_exists "$db" "$accum"; then
      kpxc mkdir "$db" "$accum" || die "failed to create group: $accum"
    fi
  done
}

backup_db() {
  local src=$1
  local base ts dest
  if [[ "${BACKUP_DIR_FALLBACK:-0}" -eq 1 && "${BACKUP_DIR_WARNED:-0}" -ne 1 ]]; then
    echo "$PROG: note: $PREFERRED_BACKUP_DIR is not available; backing up under $BACKUP_DIR (only $(id -un) can read these backups and the log). Ask Finn to create $PREFERRED_BACKUP_DIR mode 0770 root:agentsecrets." >&2
    BACKUP_DIR_WARNED=1
  fi
  base=$(basename "$src" .kdbx)
  ts=$(date +%Y%m%d-%H%M%S)
  dest="$BACKUP_DIR/${base}.${ts}.kdbx"
  # If the timestamp collides, append a counter.
  local n=1
  while [[ -e "$dest" ]]; do
    dest="$BACKUP_DIR/${base}.${ts}.$n.kdbx"
    n=$((n + 1))
  done
  cp -a "$src" "$dest"
  chmod 600 "$dest" 2>/dev/null || true
  echo "$dest"
}

prune_backups() {
  # Keep the newest KEEP_BACKUPS files matching the live db's basename pattern.
  local base
  base=$(basename "$DB" .kdbx)
  local -a files=()
  local f
  # Newest first.
  while IFS= read -r f; do
    files+=("$f")
  done < <(ls -1t "$BACKUP_DIR"/"$base".*.kdbx 2>/dev/null || true)
  if [[ ${#files[@]} -le $KEEP_BACKUPS ]]; then
    return 0
  fi
  local i
  for ((i = KEEP_BACKUPS; i < ${#files[@]}; i++)); do
    rm -f "${files[$i]}"
  done
}

install_inplace() {
  # Overwrite dest in place (same inode, owner, group). Then force mode 660.
  local src=$1 dest=$2
  python3 - "$src" "$dest" <<'PY'
import os, sys
src, dst = sys.argv[1], sys.argv[2]
data = open(src, "rb").read()
if len(data) < 32:
    sys.stderr.write("kdbx-add: work copy is unexpectedly small; refusing to overwrite the live file\n")
    sys.exit(1)
fd = os.open(dst, os.O_WRONLY)
try:
    written = 0
    while written < len(data):
        n = os.write(fd, data[written:])
        if n == 0:
            raise OSError("short write")
        written += n
    os.ftruncate(fd, len(data))
    os.fsync(fd)
finally:
    os.close(fd)
# fsync the directory as well
d = os.open(os.path.dirname(os.path.abspath(dst)) or ".", os.O_RDONLY | os.O_DIRECTORY)
try:
    os.fsync(d)
finally:
    os.close(d)
PY
  # Non-owners (e.g. it writing a finn:agentsecrets 660 file) may not be
  # able to chmod. That's fine if the mode is already 660.
  local mode
  mode=$(stat -c %a "$dest")
  if [[ "$mode" != 660 ]]; then
    chmod 660 "$dest" || die "mode is $mode after write and chmod 660 failed on $dest"
  fi
}

log_line() {
  local action=$1 path=$2
  local log=$BACKUP_DIR/kdbx-add.log
  local ts user
  ts=$(date --iso-8601=seconds)
  user=$(id -un)
  # Title/path only; never values.
  local old_umask
  old_umask=$(umask)
  umask 077
  touch "$log"
  umask "$old_umask"
  # If the backup dir is group-shared, make the log group-readable.
  if [[ -g "$BACKUP_DIR" ]] || [[ "$(stat -c %G "$BACKUP_DIR" 2>/dev/null || true)" == agentsecrets ]]; then
    chmod 660 "$log" 2>/dev/null || true
    chgrp agentsecrets "$log" 2>/dev/null || true
  else
    chmod 600 "$log" 2>/dev/null || true
  fi
  printf '%s %s %s %s\n' "$ts" "$user" "$action" "$path" >>"$log"
}

# --- args ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --overwrite) OVERWRITE=1; shift ;;
    --notes-stdin) NOTES_STDIN=1; shift ;;
    --username)
      [[ $# -ge 2 ]] || die "--username requires an argument"
      USERNAME=$2
      shift 2
      ;;
    --url)
      [[ $# -ge 2 ]] || die "--url requires an argument"
      URL=$2
      shift 2
      ;;
    --db)
      [[ $# -ge 2 ]] || die "--db requires an argument"
      DB=$2
      shift 2
      ;;
    --backup-dir)
      [[ $# -ge 2 ]] || die "--backup-dir requires an argument"
      BACKUP_DIR=$2
      shift 2
      ;;
    --)
      shift
      break
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      if [[ -n "$ENTRY" ]]; then
        die "unexpected extra argument (entry path already set). Password goes on stdin, not argv."
      fi
      ENTRY=$1
      shift
      ;;
  esac
done
if [[ $# -gt 0 ]]; then
  die "unexpected extra argument. Password goes on stdin, not argv."
fi

[[ -n "$ENTRY" ]] || { usage >&2; die "missing entry path"; }

# Normalize: strip leading/trailing slashes; reject empty components.
ENTRY=${ENTRY#/}
ENTRY=${ENTRY%/}
# Paths are relative to the root group ("Passwords"), as keepassxc-cli shows
# them. A leading "Passwords/" would create a nested duplicate group, so strip it.
if [[ "$ENTRY" == Passwords/* ]]; then
  ENTRY=${ENTRY#Passwords/}
  echo "$PROG: note: paths are relative to the root group; using \"$ENTRY\"" >&2
fi
[[ -n "$ENTRY" ]] || die "invalid entry path"
if [[ "$ENTRY" == *//* ]]; then
  die "invalid entry path (empty group): $ENTRY"
fi
if [[ "$ENTRY" == *".."* ]]; then
  die "invalid entry path: $ENTRY"
fi

in_group || die "must be a member of group agentsecrets"

command -v keepassxc-cli >/dev/null || die "keepassxc-cli not found"
command -v python3 >/dev/null || die "python3 not found"
command -v flock >/dev/null || die "flock not found"

[[ -z "$DB" ]] && DB=$DEFAULT_DB
[[ -r "$DB" ]] || die "DB not readable: $DB"
[[ -w "$DB" ]] || die "DB not writable: $DB"
[[ -r "$KEY" ]] || die "keyfile not readable: $KEY"
[[ -r "$PASSFILE" ]] || die "passphrase file not readable: $PASSFILE"

resolve_backup_dir
mkdir -p "$BACKUP_DIR"
if [[ "$BACKUP_DIR" == "$PREFERRED_BACKUP_DIR" ]]; then
  chmod 770 "$BACKUP_DIR" 2>/dev/null || true
  chgrp agentsecrets "$BACKUP_DIR" 2>/dev/null || true
else
  chmod 700 "$BACKUP_DIR" 2>/dev/null || true
fi
[[ -w "$BACKUP_DIR" ]] || die "backup directory not writable: $BACKUP_DIR"

# Serialize writers. Lock lives next to the backups, outside the Syncthing folder.
LOCKFILE=$BACKUP_DIR/kdbx-add.lock
[[ -e "$LOCKFILE" ]] || { (umask 007; : >"$LOCKFILE"); chgrp agentsecrets "$LOCKFILE" 2>/dev/null || true; }
exec 9>"$LOCKFILE"
LOCK_FD=9
if ! flock -w "$LOCK_WAIT" 9; then
  die "could not acquire lock $LOCKFILE after ${LOCK_WAIT}s"
fi
chmod 660 "$LOCKFILE" 2>/dev/null || true

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/kdbx-add.XXXXXX")
chmod 700 "$WORKDIR"
SECRET_FILE=$WORKDIR/stdin
NOTES_FILE=$WORKDIR/notes
PW_FILE=$WORKDIR/password
WORK_DB=$WORKDIR/work.kdbx

# Capture stdin immediately (the password/secret). Not a shell variable.
cat >"$SECRET_FILE"
chmod 600 "$SECRET_FILE"

# Split stdin: first line = password, remainder = notes (if --notes-stdin).
python3 - "$SECRET_FILE" "$PW_FILE" "$NOTES_FILE" "$NOTES_STDIN" <<'PY'
import sys
src, pw_path, notes_path, notes_flag = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
data = open(src, "rb").read()
# Accept a missing final newline.
if b"\n" in data:
    first, rest = data.split(b"\n", 1)
else:
    first, rest = data, b""
# Strip a single trailing CR on the password line (CRLF).
if first.endswith(b"\r"):
    first = first[:-1]
open(pw_path, "wb").write(first + b"\n")
# Keep notes exactly as given, minus one trailing newline if the user sent one
# as the end of stdin. Internal newlines are preserved.
if rest.endswith(b"\r\n"):
    rest = rest[:-2]
elif rest.endswith(b"\n"):
    rest = rest[:-1]
open(notes_path, "wb").write(rest)
open(pw_path, "r").close()
if notes_flag not in ("1", "true", "yes"):
    # notes file unused; leave as-is for cleanup
    pass
PY
chmod 600 "$PW_FILE" "$NOTES_FILE"

# python exit 0 => empty, 1 => non-empty.
if python3 - "$PW_FILE" <<'PY'
import sys
p = open(sys.argv[1], "rb").read()
if p.endswith(b"\n"):
    p = p[:-1]
sys.exit(0 if p == b"" else 1)
PY
then
  PW_IS_EMPTY=1
else
  PW_IS_EMPTY=0
fi

NOTES_LEN=$(wc -c <"$NOTES_FILE")
if [[ "$NOTES_STDIN" -eq 1 ]]; then
  if [[ "$PW_IS_EMPTY" -eq 1 && "$NOTES_LEN" -eq 0 ]]; then
    die "stdin is empty; need a password and/or notes"
  fi
else
  if [[ "$PW_IS_EMPTY" -eq 1 ]]; then
    die "password on stdin is empty (first line). Pass the secret on stdin, not argv."
  fi
fi

if entry_exists "$DB" "$ENTRY"; then
  EXISTS=1
else
  EXISTS=0
fi

if [[ "$EXISTS" -eq 1 && "$OVERWRITE" -ne 1 ]]; then
  die "entry already exists: $ENTRY  (use --overwrite to replace)"
fi
if [[ "$EXISTS" -eq 0 && "$OVERWRITE" -eq 1 ]]; then
  die "entry does not exist: $ENTRY  (--overwrite requires an existing entry)"
fi

# Backup the live file before any change.
backup_db "$DB" >/dev/null
prune_backups

# All keepassxc-cli writes happen on a work copy so the live inode is
# replaced once, as a single Syncthing-visible change.
cp -a "$DB" "$WORK_DB"
chmod 600 "$WORK_DB"

if [[ "$OVERWRITE" -eq 1 ]]; then
  ACTION=overwrite
  ADD_ARGS=(edit)
else
  ACTION=add
  ensure_groups "$WORK_DB" "$ENTRY"
  ADD_ARGS=(add)
fi

if [[ -n "$USERNAME" ]]; then
  ADD_ARGS+=(-u "$USERNAME")
fi
if [[ -n "$URL" ]]; then
  ADD_ARGS+=(--url "$URL")
fi
if [[ "$NOTES_STDIN" -eq 1 && "$NOTES_LEN" -gt 0 ]]; then
  # keepassxc-cli only accepts notes as an option (argv). Brief /proc exposure.
  NOTES_VAL=$(python3 - "$NOTES_FILE" <<'PY'
import sys
sys.stdout.write(open(sys.argv[1], "r", encoding="utf-8", errors="surrogateescape").read())
PY
)
  ADD_ARGS+=(--notes "$NOTES_VAL")
  unset NOTES_VAL
fi
if [[ "$PW_IS_EMPTY" -eq 0 ]]; then
  ADD_ARGS+=(-p)
  kpxc --stdin-files "$PW_FILE" -- "${ADD_ARGS[@]}" "$WORK_DB" "$ENTRY" \
    || die "keepassxc-cli $ACTION failed for $ENTRY"
else
  # notes-only: do not prompt for a password
  kpxc "${ADD_ARGS[@]}" "$WORK_DB" "$ENTRY" \
    || die "keepassxc-cli $ACTION failed for $ENTRY"
fi

# Confirm the work copy unlocks and the entry is present before touching live.
kpxc ls "$WORK_DB" >/dev/null || die "work copy does not unlock after $ACTION; live file left unchanged"
entry_exists "$WORK_DB" "$ENTRY" || die "entry missing from work copy after $ACTION; live file left unchanged"

# Record live owner/group/mode for verification.
LIVE_STAT=$(stat -c '%U %G %a %i' "$DB")

install_inplace "$WORK_DB" "$DB"

NEW_STAT=$(stat -c '%U %G %a %i' "$DB")
LIVE_INO=${LIVE_STAT##* }
NEW_INO=${NEW_STAT##* }
LIVE_OWNER=$(awk '{print $1}' <<<"$LIVE_STAT")
LIVE_GROUP=$(awk '{print $2}' <<<"$LIVE_STAT")
NEW_OWNER=$(awk '{print $1}' <<<"$NEW_STAT")
NEW_GROUP=$(awk '{print $2}' <<<"$NEW_STAT")
NEW_MODE=$(awk '{print $3}' <<<"$NEW_STAT")

[[ "$NEW_MODE" == 660 ]] || die "live mode is $NEW_MODE after write (expected 660)"
[[ "$NEW_INO" == "$LIVE_INO" ]] || die "live inode changed during write (expected in-place)"
if [[ "$NEW_OWNER" != "$LIVE_OWNER" || "$NEW_GROUP" != "$LIVE_GROUP" ]]; then
  die "live owner/group changed from $LIVE_STAT to $NEW_STAT"
fi

# Confirm live entry now exists (titles only).
entry_exists "$DB" "$ENTRY" || die "entry not found in live DB after install: $ENTRY"

log_line "$ACTION" "$ENTRY"

echo "$PROG: $ACTION $ENTRY"

# Unset anything that might have held notes in the shell.
unset NOTES_VAL USERNAME URL
