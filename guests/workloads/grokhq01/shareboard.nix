# Shareboard: shared files and clipboard on the LAN (http://172.16.0.225:8090).
# Requested by Finn 2027-01-01; replaces the hand-started tmux loop.
# The existing unversioned app in /home/finn/shareboard stores its data relative
# to server.py, so it stays in place. Python standard library only.
# No firewall change: enp5s0 is trusted (./lan-trust.nix).
{ pkgs, ... }:
{
  systemd.services.shareboard = {
    description = "Shareboard shared files and clipboard";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" "systemd-networkd-wait-online.service" ];
    after = [ "network-online.target" "systemd-networkd-wait-online.service" ];

    environment = {
      PYTHONUNBUFFERED = "1";
      PYTHONDONTWRITEBYTECODE = "1";
    };

    serviceConfig = {
      Type = "simple";
      User = "finn";
      Group = "users";
      WorkingDirectory = "/home/finn/shareboard";
      ExecStart = "${pkgs.python3}/bin/python3 /home/finn/shareboard/server.py --host 172.16.0.225 --port 8090";
      Restart = "on-failure";
      RestartSec = 3;
      StandardOutput = "journal";
      StandardError = "journal";

      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ReadWritePaths = [ "/home/finn/shareboard/data" ];
      PrivateTmp = true;
      CapabilityBoundingSet = "";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      RestrictRealtime = true;
      LockPersonality = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
    };
  };
}
