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
    # Role option only. host.nix also wires agenix for management hosts,
    # which cattle do not have (no per-guest age identity).
    ../modules/host-meta.nix
    # Desktop options stay off. system-info reads them to fill
    # DESKTOP_ENVIRONMENT; importing the module does not enable a DE.
    ../modules/desktop
    # Same /etc/nixos-host-info pets get: HOSTNAME, FLAKE_TARGET, ROLE,
    # DESKTOP_ENVIRONMENT, REBUILD_COMMIT.
    ../modules/system-info
  ];

  # Headless. hmctl maps role=server to the CLI profile. With both
  # desktop enables left off, DESKTOP_ENVIRONMENT=none.
  #
  # HOSTNAME and FLAKE_TARGET are networking.hostName, same as pets.
  # web01 sets that to "web01", so the file matches the flake attr nixctl
  # rebuilds, and hmctl ignores FLAKE_TARGET (it is not a homeConfiguration)
  # and uses the role. The generic `guest` image does not set hostName, so
  # the file says "nixos" (the NixOS default) even when cloud-init assigned
  # a launch name. hmctl trusts the file. role=server still selects the
  # CLI profile; nixctl's default target on that image is .#nixos, which is
  # not a nixosConfiguration. A named breed sets networking.hostName.
  my.host.role = "server";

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
    # Incus changes the cloud-init instance-id whenever cloud-init.* config
    # changes (for example re-addressing a guest onto another network), and
    # cloud-init then treats the boot as a new instance. By default its ssh
    # module deletes the SSH host keys and generates new ones, which breaks
    # every client's known_hosts and, for guests that decrypt agenix secrets
    # with their host key, agenix. Keep the keys a guest already has.
    settings.ssh_deletekeys = false;
    # NixOS sshd-keygen is the only owner of guest SSH host keys.
    settings.ssh_genkeytypes = [ ];
  };

  # networkd owns the interfaces (cloud-init writes networkd units). Disable
  # the legacy dhcpcd path so the two don't both manage the same NIC — the
  # "loss of networking" combo NixOS warns about.
  networking.useNetworkd = true;
  networking.useDHCP     = false;

  # (virtualisation.incus.agent.enable is already mkDefault true in nixpkgs'
  # incus-virtual-machine.nix — no need to set it here.)

  # Cloud-init's SSH module runs in cloud-config, after sshd starts, so check
  # only after the final cloud-init stage as well.
  systemd.services.ssh-hostkey-check = {
    description = "Verify served SSH host keys match the keys on disk";
    wantedBy = [ "multi-user.target" ];
    wants = [ "sshd.service" "cloud-config.service" "cloud-final.service" ];
    after = [ "sshd.service" "cloud-config.service" "cloud-final.service" ];
    onFailure = [ "ssh-hostkey-check-failure.service" ];
    path = [
      config.services.openssh.package
      pkgs.gawk
      pkgs.coreutils
      pkgs.hostname
      pkgs.systemd
    ];
    script = builtins.readFile ./ssh-hostkey-check.sh;
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "90s";
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  systemd.services.ssh-hostkey-check-failure = {
    description = "Log SSH host key verification failure";
    path = [ pkgs.systemd pkgs.hostname ];
    script = ''
      echo "ERROR: SSH host key verification failed on $(hostname). The SSH keys served by sshd may not match /etc/ssh. See: journalctl -b -u ssh-hostkey-check.service" \
        | systemd-cat -p err -t ssh-hostkey-check
    '';
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  system.stateVersion = "25.11";
}
