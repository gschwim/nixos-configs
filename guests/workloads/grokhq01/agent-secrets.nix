# Agent KeePass secrets for bots on grokhq01 (approved Greg 2026-10-15).
# Encrypted DB syncs via dedicated Syncthing folder (NOT the GS vault).
# Keyfile + master passphrase stay host-local under /var/lib/agent-secrets
# (seeded once over Tailscale scp; never in git/nix/chat/GS).
{ pkgs, lib, ... }:
let
  bots = [
    "pepper" "homer" "sparks" "tracy" "design" "avi" "doc" "mira" "creator" "it" "ferb"
  ];
  secretsDir = "/var/lib/agent-secrets";
  keepassDir = "/srv/sync/agents-keepass";
  wrapper = pkgs.writeShellScriptBin "agent-keepass" ''
    #!/usr/bin/env bash
    # Unlock agents.kdbx with local keyfile + passphrase file (never echo secrets).
    set -euo pipefail
    DB="''${AGENT_KEEPASS_DB:-${keepassDir}/agents.kdbx}"
    KEY="''${AGENT_KEEPASS_KEY:-${secretsDir}/agents.key}"
    PASSFILE="''${AGENT_KEEPASS_PASSFILE:-${secretsDir}/agents-master-passphrase}"

    die() { echo "agent-keepass: $*" >&2; exit 1; }

    need_files() {
      [[ -r "$DB" ]] || die "DB not readable: $DB (wait for Syncthing agents-keepass)"
      [[ -r "$KEY" ]] || die "keyfile not readable: $KEY (seed once; see $secretsDir/README.md)"
      [[ -r "$PASSFILE" ]] || die "passphrase file not readable: $PASSFILE (seed once; see $secretsDir/README.md)"
    }

    unlock_stdin() { cat "$PASSFILE"; }

    usage() {
      cat <<'EOF'
Usage:
  agent-keepass ls [group]
  agent-keepass show ENTRY          # titles/user/url only; add -s for password (avoid chat/logs)
  agent-keepass dig ENTRY           # same as show (alias)
  agent-keepass -- <keepassxc-cli args...>
      Passthrough: passphrase is fed on stdin; -k KEY and DB are appended if DB path omitted.
      Example: agent-keepass -- ls -q
      Example: agent-keepass -- show -q -s "Vendors/Some Entry"

Paths (override with AGENT_KEEPASS_DB / _KEY / _PASSFILE):
  DB        ${keepassDir}/agents.kdbx   (Syncthing folder agents-keepass)
  keyfile   ${secretsDir}/agents.key    (host-local, not synced)
  passphrase file  ${secretsDir}/agents-master-passphrase  (host-local)

SoT: KeePassXC agents.kdbx. agent-vault remains box-only; do not put secrets in GS.
Prefer one writer at a time (box preferred); close DB before sync when editing.
EOF
    }

    cmd="''${1:-}"
    shift || true
    case "$cmd" in
      ""|-h|--help|help) usage; exit 0 ;;
      ls|list)
        need_files
        unlock_stdin | ${pkgs.keepassxc}/bin/keepassxc-cli ls -q -k "$KEY" "$DB" "$@"
        ;;
      show|dig)
        need_files
        unlock_stdin | ${pkgs.keepassxc}/bin/keepassxc-cli show -q -k "$KEY" "$DB" "$@"
        ;;
      --)
        need_files
        # If caller already passed the DB path as last arg, just add -k; else append -k KEY DB.
        if [[ "$#" -gt 0 && "''${*: -1}" == *.kdbx ]]; then
          unlock_stdin | ${pkgs.keepassxc}/bin/keepassxc-cli "$@" -k "$KEY"
        else
          unlock_stdin | ${pkgs.keepassxc}/bin/keepassxc-cli "$@" -k "$KEY" "$DB"
        fi
        ;;
      *)
        die "unknown command '$cmd' (try: ls, show, --, help)"
        ;;
    esac
  '';
  # kdbx-add body is readFile (not a Nix string literal) so bash ${...} is not interpolated.
  # PATH is prefixed so keepassxc-cli and python3 resolve to nixpkgs without editing the script.
  kdbxAdd = pkgs.writeShellScriptBin "kdbx-add" (
    ''
      export PATH=${pkgs.lib.makeBinPath [ pkgs.keepassxc pkgs.python3 ]}:$PATH
    ''
    + builtins.readFile ./kdbx-add.sh
  );
