# guests/workloads/web01-api-gateway.nix  (NEW file, imported from web01.nix)
#
# api.bitrail.com: one hostname for our backend APIs, each under its own path.
# First tenant: VGet, https://api.bitrail.com/vget/... -> the VGet backend on
# this host, http://127.0.0.1:8077 (loopback). nginx strips the /vget
# prefix; the backend is told about it with VGET_ROOT_PATH=/vget so its docs and
# redirects still point at /vget/...
#
# Style follows web01-hass-proxy.nix: same TLS/ACME, same four security headers,
# per-IP rate limits that exempt loopback and 172.16.0.0/16, and a combined-shaped
# access log that CrowdSec already reads (/var/log/nginx/*access.log).
#
# Adding another API later: add a `location /<name>/` block below, modelled on
# /vget/, with its own upstream.
#
# Static API key (Greg, 2026-12-17): every request to api.bitrail.com needs the
# header `X-API-Key: <key>`, otherwise nginx answers 401 JSON. The keys live in a
# root-managed file outside git (services.nginx.apiGateway.apiKeyFile), read by the
# nginx master process as an included map. web01 is a cattle guest with no agenix
# identity (lib/mkGuest.nix), so a manual root-managed file is the pattern here.
#
# Backend service wiring (NOT enabled in this branch yet):
# The VGet NixOS module lives in the VGet repo (flake output
# nixosModules.default, options services.vget-backend.*). nixos-configs pulls
# external flakes in as flake inputs (see allys-website in flake.nix; modules
# receive `inputs` through specialArgs in lib/mkGuest.nix). Once the VGet PR is
# merged, enable it with:
#
#   1. flake.nix, inside `inputs = { ... };`:
#        vget.url = "github:gschwim/VGet/<branch-or-merged-rev>";
#
#   2. guests/workloads/web01.nix, imports list:
#        imports = [ ./7e7-contact.nix ./web01-hass-proxy.nix ./web01-crowdsec.nix
#                    ./web01-api-gateway.nix inputs.vget.nixosModules.default ];
#
#   3. guests/workloads/web01.nix, anywhere in the module body:
#        services.vget-backend = {
#          enable = true;
#          listenAddress = "127.0.0.1";   # default; loopback only
#          port = 8077;
#          rootPath = "/vget";
#          devAuthBypass = true;          # loopback only, behind the X-API-Key gate
#          maxWorkBytes = 8589934592;     # default 8 GiB work-dir cap
#        };
#
#   then `nix flake update vget` (writes the locked rev into flake.lock), commit.
# Not added now: the VGet branch is unpushed, so a vget input would break
# offline evaluation and every other host's flake lock.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.nginx.apiGateway;
  # The VGet backend runs on web01 itself (services.vget-backend, bound to
  # 127.0.0.1:8077), so the upstream is loopback and never leaves the host.
  vgetUpstream = "http://127.0.0.1:8077";

  # web01 runs with recommendedProxySettings = false, so the proxy headers are
  # written out (same set as the hass vhost). Trailing slash on proxy_pass strips
  # the /vget/ prefix: /vget/jobs -> /jobs.
  vgetProxy = ''
    proxy_pass ${vgetUpstream}/;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    # Overwrite, never append: do not trust a client-supplied X-Forwarded-For.
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-Prefix /vget;
    # The key is checked here; the backend does not need it.
    proxy_set_header X-API-Key "";
    proxy_http_version 1.1;
    proxy_set_header Connection "";
  '';

  # Server-Sent Events (/jobs/<id>/events) and large file downloads
  # (/jobs/<id>/file, up to 2 GiB by backend default). No buffering, so progress
  # events reach the client at once and downloads are streamed, not spooled to
  # web01's disk. Long timeouts: a download or an SSE stream can be idle-ish for
  # minutes on a slow link.
  vgetStreaming = ''
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_cache off;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    # Ask any proxy in front (none today) not to buffer either. nginx itself
    # honours an upstream X-Accel-Buffering: no response header by default, and
    # buffering is off here anyway.
    add_header X-Accel-Buffering no always;
  '';

  # NOTE: a location that defines its own add_header does NOT inherit the
  # server-level add_header lines (nginx 1.28 has no add_header_inherit), so the
  # four security headers are repeated wherever X-Accel-Buffering is added.
  # API key gate, placed in every location of this vhost rather than at server
  # level: extraConfig is emitted into the :80 server too, where a server-level
  # if would also hit /.well-known/acme-challenge/ and break certificate renewal.
  # The check runs in the location's rewrite phase, before its return or proxy_pass.
  # default_type sits at location level: nginx rejects it inside an if block
  # ("directive is not allowed here"), so the config would not load.
  apiKeyGate = ''
    default_type application/json;
    if ($api_key_reject) {
        return 401 '{"detail":"missing or invalid API key"}';
    }
  '';

  securityHeaders = ''
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Frame-Options           SAMEORIGIN always;
    add_header X-Content-Type-Options    nosniff always;
    add_header Referrer-Policy           no-referrer always;
  '';
  # Runs as root (+) before nginx checks its config, at start and at reload.
  # If the key file is missing, install an empty map: nginx still starts (so the
  # other vhosts are unaffected) and every key check fails, i.e. 401 for all.
  keyFileGuard = pkgs.writeShellScript "api-gateway-keyfile-guard" ''
    if [ ! -e '${cfg.apiKeyFile}' ]; then
      echo "api-gateway: ${cfg.apiKeyFile} missing; api.bitrail.com will answer 401 to every request" >&2
      install -m 0400 -o root -g nginx /dev/null '${cfg.apiKeyFile}'
    fi
  '';
