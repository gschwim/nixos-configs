# mail01 — Stalwart + Bulwark mail guest on dmz106.
# Breed: guests/base.nix + this directory. Flake attr `mail01`.
#
# mkGuest already imports incus-virtual-machine.nix and guests/base.nix
# (cloud-init + networkd, key-only sshd, Docker default-on, my.host.role =
# "server", fleet admin keys, /etc/nixos-host-info). This overlay pins the
# hostname, turns Docker off, and adds the native mail stack.
#
# Live instance (already launched on pleiades):
#   172.16.6.105/24 on dmz106, gw 172.16.6.254, 4 vCPU, 16 GiB RAM,
#   200 GiB ZFS-backed root. DNS on dmz106 is the gateway (LAN DNS
#   172.16.1.253 is blocked from the DMZ).
#
# Promote / rebuild (same workflow as web01):
#   nixos-rebuild switch --flake .#mail01 \
#     --target-host finn@172.16.6.105 --sudo
#
# HTTPS termination sits on web01 at email.bitrail.com, which
# reverse-proxies Bulwark (:3000) and Stalwart HTTP/JMAP/CalDAV/CardDAV
# (:8080). During the zimbra01 migration, outbound mail and unknown
# local-domain recipients relay through 172.16.4.105:25.
#
# Packages:
#   nixos-25.11 (flake nixpkgs b77b3de): stalwart-mail 0.14.1, elasticsearch
#     7.17.27. 0.14.1 is too old for Bulwark 1.26 (needs Stalwart >= 1.0.3)
#     and still uses the TOML services.stalwart-mail module.
#   nixpkgs-unstable pin c555305: stalwart_1 1.2.0, stalwart-cli 2.0.1,
#     nodejs_24 24.22.3. Stalwart 1.x stores config in RocksDB; the 25.11
#     module cannot drive it, so this overlay runs a native systemd unit.
#   Elasticsearch stays on 25.11's 7.17.27 (unstable still ships 7.17 only).
{ config, lib, pkgs, inputs, ... }:
let
  pkgsUnstable = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};

  # Flip to true at MX cutover to open 25/465/587/993 on every interface.
  openPublicMailPorts = true;

  bulwarkSecret = config.age.secrets."mail01-bulwark-session-secret".path;

  # Public JMAP URL browsers use. web01 terminates HTTPS and proxies to
  # mail01:8080. Browsers talk to Stalwart directly (Bulwark does not
  # reverse-proxy mailbox traffic).
  jmapPublicUrl = "https://email.bitrail.com";

  # TLS certificate for IMAP/SMTP (993, 465, 587, and STARTTLS on 25).
  # NixOS ACME (lego) on mail01 gets a Let's Encrypt certificate with a
  # DNS-01 challenge through Cloudflare, so issuance does not depend on where
  # the name resolves.
  # Files: /var/lib/acme/${tlsCertName}/{fullchain.pem,key.pem}, group
  # stalwart-mail, key group-readable (0640).
  #
  # The Cloudflare API token (Zone:Read + Zone:DNS:Edit on bitrail.com and scottsdaleflyingclub.org)
  # is the agenix secret secrets/mail01-cloudflare-dns-api-token.age. Until
  # that file is committed, ACME stays off and nothing else changes.
  #
  # Public mail cutover: the same certificate also covers email.bitrail.com
  # (clients and webmail), smtp.bitrail.com (the MX name) and
  # server.bitrail.com (mail01's HELO name; the PTR of 184.183.25.50).
  tlsCertName = "email.bitrail.com";
  tlsCertExtraNames = [
    "smtp.bitrail.com"
    "server.bitrail.com"
    "imap.bitrail.com"
    "mail.bitrail.com"
    "smtp.scottsdaleflyingclub.org"
  ];
  cloudflareTokenSecret = ../../../secrets/mail01-cloudflare-dns-api-token.age;
  tlsAcmeEnabled = builtins.pathExists cloudflareTokenSecret;

  bulwarkStandalone = pkgsUnstable.stdenv.mkDerivation {
    pname = "bulwark-webmail";
    version = "1.26.2";
    src = pkgsUnstable.fetchurl {
      url = "https://github.com/bulwarkmail/webmail/releases/download/1.26.2/bulwark-standalone-1.26.2-linux-amd64.tar.gz";
      hash = "sha256-OuWdj6ZmPDZ9GMgx21x9VDKTr1+a7UOD60j/cm1aj2o=";
    };
    nativeBuildInputs = [
      pkgsUnstable.makeWrapper
    ];
    buildInputs = [
      pkgsUnstable.nodejs_24
    ];
    dontBuild = true;
    # Do not run autoPatchelf on this tarball. Its only dynamic ELF files are
    # sharp's prebuilt libvips and addon, which already find libstdc++ through
    # the Node process. patchelf 0.15 moves libvips' .init/.plt to the end of
    # the file but leaves DT_INIT at 0x25c, so the first request that loads
    # sharp (e.g. /api/pwa-icon/180) jumped into the ELF header and killed
    # Bulwark with SIGSEGV. The bundled esbuild is static and needs no patching.
    # The official standalone tarball is the supported Node deployment
    # (docs.bulwarkmail.org/deployment/manual). A from-source Next.js 16
    # build needs a 4 GiB heap, Node 22.23.4+/24.22.1+/26.15.1+, and a
    # lockfile rebuild; 25.11's nodejs tops out at 24.x and the unstable
    # pin's nodejs_26 is 26.14.0 (below Bulwark's 26.15.1 floor).
    # nodejs_24 on this pin is 24.22.3, which meets the floor.
    installPhase = ''
      runHook preInstall
      mkdir -p $out/lib/bulwark $out/bin
      # fetchurl unpacks the tarball with source root bulwark-standalone/.
      cp -a . $out/lib/bulwark/
      # The tarball ships both glibc and musl sharp builds; only glibc is used.
      rm -rf $out/lib/bulwark/node_modules/@img/sharp-linuxmusl-x64
      rm -rf $out/lib/bulwark/node_modules/@img/sharp-libvips-linuxmusl-x64
      makeWrapper ${pkgsUnstable.nodejs_24}/bin/node $out/bin/bulwark \
        --add-flags $out/lib/bulwark/server.js
      runHook postInstall
    '';
  };

  fuzzyProxy = pkgs.writeScript "es-fuzzy-proxy" ''
    #!${pkgs.python3.interpreter}
    ${builtins.readFile ./es-fuzzy-proxy.py}
  '';
  ngramApply = pkgs.writeScript "es-ngram-apply" ''
    #!${pkgs.python3.interpreter}
    ${builtins.readFile ./es-ngram-apply.py}
  '';
  # Stalwart 1.2 exits on SIGHUP, so "systemctl reload stalwart-mail" must not
  # signal it. ExecReload runs this instead: it asks Stalwart to re-read its TLS
  # certificates through the ReloadTlsCertificates action, using the apply API
  # key (Mail01 Apply needs actionReloadTlsCertificates). The "+" prefix runs it
  # as root outside the service sandbox, so it can read the root-only key.
  stalwartReloadTls = pkgs.writeShellApplication {
    name = "mail01-stalwart-reload-tls";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # stalwart-cli caches under $HOME/.cache; the service runs with
      # HOME=/var/empty on a read-only /var.
      export HOME=/tmp XDG_CACHE_HOME=/tmp
      KEY_FILE=/run/agenix/mail01-stalwart-apply-api-key
      [ -r "$KEY_FILE" ] || { echo "stalwart-reload-tls: missing $KEY_FILE" >&2; exit 1; }
      STALWART_TOKEN="$(tr -d '\n' < "$KEY_FILE")"
      export STALWART_TOKEN
      [ -n "$STALWART_TOKEN" ] || { echo "stalwart-reload-tls: $KEY_FILE is empty" >&2; exit 1; }
      exec ${lib.getExe pkgsUnstable.stalwart-cli} --no-color --url http://127.0.0.1:8080 create Action/ReloadTlsCertificates --json '{}'
    '';
  };

  stalwartApply = pkgs.writeShellApplication {
    name = "mail01-stalwart-apply";
    runtimeInputs = with pkgs; [ curl coreutils jq openssl systemd python3 ];
    text = ''
      PATH=${pkgsUnstable.stalwart-cli}/bin:$PATH
    '' + builtins.readFile ./stalwart-apply.sh;
  };

  everydayPlan = pkgs.writeText "stalwart-plan.ndjson" (import ./stalwart-plan.nix { inherit lib; });
  bootstrapPlan = pkgs.writeText "stalwart-bootstrap.ndjson" (builtins.readFile ./stalwart-bootstrap.ndjson);

  # Bind the plans to this build so the new command can prepare the role
  # before NixOS switches to this generation.
  stalwartBootstrap = pkgs.writeScriptBin "mail01-stalwart-bootstrap" (''
    #!${pkgs.python3.interpreter} -I
    import os
    os.environ["PATH"] = "${lib.makeBinPath [ pkgsUnstable.stalwart-cli pkgs.systemd pkgs.coreutils ]}"
    BOOTSTRAP_PLAN = "${bootstrapPlan}"
    EVERYDAY_PLAN = "${everydayPlan}"
  '' + builtins.readFile ./stalwart-bootstrap.py);

  ipv4Rule = source: port:
    "ip saddr ${source} tcp dport ${toString port} accept";
  # Keep the PWA install prompt hidden. Remote images stay blocked until the
  # user loads them for a message or trusts the sender.
  bulwarkPolicy = pkgs.writeText "bulwark-policy.json" (builtins.toJSON {
    organisation.devices.noInstallPrompt = true;
    defaults.externalContentPolicy = "ask";
    # Keep sender favicons (DuckDuckGo) and BIMI logo lookups off.
    restrictions.senderFavicons = { locked = true; value = false; };
    features = {
      pluginsEnabled = false;
      # Load requested images directly in the user's browser.
      remoteContentProxyEnabled = false;
    };
  });