in {
  users.groups.agentsecrets = { };

  users.users = {
    finn.extraGroups = [ "agentsecrets" ];
    syncthing.extraGroups = [ "agentsecrets" ];
  } // lib.genAttrs bots (name: { extraGroups = [ "agentsecrets" ]; });

  # keepassxc (GUI+CLI) already in grokhq01-desktop.nix; ensure CLI path + wrapper.
  environment.systemPackages = [ pkgs.keepassxc wrapper kdbxAdd ];

  # Syncthing share for encrypted DB only (see grokhq01-syncthing.nix).
  # Private key material is NOT under this tree.
  systemd.tmpfiles.rules = [
    "d ${keepassDir} 2770 syncthing agentsecrets -"
    "d ${secretsDir} 0750 root agentsecrets -"
    "d ${secretsDir}/kdbx-backups 0770 root agentsecrets -"
    # 2026-12-15: keep agents.kdbx 0660 across Syncthing pulls. The agents-keepass folder has
    # ignorePerms = true, so Syncthing creates each pulled replacement as 0666 filtered only by the
    # service umask, which is 0002 (grokhq01-bots.nix, kept for the GS vault) -> 0664, world-readable.
    # A default ACL on the folder (and .stversions) makes new files 0660 whatever the umask; the
    # Syncthing umask itself is left alone so other folders are unaffected.
    "a+ ${keepassDir} - - - - d:u::rwX,d:g::rwX,d:m::rwX,d:o::---"
    "a+ ${keepassDir}/.stversions - - - - d:u::rwX,d:g::rwX,d:m::rwX,d:o::---"
  ];

  # Re-apply the default ACL on every activation/boot (tmpfiles a+ is boot-time only), and make sure
  # .stversions exists so it carries the default ACL.
  system.activationScripts.agent-secrets-acl = ''
    mkdir -p ${keepassDir}/.stversions
    chown syncthing:agentsecrets ${keepassDir}/.stversions
    ${pkgs.acl}/bin/setfacl -d -m u::rwX,g::rwX,m::rwX,o::--- ${keepassDir} ${keepassDir}/.stversions
  '';

  # Re-apply ACLs each boot: kdbx group-readable; private dir stays root:agentsecrets.
  systemd.services.agent-secrets-perms = {
    description = "Permissions for agents KeePass + local key material";
    wantedBy = [ "multi-user.target" ];
    before = [ "syncthing.service" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      mkdir -p ${keepassDir} ${secretsDir} ${secretsDir}/kdbx-backups
      chown syncthing:agentsecrets ${keepassDir}
      chmod 2770 ${keepassDir}
      chown root:agentsecrets ${secretsDir}
      chmod 0750 ${secretsDir}
      chown root:agentsecrets ${secretsDir}/kdbx-backups
      chmod 0770 ${secretsDir}/kdbx-backups
      # Seeded files (if present): group-readable, not world
      for f in agents.key agents-master-passphrase; do
        if [ -e ${secretsDir}/$f ]; then
          chown root:agentsecrets ${secretsDir}/$f
          chmod 0640 ${secretsDir}/$f
        fi
      done
      # agents.kdbx, README.md and Syncthing version copies: group-only (0660).
      for f in ${keepassDir}/agents.kdbx ${keepassDir}/README.md ${keepassDir}/.stversions/*; do
        if [ -f "$f" ]; then
          chgrp agentsecrets "$f" || true
          chmod 0660 "$f" || true
        fi
      done
      ${pkgs.findutils}/bin/find ${keepassDir} -type d -exec chmod g+s {} + 2>/dev/null || true
    '';
  };
}
