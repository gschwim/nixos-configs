# guests/workloads/web01-authelia.nix  (NEW file, imported from web01.nix)
#
# Standalone Authelia portal at https://passkey.bitrail.com.
# Authelia 4.39.19 from web01's nixpkgs (nixos-25.11, flake.lock rev b77b3de).
# Loopback only: tcp://127.0.0.1:9091. nginx is the only public listener.
#
# STRICT SCOPE: this file adds the passkey.bitrail.com vhost and the Authelia
# service. It does NOT put email.bitrail.com, api.bitrail.com, hass.bitrail.com,
# or any other existing vhost behind Authelia. Those vhosts are unchanged.
# Future *.bitrail.com forward-auth wiring is documented in comments only.
#
# Secrets and the users database live outside git (web01 is a cattle guest with
# no agenix identity, same pattern as /etc/nginx/secrets/api-gateway-keys.map):
#   /etc/authelia/secrets/jwt_secret                 0400 authelia-main:authelia-main
#   /etc/authelia/secrets/storage_encryption_key     0400 authelia-main:authelia-main
#   /etc/authelia/secrets/session_secret             0400 authelia-main:authelia-main
#   /etc/authelia/secrets/oidc_hmac_secret           0400 authelia-main:authelia-main
#   /etc/authelia/secrets/oidc_issuer_private_key    0400 authelia-main:authelia-main
#   /etc/authelia/secrets/smtp_password              0400 authelia-main:authelia-main
#   /var/lib/authelia-main/users.yml                 0600 authelia-main:authelia-main
# Never commit any secret or password hash.
#
# DNS: passkey.bitrail.com CNAME cloud50.bitrail.com is already live.
{ config, lib, pkgs, inputs, ... }:
let
  secretsDir = "/etc/authelia/secrets";
  smtpPasswordFile = config.age.secrets."web01-authelia-smtp-password".path;
  stateDir   = "/var/lib/authelia-main";

  securityHeaders = ''
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Frame-Options           SAMEORIGIN always;
    add_header X-Content-Type-Options    nosniff always;
    add_header Referrer-Policy           no-referrer always;
  '';

  # web01 runs with recommendedProxySettings = false, so the proxy headers are
  # written out. Authelia's nginx integration also needs the forwarded-* set
  # so the portal, WebAuthn RP ID, and OIDC issuer see https://passkey.bitrail.com.
  # X-Forwarded-For is overwritten (never appended): web01 is the only proxy.
  autheliaProxyHeaders = ''
    proxy_set_header Host              $host;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-Host  $host;
    proxy_set_header X-Forwarded-URI   $request_uri;
    proxy_set_header X-Original-URL    $scheme://$http_host$request_uri;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    # Authelia's CSP and session cookies can exceed nginx's default 4k/8k
    # header buffers ("upstream sent too big header"). 32k / 8x32k is enough
    # without the 64x256k example from the Authelia docs.
    proxy_buffer_size       32k;
    proxy_buffers           8 32k;
    proxy_busy_buffers_size 64k;
  '';

  # Fail the unit with a clear message when Finn has not provisioned yet.
  # validate-config (the module's own preStart) would otherwise fail with a
  # less obvious "open ...: no such file" from the secret-file loader.
  secretGuard = pkgs.writeShellScript "authelia-main-secret-guard" ''
    missing=0
    for f in \
      ${secretsDir}/jwt_secret \
      ${secretsDir}/storage_encryption_key \
      ${secretsDir}/session_secret \
      ${secretsDir}/oidc_hmac_secret \
      ${secretsDir}/oidc_issuer_private_key \
      ${smtpPasswordFile} \
      ${stateDir}/users.yml
    do
      if [ ! -r "$f" ]; then
        echo "authelia-main: missing $f (provision once; see the PR / module comments)" >&2
        missing=1
      fi
    done
    exit "$missing"
  '';
