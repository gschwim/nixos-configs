# grokhq01 — named Incus guest breed.
#
# mkGuest already imports incus-virtual-machine.nix and guests/base.nix
# (cloud-init + networkd, key-only sshd, Docker, my.host.role = "server",
# /etc/nixos-host-info). This directory is the old /etc/nixos overlay:
# guests/local/grokhq01.nix (below) plus the grokhq01-*.nix modules.
#
# GNOME and xrdp stay in ./desktop.nix, which enables them directly.
# Do not set my.desktop.gnome.enable. system-info would then report
# DESKTOP_ENVIRONMENT=gnome, and hmctl would pick linux-x86-desktop
# ahead of role=server. Host-info must stay DESKTOP_ENVIRONMENT=none.
#
# schwim comes from the catalog's default admins set (same account the
# stale base inlined). finn, it, ferb, and the other bots are defined in
# this directory. Leave my.users.extra empty: the catalog's finn entry
# includes the web01-deploy key, which this host does not have.
#
# inputs.nixpkgs-unstable is used only here (tailscale) and in ./derper.nix.
{ config, lib, pkgs, inputs, ... }:
{
  imports = [
    ./desktop.nix
    ./proxy.nix
    ./syncthing.nix
    ./syncthing-health.nix
    ./bots.nix
    ./greg.nix
    ./agent-secrets.nix
    ./grokbot.nix
    ./box-recovery.nix
    ./derper.nix
    ./zeppbridge.nix
    ./housekeeping.nix
    ./lan-trust.nix
    ./incus-cli.nix
    ./oom-protect.nix
    ./ferb-preview.nix
    ./shareboard.nix
  ];

  # Was guests/local/grokhq01.nix.
  services.tailscale.enable = true;
  services.tailscale.package = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system}.tailscale;
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
  networking.firewall.allowedUDPPorts = [ config.services.tailscale.port ];

  users.users.finn = {
    isNormalUser = true;
    description  = "Finn (Grok Bot admin)";
    extraGroups  = [ "wheel" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBMz2qbHIFb71rdfNSez8tECV0WJurCh0V+ere1DULJR finn@grokbot"
    ];
  };

  # Key-only account, so sudo can't prompt for a password.
  security.sudo.extraRules = [
    { users = [ "finn" ]; commands = [ { command = "ALL"; options = [ "NOPASSWD" ]; } ]; }
    { users = [ "it" ]; commands = [ { command = "ALL"; options = [ "NOPASSWD" ]; } ]; }
  ];

  nix.settings.trusted-users = [ "it" ];

  services.openssh.settings.PermitRootLogin = "no";
}
