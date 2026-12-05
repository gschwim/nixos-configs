# Cattle NixOS guest — the golden image for disposable incus VMs running Docker
# workloads. Built once with `incus-guest build` and launched as many identical,
# throwaway copies as needed (`incus-guest launch <name>` / `incus-launch`).
#
# CATTLE, not pets: no per-guest hosts/<name>/ dir, no per-guest hostId (the root
# is ext4 on a virtio disk — no ZFS, so the ZFS-hostid gotcha doesn't apply), no
# per-guest agenix key or SSH-CA ceremony. One config, many instances; replace,
# don't babysit. Per-instance identity (hostname, network) is injected by incus
# at launch via cloud-init.
#
# The base VM plumbing (ext4 root, systemd-boot, the incus guest agent) comes
# from nixpkgs' virtualisation/incus-virtual-machine.nix, wired in by
# lib/mkGuest.nix. This file carries only the cattle-specific bits.

{ config, lib, pkgs, ... }:
{
  # schwim user (lib/users.nix catalog via ../modules/users.nix; admin SSH keys
  # from lib/admin-keys.nix) + fleet tooling, INCLUDING
  # the standalone home-manager CLI and the staged ~/.zshrc bootstrap. Importing
  # this is what makes SSH access and home-manager behave IDENTICALLY to the pets
  # (see the plan). Deliberately NOT importing ../modules/services/openssh.nix
  # (CA/agenix host-key machinery — pet-only) or setting my.home-manager.enable
  # (that would bind the home/schwim.nix placeholder and break HM parity).
  imports = [
    ../modules/base
    ../modules/users.nix
    ../modules/services/docker.nix
    # Options only. host.nix also wires agenix for management hosts, which
    # cattle do not have (no per-guest age identity).
    ../modules/host-meta.nix
  ];

  # Headless cattle. First-login homectl reads /etc/nixos-host-info.
  # ROLE=server is the explicit server mapping; HOME_MANAGER_TARGET names
  # the CLI profile (linux-x86: schwim's headless Linux config, not the
  # nixuser docker image and not the desktop profile).
  #
  # HOSTNAME and FLAKE_TARGET are omitted on purpose. FLAKE_TARGET is the
  # NixOS attr `nixctl switch` uses, and cattle hostnames are injected by
  # cloud-init at launch — baking either key here would freeze the
  # build-time name (often "nixos") and homectl would trust the file over
  # `hostname -s`. A breed that needs a different profile overrides
  # my.host.homeManagerTarget. A graphical breed must also stop publishing
  # DESKTOP_ENVIRONMENT=none.
  my.host.role = "server";
  my.host.homeManagerTarget = "linux-x86";

  environment.etc."nixos-host-info".text = ''
    ROLE=${config.my.host.role}
    DESKTOP_ENVIRONMENT=none
  '' + lib.optionalString (config.my.host.homeManagerTarget != null) ''
    HOME_MANAGER_TARGET=${config.my.host.homeManagerTarget}
  '';

  # Docker workloads: default-on for guests. A breed that doesn't want Docker
  # sets `my.services.docker.enable = false;` in its own overlay.
  my.services.docker.enable = lib.mkDefault true;

  # Always-on, key-only sshd. Overrides the on-demand default from
  # nixpkgs' lxc-instance-common.nix; PasswordAuthentication off means the
  # admin keys from base are the only way in — same as the pets.
  services.openssh = {
    enable                          = true;
    startWhenNeeded                 = false;
    settings.PasswordAuthentication = false;
  };

  # Per-instance identity (hostname + network) injected by incus at launch.
  # cloud-init is the SINGLE network manager: it renders config to
  # systemd-networkd. When incus supplies no network-config (a plain NAT
  # launch) cloud-init falls back to DHCP on the primary NIC; when
  # incus-launch supplies a static network-config (the L2 path) cloud-init
  # applies that instead. Same MAC-pinned flow the Ubuntu guests use.
  services.cloud-init = {
    enable         = true;
    network.enable = true;
  };

  # networkd owns the interfaces (cloud-init writes networkd units). Disable
  # the legacy dhcpcd path so the two don't both manage the same NIC — the
  # "loss of networking" combo NixOS warns about.
  networking.useNetworkd = true;
  networking.useDHCP     = false;

  # (virtualisation.incus.agent.enable is already mkDefault true in nixpkgs'
  # incus-virtual-machine.nix — no need to set it here.)

  system.stateVersion = "25.11";
}
