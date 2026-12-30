# ZeppBridge headless sync for Doc (Helio Strap / Zepp cloud).
# Pinned tools v3.1.1. Wrapper reuses the app token until it is near expiry
# (~30 days, 3-day headroom) or a sync is rejected (exit 3/8), then refreshes
# once via login_token as com.huami.webapp (not the phone app_name
# com.huami.midong, which evicts the phone session). Dated export dir is
# created only after a successful pull. See README.md. Finn 2026-11-22.
{ config, lib, pkgs, ... }:
let
  tools = pkgs.stdenv.mkDerivation rec {
    pname = "zeppbridge-tools";
    version = "3.1.1";
    src = pkgs.fetchzip {
      url = "https://github.com/lingcang728/ZeppBridge/releases/download/v${version}/zeppbridge-tools-${version}-Linux-x64.zip";
      hash = "sha256-d4pPfx3sbQ5+llJzIUDOjdHQQY16kM4/kDqogY9Gf3Q=";
      stripRoot = false;
    };
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.openssl pkgs.dbus pkgs.stdenv.cc.cc.lib ];
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      mkdir -p $out/bin $out/share/zeppbridge
      install -m755 zeppbridge-cli zeppbridge-mcp $out/bin/
      install -m644 README.txt SHA256SUMS.txt mcp-config-example.json $out/share/zeppbridge/
    '';
    meta = {
      description = "ZeppBridge headless CLI/MCP tools (pinned release)";
      platforms = [ "x86_64-linux" ];
    };
  };

  syncScript = pkgs.writeShellApplication {
    name = "zeppbridge-sync";
    runtimeInputs = [ pkgs.coreutils pkgs.util-linux pkgs.python3 tools ];
    text = builtins.readFile ./zeppbridge-sync.sh;
  };
  zeppCompress = pkgs.writeScript "zepp-compress" ''
    #!${pkgs.python3.interpreter}
    ${builtins.readFile ./zepp-compress.py}
  '';
in {
  # Compress historical health exports without losing any content.
  systemd.services.zepp-compress = {
    description = "Compress older Zepp exports, keeping the newest day uncompressed";
    after = [ "zeppbridge-sync.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "zepp";
      Group = "zepp";
      ExecStart = zeppCompress;
      Environment = [ "ZEPPBRIDGE_EXPORT_ROOT=/srv/sync/health/zepp" ];
      Nice = 10;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ "/srv/sync/health/zepp" ];
      NoNewPrivileges = true;
    };
  };
  systemd.timers.zepp-compress = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* *:15:00";
      Persistent = true;
    };
  };

  users.groups.health = { };
  users.groups.zepp = { };
  users.users.zepp = {
    isSystemUser = true;
    group = "zepp";
    extraGroups = [ "health" ];
    home = "/var/lib/zeppbridge";
    createHome = true;
    description = "ZeppBridge sync service";
  };
  users.users.doc.extraGroups = [ "health" ];

  environment.systemPackages = [ tools syncScript ];

  systemd.tmpfiles.rules = [
    "d /var/lib/zeppbridge 0700 zepp zepp -"
    "d /var/lib/zeppbridge/data 0700 zepp zepp -"
    "d /srv/sync/health 0750 root health -"
    "d /srv/sync/health/zepp 2770 zepp health -"
  ];

  # /srv/sync is 0750 syncthing:gsvault (gs-vault-perms). Grant health execute
  # so zepp/doc can reach /srv/sync/health without listing sibling folders.
  systemd.services.zeppbridge-health-perms = {
    description = "ACL traverse on /srv/sync for health exports";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-tmpfiles-setup.service" "gs-vault-perms.service" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.acl pkgs.coreutils ];
    script = ''
      mkdir -p /srv/sync/health/zepp
      setfacl -m g:health:--x /srv/sync || chmod o+x /srv/sync
      chown root:health /srv/sync/health
      chmod 0750 /srv/sync/health
      chown zepp:health /srv/sync/health/zepp
      chmod 2770 /srv/sync/health/zepp
    '';
  };

  systemd.services.zeppbridge-sync = {

    description = "ZeppBridge cloud sync + dated export for Doc";
    wants = [ "network-online.target" "zeppbridge-health-perms.service" ];
    after = [ "network-online.target" "zeppbridge-health-perms.service" ];
    path = [ tools pkgs.coreutils pkgs.util-linux pkgs.python3 ];
    serviceConfig = {
      Type = "oneshot";
      User = "zepp";
      Group = "zepp";
      SupplementaryGroups = [ "health" ];
      WorkingDirectory = "/var/lib/zeppbridge";
      Environment = [
        "ZEPPBRIDGE_DATA_DIR=/var/lib/zeppbridge/data"
        "ZEPPBRIDGE_STATE_DIR=/var/lib/zeppbridge"
        "ZEPPBRIDGE_EXPORT_ROOT=/srv/sync/health/zepp"
        "ZEPPBRIDGE_CREDENTIAL_STORE=env"
        "ZEPPBRIDGE_CLI=${tools}/bin/zeppbridge-cli"
        "TZ=America/Phoenix"
      ];
      EnvironmentFile = [ "-/var/lib/zeppbridge/token.env" ];
      ExecStart = "${syncScript}/bin/zeppbridge-sync";
      # 4 = history/incremental incomplete; resume next run.
      # Auth failures (3, 8) must stay failed so they are visible.
      SuccessExitStatus = [ "4" ];
      Nice = 10;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      # Include parents so dated mkdir under the export root works.
      ReadWritePaths = [ "/var/lib/zeppbridge" "/srv/sync/health" ];
      NoNewPrivileges = true;
    };
  };

  # Enabled after Advanced auth; fires every 6h.
  systemd.timers.zeppbridge-sync = {
    description = "ZeppBridge sync every 6 hours";
    enable = true; # ship the unit file
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "6h";
      Persistent = true;
      Unit = "zeppbridge-sync.service";
    };
  };
}
