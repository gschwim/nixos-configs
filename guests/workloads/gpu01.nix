# gpu01 — GPU compute guest on iris with the GTX 1080 Ti (Pascal GP102,
# 10de:1b06 + HDMI audio 10de:10ef, IOMMU group 30) passed through.
# Breed: guests/base.nix + this overlay. Flake attr `gpu01`.
#
# Network identity is NOT set here. Like every guest, hostname and the static
# address come from incus/cloud-init at launch (guests/base.nix). gpu01 is
# launched on infra100 at 172.16.0.241:
#
#   incus-launch gpu01 nixos-guest --vm infra100:172.16.0.241 -- \
#     -p default -p cpu-8 -p mem-16GB -p storage-100GB \
#     -c security.secureboot=false
#
# (Launched from the base nixos-guest image, then this breed is deployed onto
# it in place; a later image build would be `incus-guest build --config gpu01`.)
# The GPU is attached while gpu01 is stopped:
#   incus config device add gpu01 gpu gpu gputype=physical pci=0000:42:00.0
# iris must boot with the 1080 Ti bound to vfio-pci (hosts/iris, PR #23).
#
# Deploy config changes from a commit on grokhq01 (finn's web01_deploy key):
#   NIX_SSHOPTS="-i ~/.ssh/web01_deploy -o IdentitiesOnly=yes" \
#     nixos-rebuild switch --flake .#gpu01 \
#     --target-host finn@172.16.0.241 --sudo
# On a host short on disk, build on gpu01 itself instead:
#   ... --target-host finn@172.16.0.241 --build-host finn@172.16.0.241 --sudo

{ config, lib, pkgs, ... }:
{
  # Named instance: pin the hostname cloud-init gave it at launch, so a
  # nixos-rebuild switch doesn't revert it to the NixOS default ("nixos").
  networking.hostName = "gpu01";

  time.timeZone = "America/Phoenix";

  # Let wheel (schwim, finn) push store paths for `nixos-rebuild
  # --target-host`. Wheel already has passwordless sudo, so this grants
  # nothing new.
  nix.settings.trusted-users = [ "root" "@wheel" ];

  # Accounts: admins (schwim) + Finn (sudo, via the catalog), as on web01.
  my.users.sets  = [ "admins" ];
  my.users.extra = [ "finn" ];

  # ── NVIDIA GTX 1080 Ti (Pascal) ──────────────────────────────────────────
  # Pascal needs the proprietary kernel modules: the open modules only support
  # Turing and newer. Pascal is also dropped from NVIDIA 590 onward, so stay on
  # the 580 branch (production = 580.142 in the nixos-25.11 pin).
  # nixpkgs.config.allowUnfree is already true via modules/base.
  hardware.graphics.enable = true;
  services.xserver.videoDrivers = [ "nvidia" ];
  hardware.nvidia = {
    modesetting.enable = true;
    open               = false;
    nvidiaPersistenced = true;
    package            = config.boot.kernelPackages.nvidiaPackages.production;
  };

  environment.systemPackages = with pkgs; [
    pciutils
    nvtopPackages.nvidia
    tmux
    git
    curl
    jq
  ];

  # Inbound: SSH (22) only, opened by the base sshd.
}
