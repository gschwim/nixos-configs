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

  # ── Local AI: Ollama (CUDA) + Open WebUI ──────────────────────────────────
  # LAN-only (infra100): Ollama API on 11434, Open WebUI in the browser on 8080.
  # No auth on the Ollama API, so neither port is exposed beyond the LAN.
  #
  # Pascal (compute capability 6.1): nixpkgs' default CUDA arch list for 12.8
  # starts at sm_75 (Turing), so build the CUDA backends for sm_61 only.
  # Flash attention is left at Ollama's default (off unless supported).
  services.ollama = {
    enable       = true;
    package      = pkgs.ollama-cuda.override { cudaArches = [ "sm_61" ]; };
    host         = "0.0.0.0";
    port         = 11434;
    openFirewall = true;
  };

  # Native module (open-webui 0.8.12). Talks to the local Ollama only.
  services.open-webui = {
    enable       = true;
    host         = "0.0.0.0";
    port         = 8080;
    openFirewall = true;
    environment.OLLAMA_BASE_URL = "http://127.0.0.1:11434";
  };

  # Models, declared here and pulled/created by gpu01-ai-models.service at boot
  # (a no-op once present; needs internet only on first pull):
  #   bge-m3                    embeddings (1024-dim)
  #   dolphin3:8b               chat
  #   dolphin-mistral-nemo:12b  chat, local copy of
  #                             cognitivecomputations/dolphin-mistral-nemo:12b
  # The upstream 12B sets PARAMETER num_ctx 128000, whose KV cache needs
  # ~16 GiB and fails to load on this 16 GiB-RAM guest, so the local copy caps
  # num_ctx at 8192 (fits 100% on the GPU) and the upstream tag is removed.
  systemd.services.gpu01-ai-models = {
    description = "Pull and prepare the gpu01 Ollama models";
    after       = [ "ollama.service" "network-online.target" ];
    wants       = [ "ollama.service" "network-online.target" ];
    wantedBy    = [ "multi-user.target" ];
    path        = [ config.services.ollama.package ];
    environment.OLLAMA_HOST = "127.0.0.1:11434";
    # The ollama CLI aborts when HOME is unset (root systemd services have none).
    environment.HOME = "/run/gpu01-ai-models";
    serviceConfig = {
      Type            = "oneshot";
      RuntimeDirectory = "gpu01-ai-models";
      RemainAfterExit = true;
      Restart         = "on-failure";
      RestartSec      = "60s";
    };
    script = ''
      ollama pull bge-m3
      ollama pull dolphin3:8b

      upstream=cognitivecomputations/dolphin-mistral-nemo:12b
      if ! ollama show dolphin-mistral-nemo:12b >/dev/null 2>&1; then
        ollama pull "$upstream"
        printf 'FROM %s\nPARAMETER num_ctx 8192\n' "$upstream"           | ollama create dolphin-mistral-nemo:12b -f -
      fi
      if ollama show "$upstream" >/dev/null 2>&1; then
        ollama rm "$upstream"
      fi
    '';
  };

  # Inbound: SSH (22) from the base sshd, plus Ollama (11434) and Open WebUI (8080).
}
