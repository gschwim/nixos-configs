# Host metadata options (role, explicit Home Manager target, management-host
# user list). Kept separate from the agenix wiring in host.nix so headless
# incus guests can import this without pulling age.secrets. The options are
# inert until a consumer sets them; pets import them via host.nix.

{ lib, ... }:
{
  options.my.host = {
    role = lib.mkOption {
      type    = lib.types.enum [ "server" "desktop" ];
      default = "desktop";
      description = ''
        Describes how this host is USED, not its hardware. Drives behavioral
        defaults in other modules (currently: power/sleep behavior; will expand).

        Capabilities (services like incus, and the desktop environment) are
        deliberately NOT gated by role today — server and desktop share one base,
        and any host can enable any capability. Role only stages behavioral
        defaults. We keep the option open to add role-conditional behavior later
        (server-only / desktop-only) as a deliberate choice, not a rule.

          - "server":  headless / always-on. Sleep/suspend disabled by default.
                       A laptop kept on as a fileserver is `role = "server"`.
          - "desktop": interactive workstation. Normal sleep/idle behavior.

        Individual knobs always override the role default — e.g. a desktop
        host that still shouldn't sleep can set
        `my.power.preventSleep.enable = true;` explicitly.
      '';
    };

    homeManagerTarget = lib.mkOption {
      type        = lib.types.nullOr lib.types.str;
      default     = null;
      example     = "linux-x86";
      description = ''
        Optional Home Manager `homeConfigurations` attr, written as
        HOME_MANAGER_TARGET in /etc/nixos-host-info. `homectl` (from
        nix-home-manager) prefers this over hostname and role when the
        name is a real homeConfiguration.

        This is not FLAKE_TARGET. FLAKE_TARGET is the NixOS flake attr
        `nixctl switch` rebuilds, and on pet hosts it stays the hostname
        (so pleiades rebuilds `.#pleiades` and, because that name is also
        a homeConfiguration, homectl deploys it too). Set
        homeManagerTarget when those names differ — a headless guest whose
        NixOS attr is `web01` but whose user profile is `linux-x86`.

        null omits the key. homectl then uses hostname match, a graphical
        desktop, or `role = "server"` (which selects `linux-x86`). An unset
        role with no other match fails the switch; `--fallback` is the
        explicit opt-in to `linux-x86` on headless Linux.
      '';
    };

    management = {
      enable = lib.mkEnableOption "management host (deploys a CA-signed user keypair to listed users)";

      users = lib.mkOption {
        type        = lib.types.listOf lib.types.str;
        default     = [ "schwim" ];
        description = ''
          Users on this host that should have a CA-signed SSH keypair
          deployed to their ~/.ssh/. Each user must already exist on the
          host (this module doesn't create them).

          For each listed user, three artifacts must exist in the repo —
          produced by scripts/provision-user-key.sh:

            secrets/users/<host>_<user>_id_ed25519.age      encrypted priv
                                                            (recipient = the
                                                            host's SSH host key)
            lib/users/<host>_<user>_id_ed25519.pub          pubkey
            lib/users/<host>_<user>_id_ed25519-cert.pub     signed cert

          Missing artifacts cause nix flake check to fail with a "path does
          not exist" error pointing at the missing file — the user fixes
          by running scripts/provision-user-key.sh <host> <user>.

          On the host, on every nixos-rebuild:
            - agenix decrypts the .age file and places id_ed25519 at the
              right path (mode 600, owned by <user>).
            - tmpfiles places id_ed25519.pub and id_ed25519-cert.pub next
              to it (mode 644, owned by <user>).
            - The user can immediately SSH out — receiving hosts trust the
              User CA via my.services.openssh.trustUserCA.
        '';
      };
    };
  };
}