in
{
  # agenix for this guest, same pattern as mail01: web01 has no bootstrap age
  # key, so it decrypts with its own SSH host key (root 0600). guests/base.nix
  # sets cloud-init ssh_deletekeys = false so that key survives instance-id
  # changes such as re-addressing.
  imports = [ inputs.agenix.nixosModules.default ];
  age.identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  age.secrets."web01-authelia-smtp-password" = {
    file  = ../../secrets/web01-authelia-smtp-password.age;
    owner = "authelia-main";
    group = "authelia-main";
    mode  = "0400";
  };

  # CLI on PATH so Finn can run `authelia crypto hash generate argon2` and
  # `authelia validate-config` after the first rebuild.
  environment.systemPackages = [ pkgs.authelia ];

  systemd.tmpfiles.rules = [
    "d /etc/authelia 0750 root authelia-main -"
    "d ${secretsDir} 0750 authelia-main authelia-main -"
    # StateDirectory=authelia-main already creates ${stateDir} 0700.
    # users.yml and db.sqlite3 live there, outside git.
    # Authelia log dir + file for CrowdSec (LogsDirectory=authelia below keeps the dir).
    "d /var/log/authelia 0755 authelia-main authelia-main -"
    # Pre-created so the file acquisition always finds it; 0644 so crowdsec can read it.
    "f /var/log/authelia/authelia.log 0644 authelia-main authelia-main -"
  ];

  # /var/log/authelia (0755, owned by authelia-main), writable under ProtectSystem=strict.
  systemd.services.authelia-main.serviceConfig = {
    LogsDirectory = "authelia";
    LogsDirectoryMode = "0755";
  };

  # Keep /var/log/authelia/authelia.log bounded. copytruncate: Authelia keeps its file
  # handle open, and CrowdSec's tail re-reads from the start after the truncate.
  services.logrotate.settings.authelia = {
    files = "/var/log/authelia/authelia.log";
    frequency = "weekly";
    rotate = 4;
    compress = true;
    missingok = true;
    notifempty = true;
    copytruncate = true;
  };

  systemd.services.authelia-main = {
    preStart = lib.mkBefore "${secretGuard}";
    # users.yml is provisioned after the unit exists; restart once it lands.
    # SMTP submission password (KeePass "Pepper Bitrail IMAP+SMTP"), provisioned outside git.
    environment.AUTHELIA_NOTIFIER_SMTP_PASSWORD_FILE = smtpPasswordFile;
    unitConfig.ConditionPathExists = [
      "${secretsDir}/jwt_secret"
      "${stateDir}/users.yml"
    ];
  };

  services.authelia.instances.main = {
    enable = true;
    # pkgs.authelia is 4.39.19 on this nixpkgs pin.

    secrets = {
      jwtSecretFile            = "${secretsDir}/jwt_secret";
      storageEncryptionKeyFile = "${secretsDir}/storage_encryption_key";
      sessionSecretFile        = "${secretsDir}/session_secret";
      oidcHmacSecretFile       = "${secretsDir}/oidc_hmac_secret";
      oidcIssuerPrivateKeyFile = "${secretsDir}/oidc_issuer_private_key";
    };

    settings = {
      theme = "auto";
      # Passkeys preferred; TOTP stays enabled as the fallback second factor.
      default_2fa_method = "webauthn";

      server.address = "tcp://127.0.0.1:9091";

      log = {
        level  = "info";
        format = "text";
        # Also write a log file that CrowdSec can tail: crowdsec.service runs with
        # PrivateUsers=true, so a journalctl acquisition cannot read the journal
        # ("not seeing messages from other users and the system"). keep_stdout keeps
        # the same lines going to journald as before. See web01-crowdsec.nix.
        file_path   = "/var/log/authelia/authelia.log";
        keep_stdout = true;
      };

      totp = {
        disable = false;
        issuer  = "Bitrail";
      };

      # 4.39.19 schema: webauthn.enable_passkey_login (bool) and
      # webauthn.display_name. Confirmed against the v4.39.19 config template
      # and ValidateWebAuthn (enable_passkey_login requires disable = false).
      # discoverability = preferred: the validator warns when passkey login is
      # on and discoverability is left at the default "discouraged".
      webauthn = {
        disable              = false;
        display_name         = "Bitrail";
        enable_passkey_login = true;
        selection_criteria = {
          discoverability   = "preferred";
          user_verification = "preferred";
        };
      };

      authentication_backend = {
        # File backend: no public registration / self-signup. Users are added
        # by editing users.yml (outside git).
        password_reset.disable = false;
        file = {
          path  = "${stateDir}/users.yml";
          watch = true;
        };
      };

      access_control = {
        default_policy = "deny";
        # 4.39.19 rejects default_policy deny with an empty rules list, so the
        # group rules below are required even before any vhost is protected.
        # These rules are inert until a future vhost calls /api/authz/auth-request.
        rules = [
          {
            domain  = [ "*.bitrail.com" ];
            subject = [ "group:admins" ];
            policy  = "two_factor";
          }
          {
            domain  = [ "*.bitrail.com" ];
            subject = [ "group:vget" ];
            policy  = "two_factor";
          }
        ];
      };

      session = {
        # 4.39.19 duration syntax: y/M/w/d/h/m/s (ParseDurationString).
        # Cookie values inherit these session-level defaults.
        # remember_me overrides expiration and disables inactivity when checked;
        # passkey login currently always remembers the session.
        expiration  = "1y";
        inactivity  = "90d";
        remember_me = "1y";
        cookies = [
          {
            domain       = "bitrail.com";
            authelia_url = "https://passkey.bitrail.com";
          }
        ];
      };

      regulation = {
        max_retries = 3;
        find_time   = "2 minutes";
        ban_time    = "5 minutes";
      };

      storage.local.path = "${stateDir}/db.sqlite3";

      # SMTP notifier: mail01 (172.16.6.105:587) authenticated submission,
      # STARTTLS, username pepper@bitrail.com, sender authelia@bitrail.com
      # (an alias of pepper@). Since 2026-12-30 web01 is in dmz106
      # (172.16.6.240) and sends straight to mail01 in the DMZ; the old
      # zimbra01 relay (172.16.4.105) is not reachable from the DMZ.
      # The "authelia-mail" app password on pepper@ is restricted to
      # 172.16.6.240 and stored agenix-encrypted in
      # secrets/web01-authelia-smtp-password.age (recipients: web01's SSH
      # host key, blushda, pleiades). mail01 presents a Let's Encrypt cert
      # for email.bitrail.com, so TLS is verified against that name.
      notifier.smtp = {
        address    = "submission://172.16.6.105:587";
        username   = "pepper@bitrail.com";
        sender     = "Authelia <authelia@bitrail.com>";
        identifier = "web01.bitrail.com";
        tls.server_name = "email.bitrail.com";
      };

      identity_providers.oidc = {
        # hmac_secret and jwks come from the NixOS secrets.*File options
        # (env + a template config file). Do not put them in this attrset.

        # 4.39.19: custom lifespans live under lifespans.custom.<name> and
        # are selected per client with lifespan = "<name>". Refresh tokens
        # rotate on each use (RFC9700), so a 1y refresh_token lifespan slides
        # for as long as VGet keeps refreshing.
        lifespans.custom.vget = {
          refresh_token = "1y";
          access_token  = "1h";
          id_token      = "1h";
        };

        authorization_policies.vget = {
          default_policy = "deny";
          rules = [
            {
              policy  = "two_factor";
              subject = [ "group:vget" "group:admins" ];
            }
          ];
        };

        clients = [
          {
            client_id   = "vget";
            client_name = "VGet";
            public      = true;
            require_pkce = true;
            pkce_challenge_method = "S256";
            authorization_policy  = "vget";
            # 4.39.19 has no application_type option (that landed later).
            # Config validation (validateOIDCClientRedirectURIs) requires each
            # URI to parse and be absolute; it does not restrict the scheme.
            # Custom schemes such as vget:// have been accepted since 4.38.
            # At authorization time the oauth2 library treats a non-http
            # scheme as secure, and allows http only for localhost / loopback
            # (127.0.0.1, ::1). Ports must match exactly (no application_type
            # native any-port matching in 4.39.19).
            redirect_uris = [
              "vget://auth/callback"
              "http://127.0.0.1:8765/callback"
              "http://localhost:8765/callback"
              "https://api.bitrail.com/vget/auth/callback"
            ];
            scopes = [ "openid" "profile" "email" "groups" "offline_access" ];
            grant_types    = [ "authorization_code" "refresh_token" ];
            response_types = [ "code" ];
            lifespan       = "vget";
            # 4.39.19 defaults access_token_signed_response_alg to "none"
            # (opaque tokens). RS256 issues RFC9068 JWT access tokens that a
            # resource server can verify against /jwks.json. ID tokens are
            # already RS256 by default.
            access_token_signed_response_alg = "RS256";
            # query is required for native/desktop loopback and custom-scheme
            # callbacks; form_post covers a browser POST callback.
            response_modes = [ "query" "form_post" ];
            consent_mode   = "auto";
          }
        ];
      };
    };
  };

  services.nginx = {
    commonHttpConfig = ''
      # nginx "combined" shape, so CrowdSec's nginx-logs parser reads it unchanged.
      log_format authelia_access '$remote_addr - $remote_user [$time_local] '
                                 '"$request_method $uri $server_protocol" '
                                 '$status $body_bytes_sent "$http_referer" "$http_user_agent"';
    '';

    appendHttpConfig = ''
      # ---- passkey.bitrail.com --------------------------------------------------
      # Same definition of internal as the hass and api vhosts: loopback +
      # 172.16.0.0/16 (LAN clients arrive via the gateway hairpin as 172.16.0.254).
      geo $authelia_internal {
          default        0;
          127.0.0.0/8    1;
          ::1            1;
          172.16.0.0/16  1;
      }

      # First-factor / second-factor POSTs from outside only. "" = not counted.
      map "$authelia_internal:$request_method" $authelia_login_key {
          default       "";
          "~^0:POST$"   $binary_remote_addr;
      }
      limit_req_zone $authelia_login_key zone=authelia_login:1m rate=1r/m;

      map $authelia_internal $authelia_ext_key {
          0        $binary_remote_addr;
          default  "";
      }
      limit_req_zone  $authelia_ext_key zone=authelia_general:10m rate=300r/m;
      limit_conn_zone $authelia_ext_key zone=authelia_conn:10m;
    '';

    virtualHosts."passkey.bitrail.com" = {
      forceSSL = true; http2 = false; enableACME = true;

      extraConfig = ''
        client_max_body_size 1m;

        client_header_timeout 15s;
        client_body_timeout   30s;
        send_timeout          60s;

        limit_conn authelia_conn 40;
        limit_conn_status 429;

        # Authelia already sends its own CSP / frame headers. Drop the copies
        # that would duplicate the four nginx headers below.
        proxy_hide_header X-Frame-Options;
        proxy_hide_header X-Content-Type-Options;
        proxy_hide_header Referrer-Policy;
        proxy_hide_header Strict-Transport-Security;

        # NOTE: add_header here is inherited by locations ONLY because none of
        # them defines its own add_header. nginx 1.28 has no add_header_inherit.
        ${securityHeaders}

        access_log /var/log/nginx/passkey.bitrail.com.access.log authelia_access;
      '';

      locations."/" = {
        extraConfig = ''
          limit_req zone=authelia_general burst=100 nodelay;
          limit_req_status 429;
          proxy_pass http://127.0.0.1:9091;
        '' + autheliaProxyHeaders;
      };

      # Credential submits. GET of the portal UI falls through to /.
      locations."= /api/firstfactor".extraConfig = ''
        limit_req zone=authelia_login burst=3 nodelay;
        limit_req zone=authelia_general burst=100 nodelay;
        limit_req_status 429;
        proxy_pass http://127.0.0.1:9091;
      '' + autheliaProxyHeaders;

      locations."/api/secondfactor/" = {
        extraConfig = ''
          limit_req zone=authelia_login burst=5 nodelay;
          limit_req zone=authelia_general burst=100 nodelay;
          limit_req_status 429;
          proxy_pass http://127.0.0.1:9091;
        '' + autheliaProxyHeaders;
      };

      # -------------------------------------------------------------------
      # FUTURE forward-auth (NOT wired to any existing vhost).
      #
      # When a later change protects e.g. hass.bitrail.com, that vhost (not
      # this one) would add an internal authz location and auth_request:
      #
      #   location /internal/authelia/authz {
      #     internal;
      #     proxy_pass http://127.0.0.1:9091/api/authz/auth-request;
      #     proxy_pass_request_body off;
      #     proxy_set_header Content-Length "";
      #     proxy_set_header X-Original-Method $request_method;
      #     proxy_set_header X-Original-URL $scheme://$http_host$request_uri;
      #     proxy_set_header X-Forwarded-For $remote_addr;
      #     proxy_set_header X-Forwarded-Proto $scheme;
      #     proxy_set_header X-Forwarded-Host $host;
      #     proxy_set_header X-Forwarded-URI $request_uri;
      #     proxy_buffers 4 32k;
      #   }
      #
      #   # inside the protected location:
      #   auth_request /internal/authelia/authz;
      #   auth_request_set $user   $upstream_http_remote_user;
      #   auth_request_set $groups $upstream_http_remote_groups;
      #   error_page 401 =302 https://passkey.bitrail.com/?rd=$scheme://$http_host$request_uri;
      #
      # Do not copy that snippet onto email.bitrail.com, api.bitrail.com,
      # hass.bitrail.com, or any other live vhost in this change.
      # -------------------------------------------------------------------
    };
  };
}