in
{
  # agenix for this guest only. Guests have no bootstrap age key, so mail01
  # decrypts with its own SSH host key (root 0600), which is a recipient of
  # secrets/mail01-stalwart-apply-api-key.age (see secrets/secrets.nix).
  imports = [ inputs.agenix.nixosModules.default ];
  age.identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  age.secrets."mail01-stalwart-apply-api-key" = {
    file  = ../../../secrets/mail01-stalwart-apply-api-key.age;
    owner = "root";
    group = "root";
    mode  = "0400";
  };
  age.secrets."mail01-bulwark-session-secret" = {
    file  = ../../../secrets/mail01-bulwark-session-secret.age;
    owner = "bulwark";
    group = "bulwark";
    mode  = "0400";
  };
  age.secrets."mail01-migrate-password" = {
    file  = ../../../secrets/mail01-migrate-password.age;
    owner = "root";
    group = "root";
    mode  = "0400";
  };

  # Cloudflare DNS-01 token for the IMAP/SMTP certificate (optional until
  # secrets/mail01-cloudflare-dns-api-token.age is committed).
  age.secrets."mail01-cloudflare-dns-api-token" = lib.mkIf tlsAcmeEnabled {
    file  = cloudflareTokenSecret;
    owner = "root";
    group = "root";
    mode  = "0400";
  };

  security.acme = lib.mkIf tlsAcmeEnabled {
    acceptTerms    = true;
    defaults.email = "schwim@bitrail.com";
    certs.${tlsCertName} = {
      extraDomainNames = tlsCertExtraNames;
      dnsProvider = "cloudflare";
      # lego reads CF_DNS_API_TOKEN_FILE; systemd loads the credential as
      # root, so the token stays root-only on disk.
      credentialFiles."CF_DNS_API_TOKEN_FILE" =
        config.age.secrets."mail01-cloudflare-dns-api-token".path;
      # dmz106 cannot use LAN DNS; the gateway and public resolvers both work.
      dnsResolver = "1.1.1.1:53";
      group = "stalwart-mail";
      # Reload, never restart, when a new certificate is installed. The reload
      # runs stalwartReloadTls (ReloadTlsCertificates action), not SIGHUP.
      reloadServices = [ "stalwart-mail.service" ];
    };
  };

  networking.hostName = "mail01";
  time.timeZone = "America/Phoenix";

  nix.settings.trusted-users = [ "root" "@wheel" ];

  my.services.docker.enable = false;

  # admins (schwim) from the catalog default, plus Finn (deploy/sudo) and
  # Ferb, matching web01. Base already carries the fleet admin SSH keys.
  my.users.sets  = [ "admins" ];
  my.users.extra = [ "finn" "ferb" ];

  # Default-deny inbound. SSH is not opened globally.
  services.openssh.openFirewall = false;
  networking.firewall.enable = true;
  networking.firewall.allowedTCPPorts =
    lib.mkIf openPublicMailPorts [ 25 465 587 993 ];

  networking.firewall.extraInputRules = ''
    ${ipv4Rule "172.16.0.0/24" 22}
    ${ipv4Rule "172.16.4.105" 25}
    ${ipv4Rule "172.16.0.240" 3000}
    ${ipv4Rule "172.16.0.240" 8080}
    # web01 in dmz106 (172.16.6.240). The infra100 entries above are removed
    # once web01 has moved.
    ${ipv4Rule "172.16.6.240" 3000}
    ${ipv4Rule "172.16.6.240" 8080}
    # LAN IMAP/SMTP submission during coexistence (grokhq01 + users1).
    ${ipv4Rule "172.16.0.225" 465}
    ${ipv4Rule "172.16.0.225" 587}
    ${ipv4Rule "172.16.0.225" 993}
    ${ipv4Rule "172.16.1.0/24" 465}
    ${ipv4Rule "172.16.1.0/24" 587}
    ${ipv4Rule "172.16.1.0/24" 993}
  '';
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -p tcp -s 172.16.0.0/24 --dport 22 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.4.105 --dport 25 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.0.240 --dport 3000 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.0.240 --dport 8080 -j nixos-fw-accept
    # web01 in dmz106 (172.16.6.240). The infra100 entries above are removed
    # once web01 has moved.
    iptables -A nixos-fw -p tcp -s 172.16.6.240 --dport 3000 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.6.240 --dport 8080 -j nixos-fw-accept
    # LAN IMAP/SMTP submission during coexistence (grokhq01 + users1).
    iptables -A nixos-fw -p tcp -s 172.16.0.225 --dport 465 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.0.225 --dport 587 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.0.225 --dport 993 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.1.0/24 --dport 465 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.1.0/24 --dport 587 -j nixos-fw-accept
    iptables -A nixos-fw -p tcp -s 172.16.1.0/24 --dport 993 -j nixos-fw-accept
  '';

  environment.systemPackages = [
    pkgsUnstable.stalwart_1
    pkgsUnstable.stalwart-cli
    stalwartApply
    stalwartBootstrap
  ];

  environment.etc."stalwart-mail/plan.ndjson".source = everydayPlan;
  environment.etc."stalwart-mail/tls-cert.sh".source = ./stalwart-tls-cert.sh;
  environment.etc."stalwart-mail/bootstrap.ndjson".source = bootstrapPlan;
  # info@ delivery Sieve script (forwarding to the info-forward list), installed
  # by mail01-stalwart-apply.
  environment.etc."stalwart-mail/info-forward.sieve".source = ./info-forward.sieve;
  environment.etc."stalwart-mail/info-sieve-apply.py".source = ./info-sieve-apply.py;

  users.groups.stalwart-mail = { };
  users.users.stalwart-mail = {
    isSystemUser = true;
    group = "stalwart-mail";
  };
  users.groups.bulwark = { };
  users.users.bulwark = {
    isSystemUser = true;
    group = "bulwark";
    home = "/var/lib/bulwark";
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/stalwart-mail 0750 stalwart-mail stalwart-mail -"
    "d /var/lib/stalwart-mail/db 0750 stalwart-mail stalwart-mail -"
    "d /var/lib/stalwart-mail/etc 0750 stalwart-mail stalwart-mail -"
    "d /var/lib/elasticsearch 0700 elasticsearch elasticsearch -"
    "d /var/lib/bulwark 0750 bulwark bulwark -"
    "d /var/lib/bulwark/admin 0750 bulwark bulwark -"
    "d /var/lib/bulwark/admin-state 0750 bulwark bulwark -"
    "d /var/lib/bulwark/telemetry 0750 bulwark bulwark -"
    "d /var/lib/bulwark/settings 0750 bulwark bulwark -"
    "d /var/lib/bulwark/plugin-secrets 0700 bulwark bulwark -"
    "d /var/lib/bulwark/version-check 0750 bulwark bulwark -"
    "d /var/lib/bulwark/license 0750 bulwark bulwark -"
  ];

  # Data-store pointer only. Listeners, search store, and relay live in
  # RocksDB and are applied with mail01-stalwart-apply after first boot.
  environment.etc."stalwart-mail/config.json".text = builtins.toJSON {
    "@type" = "RocksDb";
    path = "/var/lib/stalwart-mail/db";
  };

  systemd.services.stalwart-mail = {
    description = "Stalwart Mail 1.x (native, no Docker)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "es-fuzzy-proxy.service" ];
    wants = [ "network-online.target" ];
    # Advertise the public HTTPS URL in /jmap/session and OAuth/OIDC discovery
    # documents (behind web01's reverse proxy, Stalwart otherwise falls back to
    # the local hostname https://mail01). SMTP HELO/greeting stays untouched.
    environment = {
      STALWART_PUBLIC_URL = jmapPublicUrl;
    };
    serviceConfig = {
      User = "stalwart-mail";
      Group = "stalwart-mail";
      ExecStart = "${lib.getExe pkgsUnstable.stalwart_1} --config=/etc/stalwart-mail/config.json";
      Restart = "on-failure";
      RestartSec = 5;
      LimitNOFILE = 65536;
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      # "systemctl reload stalwart-mail" makes Stalwart re-read its TLS
      # certificates through the ReloadTlsCertificates action, without a
      # restart. Never use SIGHUP: Stalwart 1.2 exits on it. The ACME renewal
      # hook and mail01-stalwart-apply use this reload. Without ExecReload,
      # systemd's try-reload-or-restart would restart the service instead.
      ExecReload = "+${lib.getExe stalwartReloadTls}";
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      StateDirectory = "stalwart-mail";
      # Stalwart logs to /var/log/stalwart (Tracer path); ProtectSystem=strict
      # otherwise leaves that directory unwritable and the logs are lost.
      LogsDirectory = "stalwart";
      LogsDirectoryMode = "0750";
      ReadWritePaths = [ "/var/lib/stalwart-mail" ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  services.elasticsearch = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = 9200;
    single_node = true;
    extraJavaOptions = [ "-Xms1g" "-Xmx2g" ];
    extraConf = ''
      xpack.security.enabled: false
      http.host: 127.0.0.1
    '';
  };

  systemd.services.es-fuzzy-proxy = {
    description = "Elasticsearch fuzzy-match proxy (127.0.0.1:9201)";
    wantedBy = [ "multi-user.target" ];
    after = [ "elasticsearch.service" ];
    requires = [ "elasticsearch.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3.interpreter} -I ${fuzzyProxy}";
      Restart = "on-failure";
      RestartSec = 2;
      DynamicUser = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
    };
  };

  systemd.services.es-ngram-apply = {
    description = "Apply substr_ngram analyzer on Stalwart Elasticsearch indices";
    after = [ "elasticsearch.service" ];
    requires = [ "elasticsearch.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3.interpreter} -I ${ngramApply}";
      DynamicUser = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };
  systemd.timers.es-ngram-apply = {
    wantedBy = [ "timers.target" ];
    after = [ "elasticsearch.service" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
      Unit = "es-ngram-apply.service";
    };
  };

  systemd.services.bulwark = {
    description = "Bulwark Webmail (native Node, no Docker)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "stalwart-mail.service" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = [ bulwarkSecret ];
    environment = {
      NODE_ENV = "production";
      PORT = "3000";
      HOSTNAME = "0.0.0.0";
      JMAP_SERVER_URL = jmapPublicUrl;
      JMAP_INTERNAL_SERVER_URL = "http://127.0.0.1:8080";
      # Allow users to load remote images per message; disable other outbound
      # Bulwark features individually. Sender icons are disabled by policy.json.
      NO_THIRD_PARTY_TRAFFIC = "false";
      BULWARK_TELEMETRY = "off";
      BULWARK_TELEMETRY_ERRORS = "off";
      BULWARK_UPDATE_CHECK = "off";
      BULWARK_LICENSE_SYNC = "off";
      CONNECTOR_ENABLED = "false";
      OTEL_SDK_DISABLED = "true";
      COOKIE_SECURE = "true";
      SESSION_SECRET_FILE = bulwarkSecret;
      SETTINGS_SYNC_ENABLED = "true";
      ADMIN_CONFIG_DIR = "/var/lib/bulwark/admin";
      ADMIN_STATE_DIR = "/var/lib/bulwark/admin-state";
      TELEMETRY_DATA_DIR = "/var/lib/bulwark/telemetry";
      SETTINGS_DATA_DIR = "/var/lib/bulwark/settings";
      PLUGIN_SECRETS_DIR = "/var/lib/bulwark/plugin-secrets";
      VERSION_CHECK_DATA_DIR = "/var/lib/bulwark/version-check";
      LICENSE_DATA_DIR = "/var/lib/bulwark/license";
      NEXT_TELEMETRY_DISABLED = "1";
    };
    serviceConfig = {
      User = "bulwark";
      Group = "bulwark";
      WorkingDirectory = "${bulwarkStandalone}/lib/bulwark";
      ExecStartPre = pkgs.writeShellScript "bulwark-policy" ''
        # Replace the existing policy atomically before Bulwark starts; tmpfiles
        # f would leave an existing file unchanged.
        ${pkgs.coreutils}/bin/install -m 0640 ${bulwarkPolicy} /var/lib/bulwark/admin/.policy.json.tmp
        ${pkgs.coreutils}/bin/mv -f /var/lib/bulwark/admin/.policy.json.tmp /var/lib/bulwark/admin/policy.json
      '';
      ExecStart = "${bulwarkStandalone}/bin/bulwark";
      Restart = "on-failure";
      RestartSec = 2;
      ReadWritePaths = [ "/var/lib/bulwark" ];
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };
}
