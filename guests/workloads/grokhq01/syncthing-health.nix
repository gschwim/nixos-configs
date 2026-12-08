# Hourly Syncthing health check. Added 2026-11-17 after the 2026-10-17 box rebuild
# dropped Syncthing shares (agents-keepass etc.) with no watchdog.
# Read-only REST checks; alerts Finn via the existing "Box needs help" webhook.
# Never alert Greg directly. Never log API keys, hashes, or webhook secrets.
{ pkgs, ... }:
let
  allowlist = pkgs.writeText "syncthing-health-allowlist" ''
    # issue-id  YYYY-MM-DD  note
    # Expires at the end of the date (America/Phoenix). After that the issue alerts normally.
    kdbx-mismatch  2026-11-24  known, pending merge
  '';
  script = pkgs.writeScript "syncthing-health" ''
    #!${pkgs.python3.interpreter}
    ${builtins.readFile ./syncthing-health.py}
  '';
in {
  environment.etc."syncthing-health/allowlist".source = allowlist;

  systemd.tmpfiles.rules = [
    "d /var/lib/syncthing-health 0750 syncthing syncthing -"
  ];

  systemd.services.syncthing-health = {
    description = "Syncthing health check (folders, devices, KeePass copy, conflicts)";
    after = [ "syncthing.service" ];
    wants = [ "syncthing.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "syncthing";
      Group = "syncthing";
      ExecStart = script;
      Nice = 10;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ "/var/lib/syncthing-health" ];
      # config.xml, folder trees, box replica, optional webhook env fallback
      ReadOnlyPaths = [ "/srv/sync" "/etc/syncthing-health" ];
    };
  };

  systemd.timers.syncthing-health = {
    description = "Syncthing health check (every 10 minutes)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/10";
      Persistent = true;
      RandomizedDelaySec = "30s";
    };
  };
}