in
{
  options.services.nginx.apiGateway.apiKeyFile = lib.mkOption {
    type = lib.types.str;
    default = "/etc/nginx/secrets/api-gateway-keys.map";
    description = ''
      File with the accepted X-API-Key values, as nginx map entries, one per line:
        "<key>" 1;
      More than one line allows rotation (old and new key both valid).
      Must be readable by root (nginx reads the config as root); keep it
      root:nginx 0400. Never commit it.
    '';
  };

  config = {
  systemd.services.nginx.serviceConfig.ExecStartPre = [ ("+" + keyFileGuard) ];
  systemd.services."nginx-config-reload".serviceConfig.ExecStartPre =
    lib.mkIf (config.systemd.services ? "nginx-config-reload") [ ("+" + keyFileGuard) ];
  systemd.tmpfiles.rules = [
    "d /etc/nginx/secrets 0750 root nginx -"
  ];

  services.nginx = {
    # log_format must be defined before the server that names it; it goes in
    # commonHttpConfig like hass_access.
    commonHttpConfig = ''
      # nginx "combined" shape, so CrowdSec's nginx-logs parser reads it unchanged.
      # The query string is dropped: GET /vget/jobs/<id>/events and /file accept the
      # session JWT as ?token=..., which must not end up in a log file.
      log_format api_access '$remote_addr - $remote_user [$time_local] '
                            '"$request_method $uri $server_protocol" '
                            '$status $body_bytes_sent "$http_referer" "$http_user_agent"';
    '';

    appendHttpConfig = ''
      # ---- api.bitrail.com ------------------------------------------------------
      # Same definition of internal as the hass vhost: loopback + 172.16.0.0/16
      # (LAN clients arrive via the gateway hairpin as 172.16.0.254).
      geo $api_internal {
          default        0;
          127.0.0.0/8    1;
          ::1            1;
          172.16.0.0/16  1;
      }

      # Job creation only (POST), only from outside. "" = not counted.
      map "$api_internal:$request_method" $api_vget_jobs_key {
          default       "";
          "~^0:POST$"   $binary_remote_addr;
      }
      # 10 new download jobs per minute per internet IP, burst 10.
      limit_req_zone $api_vget_jobs_key zone=api_vget_jobs:10m rate=10r/m;

      # Everything else from outside: a loose cap against hammering.
      map $api_internal $api_ext_key {
          0        $binary_remote_addr;
          default  "";
      }
      limit_req_zone  $api_ext_key zone=api_general:10m rate=300r/m;
      limit_conn_zone $api_ext_key zone=api_conn:10m;

      # Static API key. The accepted keys come from the secret file, never git.
      map $http_x_api_key $api_key_ok {
          default 0;
          include ${cfg.apiKeyFile};
      }
      # 1 = reject with 401. CORS preflight (OPTIONS) never carries custom
      # headers, so it passes through to the backend, which answers CORS itself.
      map "$request_method:$api_key_ok" $api_key_reject {
          default      1;
          "~^OPTIONS:" 0;
          "~:1$"       0;
      }
    '';

    virtualHosts."api.bitrail.com" = {
      forceSSL = true; http2 = false; enableACME = true;   # same as `tls` in web01.nix

      extraConfig = ''
        # Requests are small JSON (URL, optional cookies). Downloads go outward.
        # 1m leaves room for a browser cookie export in POST /vget/jobs.
        client_max_body_size 1m;

        client_header_timeout 15s;
        client_body_timeout   30s;
        send_timeout          3600s;   # large downloads to slow clients

        limit_conn api_conn 40;
        limit_conn_status 429;

        ${securityHeaders}
        access_log /var/log/nginx/api.bitrail.com.access.log api_access;
      '';

      # Unknown paths: nothing here.
      locations."/".extraConfig = apiKeyGate + ''
        return 404 '{"detail":"not found"}';
      '';

      locations."= /vget".extraConfig = apiKeyGate + ''
        return 308 /vget/;
      '';

      locations."/vget/".extraConfig = apiKeyGate + ''
        limit_req zone=api_general burst=100 nodelay;
        limit_req_status 429;
      '' + vgetProxy + vgetStreaming + securityHeaders;

      # Creating a job starts a download on the backend: limit it per internet IP.
      locations."= /vget/jobs".extraConfig = apiKeyGate + ''
        limit_req zone=api_vget_jobs burst=10 nodelay;
        limit_req zone=api_general burst=100 nodelay;
        limit_req_status 429;
      '' + vgetProxy + vgetStreaming + securityHeaders;
    };
  };
};
}
