# guests/workloads/web01-hass-proxy.nix  (NEW file, imported from web01.nix)
#
# Hardening for the Home Assistant reverse proxy, hass.bitrail.com -> 172.16.0.2:8123.
# Replaces the old `"hass.bitrail.com" = tls // { ... };` block in web01.nix
# (that block MUST be deleted there, otherwise the two definitions of
# extraConfig / locations."/".extraConfig are concatenated).
#
# What it does (Greg's decisions, 2026-12-09):
#   1. POST /auth/login_flow/<id>  -> 1r/m per internet IP, burst 2, nodelay, 429
#   2. /api/webhook/               -> 60r/m per internet IP, burst 30, nodelay, 429
#   3. client_max_body_size 16m
#   4. header/body/send timeouts, limit_conn 40 per internet IP, long-lived websocket
#   5. HSTS (no includeSubDomains, no preload), X-Frame-Options, nosniff, Referrer-Policy
#   6. access log in an nginx-"combined"-shaped format for CrowdSec (webhook ids masked)
# 172.16.0.0/16 (LAN, and the UniFi hairpin source 172.16.0.254) and loopback are exempt
# from every limit: their key is "" and nginx does not count an empty key.
{ config, lib, pkgs, ... }:
let
  # web01 runs with recommendedProxySettings = false, so every proxying location
  # repeats the headers (same set as the current hass vhost).
  hassProxy = ''
    proxy_pass http://172.16.0.2:8123;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    # Overwrite, never append: a client-supplied X-Forwarded-For must not reach HA
    # (HA trusts 172.16.0.0/16 as proxies and would otherwise believe the left-most hop
    # for hairpinned LAN requests). web01 is the only proxy in front of HA.
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
  '';
  # HA keeps websockets (/api/websocket), SSE and add-on ingress streams open for
  # hours. The nginx default (60 s without bytes) would drop idle ones.
  hassLongLived = ''
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
  '';
in
{
  services.nginx = {
    # log_format must exist BEFORE the server{} that names it, and
    # appendHttpConfig is emitted AFTER the servers, so it goes in commonHttpConfig.
    commonHttpConfig = ''
      # Same fields, same order as nginx's built-in "combined", so CrowdSec's
      # crowdsecurity/nginx-logs parser reads it unchanged. Two differences:
      #  * the request path is the NORMALISED $uri (decoded, slashes merged): a
      #    client cannot dodge CrowdSec's /auth/login_flow rule with //auth/... or %2f;
      #  * the id in /api/webhook/<id> is masked. HA treats that id as the secret
      #    for the webhook, and it must not sit in a log file.
      log_format hass_access '$remote_addr - $remote_user [$time_local] '
                             '"$request_method $hass_log_req $server_protocol" '
                             '$status $body_bytes_sent "$http_referer" "$http_user_agent"';
    '';

    appendHttpConfig = ''
      # ---- hass.bitrail.com hardening -------------------------------------------
      # Internal = loopback + the whole infrastructure /16. LAN clients reach HA
      # through web01 via the gateway hairpin and show up as 172.16.0.254, which is
      # inside this range. geo matches on $remote_addr (no X-Forwarded-For is trusted).
      geo $hass_internal {
          default        0;
          127.0.0.0/8    1;
          ::1            1;
          172.16.0.0/16  1;
      }

      # Rate-limit keys: "" (empty) means "do not count this request".
      # Login: only the credential submit (POST), only from outside.
      map "$hass_internal:$request_method" $hass_login_key {
          default       "";
          "~^0:POST$"   $binary_remote_addr;
      }
      # Webhooks and connection cap: any method, only from outside.
      map $hass_internal $hass_ext_key {
          0        $binary_remote_addr;
          default  "";
      }

      # nginx only counts per second or per minute (1r/h is rejected), so the real
      # "3 per hour" ban is CrowdSec's (see web01-crowdsec.nix). This is the speed
      # bump in front of it: 3 submits back to back, then 1 per minute.
      limit_req_zone  $hass_login_key  zone=hass_login:1m    rate=1r/m;
      # 2026-12-16: was 60r/m. Greg's Pixel companion app sends ~60 webhook POSTs/min while
      # driving and bursts of up to 60 in one second (queued updates), so 60r/m + burst 30
      # returned 429s to a legitimate phone.
      limit_req_zone  $hass_ext_key    zone=hass_webhook:10m rate=600r/m;
      limit_conn_zone $hass_ext_key    zone=hass_conn:10m;

      # Request target for the access log: normalised path (+ query), webhook id masked.
      # One variable holds the whole thing because nginx prints "-" for an EMPTY variable
      # (a bare $args would log as "-"); inside a map value the pieces are concatenated first.
      map $uri $hass_log_req {
          "~^/api/webhook/"  "/api/webhook/<masked>";   # the id is the whole remainder of the path
          default            "$uri$is_args$args";
      }
    '';

    virtualHosts."hass.bitrail.com" = {
      forceSSL = true; http2 = false; enableACME = true;   # same as `tls` in web01.nix

      extraConfig = ''
        client_max_body_size 16m;

        # Slow-client protection. TLS + SNI, so these per-vhost values apply here.
        client_header_timeout 15s;
        client_body_timeout   30s;
        send_timeout          60s;
        reset_timedout_connection on;

        # Flood protection: at most 40 open connections per internet IP (a browser
        # holds ~6, each phone one websocket, so a household behind one IP fits).
        limit_conn hass_conn 40;
        limit_conn_status 429;

        # HA already sends X-Frame-Options, X-Content-Type-Options and
        # Referrer-Policy itself. Drop its copies so each header appears once,
        # and so nginx's own error pages (429/413/502) carry them too.
        proxy_hide_header X-Frame-Options;
        proxy_hide_header X-Content-Type-Options;
        proxy_hide_header Referrer-Policy;
        proxy_hide_header Strict-Transport-Security;

        # NOTE: add_header here is inherited by every location below ONLY because
        # none of them defines its own add_header. Do not add one to a location
        # (it would silently drop all four); repeat the block there instead.
        # nginx 1.28 has no add_header_inherit.
        add_header Strict-Transport-Security "max-age=31536000" always;
        add_header X-Frame-Options           SAMEORIGIN always;
        add_header X-Content-Type-Options    nosniff always;
        add_header Referrer-Policy           no-referrer always;

        access_log /var/log/nginx/hass.bitrail.com.access.log hass_access;
      '';

      locations."/".extraConfig = hassProxy + hassLongLived;

      # Websocket: listed explicitly so the long timeouts are obviously intended.
      locations."= /api/websocket".extraConfig = hassProxy + hassLongLived;

      # Credential submit step only. GET and the first POST /auth/login_flow (no id)
      # fall through to "/", and /auth/token (companion-app token refresh) is untouched.
      locations."~ ^/auth/login_flow/[^/]+$".extraConfig = ''
        limit_req zone=hass_login burst=2 nodelay;
        limit_req_status 429;
      '' + hassProxy;

      # Companion-app location/sensor updates. burst 120 covers the observed one-second
      # bursts of queued updates (max 60). 2026-12-16: was burst 30.
      locations."/api/webhook/".extraConfig = ''
        limit_req zone=hass_webhook burst=120 nodelay;
        limit_req_status 429;
      '' + hassProxy;
    };
  };
}
