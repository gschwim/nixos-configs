# guests/workloads/web01-crowdsec.nix  (NEW file, imported from web01.nix)
#
# CrowdSec (engine + local API) and its firewall bouncer on web01.
# nixpkgs b77b3de (25.11) has services.crowdsec and services.crowdsec-firewall-bouncer
# (read from source). crowdsec 1.7.2, bouncer 0.0.34.
#
# DEFAULTS CHOSEN (override in spec.md section "Defaults"):
#   - stable nixpkgs crowdsec 1.7.2, NOT nixpkgs-unstable (flake comment: unstable is grokhq01-only)
#   - hub items installed one by one, skipping crowdsecurity/http-technology-probing (needs engine 1.8)
#   - firewall bouncer in iptables mode (web01 firewall stays iptables-nft)
#   - community blocklist + signal sharing left at the module default (ON)
{ config, lib, pkgs, ... }:
let
  stateDir = "/var/lib/crowdsec/state";
in
{
  services.crowdsec = {
    enable = true;
    autoUpdateService = true;          # daily `cscli hub update` (index only; installed items are not upgraded)

    hub = {
      # syslog-logs also carries the non-syslog parser that sets evt.Parsed.program from
      # the acquisition `type:`; without it crowdsecurity/nginx-logs never matches.
      # dateparse-enrich makes events use the log's own timestamp (buckets depend on it).
      parsers = [
        "crowdsecurity/syslog-logs"
        "crowdsecurity/dateparse-enrich"
        "crowdsecurity/nginx-logs"
        "crowdsecurity/http-logs"
      ];
      # crowdsecurity/base-http-scenarios minus http-technology-probing.
      scenarios = [
        "crowdsecurity/http-crawl-non_statics"
        "crowdsecurity/http-probing"
        "crowdsecurity/http-bad-user-agent"
        "crowdsecurity/http-path-traversal-probing"
        "crowdsecurity/http-sensitive-files"
        "crowdsecurity/http-sqli-probing"
        "crowdsecurity/http-xss-probing"
        "crowdsecurity/http-backdoors-attempts"
        "ltsich/http-w00tw00t"
        "crowdsecurity/http-generic-bf"
        "crowdsecurity/http-open-proxy"
        "crowdsecurity/http-admin-interface-probing"
        "crowdsecurity/http-wordpress-scan"
        "crowdsecurity/http-cve-probing"
        "crowdsecurity/http-sap-interface-probing"
        "crowdsecurity/http-generic-test"
        "crowdsecurity/nginx-req-limit-exceeded"
      ];
      collections = [ "crowdsecurity/http-cve" ];
    };

    settings = {
      general.api.server = {
        enable = true;                          # local API for the bouncer (module default: off)
        listen_uri = "127.0.0.1:8080";
      };
      # Written at first start by the module's setup script (`cscli machine add --auto`,
      # `cscli capi register`). No secret ever enters the Nix store or the repo.
      lapi.credentialsFile = "${stateDir}/local_api_credentials.yaml";
      capi.credentialsFile = "${stateDir}/online_api_credentials.yaml";
      # Community blocklist (pull) and signal sharing (push) stay at the module default: ON.
      # To stop sharing:  general.api.server.online_client.sharing = false;
    };

    localConfig = {
      acquisitions = [
        {
          source = "file";
          filenames = [ "/var/log/nginx/*access.log" ];
          labels.type = "nginx";
        }
        # Authelia (passkey.bitrail.com) logs failed 1FA / 2FA / passkey attempts with the
        # real client IP in remote_ip= (nginx overwrites X-Forwarded-For).
        # Read from the log file Authelia writes (web01-authelia.nix: log.file_path), not
        # the journal: crowdsec.service runs with PrivateUsers=true, under which journalctl
        # cannot see other units' messages and the acquisition fails fatally.
        # type "authelia" (not "syslog") makes non-syslog set evt.Parsed.program=authelia,
        # which the bitrail/authelia-logs parser below matches on.
        # Starts at the end of the file: history is not replayed on (re)start.
        {
          source = "file";
          filenames = [ "/var/log/authelia/authelia.log" ];
          labels.type = "authelia";
        }
      ];

      # Authelia log parser, modelled on the hub's LePresidente/authelia-logs (collection
      # LePresidente/authelia) but declared locally and extended: the hub grok only accepts
      # (1FA|Duo|TOTP|U2F), so failed "Passkey" and "WebAuthn" attempts (Authelia 4.39 auth
      # types) were not counted. Adds Passkey, WebAuthn and Password.
      #   Unsuccessful 1FA authentication attempt by user 'x'          -> auth_failed
      #   Unsuccessful TOTP|WebAuthn|Passkey ... by user 'x' [and they are banned until ...]
      #   Unsuccessful 1FA authentication attempt by user ''  + the companion line
      #   Error occurred getting details for user with username input 'x' ... (unknown user)
      # The empty-user line itself is not counted, so an unknown-user attempt counts once.
      parsers.s01Parse = [
        {
          name = "bitrail/authelia-logs";
          description = "Parse Authelia logs (/var/log/authelia/authelia.log)";
          filter = "evt.Parsed.program == 'authelia'";
          pattern_syntax = {
            AUTHELIA_USER = "%{EMAILADDRESS}|%{USERNAME}";
          };
          nodes = [
            {
              filter = ''TrimSpace(evt.Parsed.message) not startsWith "{" && ParseKV(evt.Parsed.message, evt.Unmarshaled, "authelia") in ["", nil]'';
              statics = [ { meta = "log_format"; value = "CLF"; } ];
            }
            {
              filter = ''evt.Unmarshaled.authelia == nil && UnmarshalJSON(evt.Parsed.message, evt.Unmarshaled, "authelia") in ["", nil]'';
              statics = [ { meta = "log_format"; value = "JSON"; } ];
            }
            {
              grok = {
                pattern = "%{WORD:auth_status} (1FA|Passkey|Password|Duo|TOTP|U2F|WebAuthn) authentication attempt (made )?by user '(%{AUTHELIA_USER:user})?'";
                expression = "evt.Unmarshaled.authelia.msg";
              };
              statics = [
                {
                  meta = "log_type";
                  expression = ''evt.Parsed.auth_status == "Unsuccessful" && (evt.Parsed.user not in ["", nil]) ? "auth_failed" : (evt.Parsed.auth_status == "Successful" ? "auth_success" : nil)'';
                }
              ];
            }
            {
              grok = {
                pattern = "Error .* getting details for user with username input '%{AUTHELIA_USER:user}'.*";
                expression = "evt.Unmarshaled.authelia.msg";
              };
              statics = [ { meta = "log_type"; value = "auth_failed"; } ];
            }
            {
              grok = {
                pattern = "^Failed to parse %{WORD:auth_type} request body$";
                expression = "evt.Unmarshaled.authelia.msg";
              };
              statics = [ { meta = "log_type"; value = "auth_failed"; } ];
            }
            {
              filter = "evt.Unmarshaled.authelia != nil";
              onsuccess = "next_stage";
              statics = [ { meta = "service"; value = "authelia"; } ];
            }
          ];
          statics = [
            { meta = "user"; expression = "evt.Parsed.user"; }
            { meta = "target_user"; expression = "evt.Parsed.user"; }
            { target = "evt.StrTime"; expression = "evt.Unmarshaled.authelia.time"; }
            { meta = "source_ip"; expression = "evt.Unmarshaled.authelia.remote_ip"; }
          ];
        }
      ];

      # Never alert on loopback or the infrastructure network (LAN + hairpin source 172.16.0.254).
      parsers.s02Enrich = [
        {
          name = "bitrail/local-whitelist";
          description = "loopback and 172.16.0.0/16 are never banned";
          whitelist = {
            reason = "loopback and 172.16.0.0/16";
            ip = [ "127.0.0.1" "::1" ];
            cidr = [ "127.0.0.0/8" "172.16.0.0/16" ];
          };
        }
      ];

      scenarios = [
        # Greg: the 3rd credential submit from one internet IP within an hour -> ban.
        # Leaky bucket, capacity 2 (the 3rd event overflows), one event leaks per hour.
        {
          type = "leaky";
          name = "bitrail/hass-login-flow-submit";
          description = "3 Home Assistant credential submissions in 1 h from one non-local IP";
          filter = "evt.Meta.log_type == 'http_access-log' && evt.Meta.http_verb == 'POST' && evt.Meta.http_path startsWith '/auth/login_flow/'";
          groupby = "evt.Meta.source_ip";
          capacity = 2;
          leakspeed = "1h";
          blackhole = "5m";
          labels = { service = "http"; type = "bruteforce"; remediation = true; };
        }
        # Sustained hammering of the nginx login limit (429s). 2026-12-16: webhook 429s
        # removed. A 1 h firewall ban drops every port, so legitimate companion-app
        # bursts that hit the webhook limit locked the phones out of HA entirely
        # (Dec 13, 14 and 16). Webhook floods are still capped by the nginx limit.
        {
          type = "leaky";
          name = "bitrail/hass-ratelimit-abuse";
          description = "Repeated nginx 429 (rate limit) responses on hass.bitrail.com login submits";
          filter = "evt.Meta.log_type == 'http_access-log' && evt.Meta.http_status == '429' && evt.Meta.http_path startsWith '/auth/login_flow/'";
          groupby = "evt.Meta.source_ip";
          capacity = 20;
          leakspeed = "10s";
          blackhole = "5m";
          labels = { service = "http"; type = "dos"; remediation = true; };
        }
        # Authelia brute force: failed logins (1FA, TOTP, WebAuthn, passkey) from one IP.
        # Leaky bucket capacity 4: the 5th failure overflows, one failure leaks every 10 min,
        # so a slow guesser still trips it while a couple of typos do not. nginx already
        # limits external login POSTs to 1/min (burst 3-5) and Authelia's own regulation
        # locks after 3 failures in 2 min, so 5 failures means repeated attempts.
        # Loopback and 172.16.0.0/16 are whitelisted above.
        {
          type = "leaky";
          name = "bitrail/authelia-login-bf";
          description = "5 failed Authelia logins from one non-local IP (1 leak / 10 min)";
          filter = "evt.Meta.service == 'authelia' && evt.Meta.log_type == 'auth_failed'";
          groupby = "evt.Meta.source_ip";
          capacity = 4;
          leakspeed = "10m";
          blackhole = "5m";
          labels = {
            service = "authelia";
            type = "bruteforce";
            behavior = "http:bruteforce";
            classification = [ "attack.T1110" ];
            remediation = true;
          };
        }
        # Username spraying: failures against 5 different usernames from one IP.
        {
          type = "leaky";
          name = "bitrail/authelia-user-enum";
          description = "Failed Authelia logins for 5 distinct usernames from one non-local IP";
          filter = "evt.Meta.service == 'authelia' && evt.Meta.log_type == 'auth_failed'";
          groupby = "evt.Meta.source_ip";
          distinct = "evt.Meta.target_user";
          capacity = 4;
          leakspeed = "10m";
          blackhole = "5m";
          labels = {
            service = "authelia";
            type = "bruteforce";
            behavior = "http:bruteforce";
            classification = [ "attack.T1589" "attack.T1110" ];
            remediation = true;
          };
        }
      ];

      # Our scenarios get a 1 h ban; everything else keeps CrowdSec's default 4 h.
      # Listing profiles replaces the module defaults, so they are repeated.
      profiles = [
        {
          name = "hass_1h_ban";
          filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Ip' && Alert.GetScenario() startsWith 'bitrail/hass-'" ];
          decisions = [ { type = "ban"; duration = "1h"; } ];
          on_success = "break";
        }
        {
          name = "authelia_1h_ban";
          filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Ip' && Alert.GetScenario() startsWith 'bitrail/authelia-'" ];
          decisions = [ { type = "ban"; duration = "1h"; } ];
          on_success = "break";
        }
        {
          name = "default_ip_remediation";
          filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Ip'" ];
          decisions = [ { type = "ban"; duration = "4h"; } ];
          on_success = "break";
        }
        {
          name = "default_range_remediation";
          filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Range'" ];
          decisions = [ { type = "ban"; duration = "4h"; } ];
          on_success = "break";
        }
      ];
    };
  };

  # nginx logs are 0640 nginx:nginx in a 0750 dir (nginx unit: UMask=0027, LogsDirectoryMode=0750),
  # so the crowdsec service reads them through the nginx group.
  systemd.services.crowdsec.serviceConfig.SupplementaryGroups = [ "nginx" ];

  # --- CAPI bootstrap (fresh-install fix) --------------------------------------------------
  # nixpkgs b77b3de's crowdsec-setup (ExecStartPre of crowdsec.service) runs
  # "cscli machine add --auto" BEFORE "cscli capi register". With the local API enabled,
  # cscli loads the API server config, including online_client.credentials_path, and fails
  # when online_api_credentials.yaml does not exist yet. On a fresh /var/lib/crowdsec the
  # service therefore never gets as far as registering with the CAPI and restarts forever.
  # The module cannot be reordered from outside (ExecStartPre is a list that starts with a
  # reset entry, so nothing can be inserted before crowdsec-setup), hence a oneshot that runs
  # first: it registers with the CAPI only when the credentials file has no password yet.
  # Once registered it is a no-op (same test the module uses for its own capi step).
  # Wants, not Requires: if the CAPI is unreachable at boot crowdsec still goes through its
  # own 60 s restart cycle, and every start pulls this unit in again until registration works.
  systemd.services.crowdsec-capi-register =
    let
      capiCreds = config.services.crowdsec.settings.capi.credentialsFile;
    in
    {
      description = "Register CrowdSec with the Central API if not yet registered";
      wantedBy = [ "crowdsec.service" ];
      before = [ "crowdsec.service" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      script = ''
        if ${lib.getExe pkgs.gnugrep} -qs '^password:' '${capiCreds}'; then
          exit 0   # already registered
        fi
        rm -f '${capiCreds}'                  # drop an empty or partial file
        /run/current-system/sw/bin/cscli capi register
      '';
      serviceConfig = {
        Type = "oneshot";
        # Same identity and sandbox as the module's own crowdsec units and the bouncer
        # registration unit: cscli (module wrapper) insists on running as the crowdsec user.
        User = config.services.crowdsec.user;
        Group = config.services.crowdsec.group;
        DynamicUser = true;
        ReadWritePaths = [ "/var/lib/crowdsec" "/etc/crowdsec" ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        LockPersonality = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];  # CAPI over HTTPS
        CapabilityBoundingSet = [ "" ];
        UMask = "0077";
      };
    };

  # crowdsec-update-hub: the module runs the whole unit as the (dynamic) crowdsec user, including
  # ExecStartPost=systemctl reload crowdsec.service. An unprivileged user may not reload a system
  # unit (polkit: "Access denied"), so the unit failed with 4/NOPERMISSION every night after the
  # index update had already run. The "+" prefix runs just that one command with full privileges
  # (outside the unit sandbox); `cscli hub update` itself stays fully sandboxed as crowdsec.
  systemd.services.crowdsec-update-hub.serviceConfig.ExecStartPost =
    lib.mkForce [ "+${config.systemd.package}/bin/systemctl reload crowdsec.service" ];

  # ...and once permitted, the reload still fails with "Job type reload is not applicable":
  # nixpkgs b77b3de clears every ExecReload of the upstream crowdsec.service (the " " entry in its
  # ExecReload list) and defines none, so the unit cannot be reloaded at all. Give it back the
  # upstream reload action: SIGHUP, which makes crowdsec re-read parsers, scenarios and the hub.
  systemd.services.crowdsec.serviceConfig.ExecReload =
    lib.mkAfter [ "${pkgs.coreutils}/bin/kill -HUP $MAINPID" ];

  # nixpkgs only has Requires= (no After=) between the bouncer and its registration unit, so on
  # the very first boot the bouncer can start before api-key.cred exists, fail at LoadCredential
  # (status 243/CREDENTIALS) and stay down. Order it behind the registration.
  systemd.services.crowdsec-firewall-bouncer.after = [ "crowdsec-firewall-bouncer-register.service" ];

  services.crowdsec-firewall-bouncer = {
    enable = true;
    # Registration: with crowdsec enabled, registerBouncer.enable defaults to true. The module's
    # crowdsec-firewall-bouncer-register.service runs `cscli bouncers add` as the crowdsec user
    # and stores the key in /var/lib/crowdsec-firewall-bouncer-register/api-key.cred, which the
    # bouncer loads with LoadCredential. Nothing to copy by hand.
    settings = {
      mode = "iptables";                         # = default while networking.nftables.enable is false
      api_url = "http://127.0.0.1:8080";
      # update_frequency = "10s" (module default): a ban reaches iptables within ~10 s.
    };
  };
}
