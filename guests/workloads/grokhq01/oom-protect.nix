# grokhq01 OOM protection (2026-12-29).
#
# On 2026-12-29 a python3 verification job run over SSH as finn (session-5599,
# started 15:37 MST) grew to about 4.7 GB RSS. The host has 7.7 GB RAM and no
# swap, so the kernel global OOM killer fired at 16:03 and 16:16 MST. It killed
# grokbot-app first (oom_score_adj 300), and tailscaled restarted at 16:12.
#
# This module:
#   1. adds zram swap (compressed RAM) so the kernel has somewhere to reclaim to;
#   2. makes grokbot-app, tailscaled, derper and syncthing the last to be killed;
#   3. caps finn's user slice (uid 1000), and gives every other user slice a
#      looser default cap, so one bot job hits its own cgroup limit instead of
#      taking the whole host down.
{ pkgs, ... }:
{
  # 1. zram swap. Kernel 6.12.90 has CONFIG_ZRAM=m with zstd.
  #    50% of 7.7 GB is about 3.8 GB of swap space; zstd typically compresses
  #    anonymous memory 2-3x, so it costs roughly 1.3-1.9 GB of RAM when full.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
  };

  # 2. Protect the services the box and sync depend on.
  #    grokbot-app is a system service (runs as schwim), not a user service.
  systemd.services.grokbot-app.serviceConfig.OOMScoreAdjust = -900;
  systemd.services.tailscaled.serviceConfig.OOMScoreAdjust = -900;
  systemd.services.derper.serviceConfig.OOMScoreAdjust = -900;
  systemd.services.syncthing.serviceConfig.OOMScoreAdjust = -900;

  # 3a. Default cap for every per-user slice (user-<uid>.slice).
  #     Bot accounts other than finn use well under 100 MB today, so 6G is
  #     generous; it only stops a single account from exhausting 7.7 GB.
  #     Must be a drop-in directory user-.slice.d/: systemd applies drop-ins from the
  #     dash-truncated prefix to every user-<uid>.slice. A plain unit file named
  #     user-.slice (what systemd.slices."user-" writes) would not apply to them.
  #     Installed through systemd.packages, which copies *.d drop-in directories into
  #     /etc/systemd/system (environment.etc cannot write inside that generated directory).
  systemd.packages = [
    (pkgs.writeTextDir "etc/systemd/system/user-.slice.d/50-oom-protect.conf" ''
      [Slice]
      MemoryHigh=5500M
      MemoryMax=6G
    '')

  # 3b. finn (uid 1000) runs admin and migration jobs over SSH, and derper runs
  #     as finn but as a system service, so it is not in this slice.
  #     Idle, the slice holds about 100 MB of anonymous memory (plus reclaimable
  #     page cache). 4500M leaves about 3 GB for system.slice, which holds
  #     grokbot-app (~1 GB), syncthing (~450 MB) and the maildemo containers
  #     (~1.5 GB). MemoryHigh starts reclaim before the hard limit.
  #     Drop-ins override a unit file, so the user-.slice.d default above would replace the
  #     values of a plain user-1000.slice unit file. Use a drop-in for finn whose name sorts
  #     after 50-oom-protect.conf, so it wins for uid 1000 only.
    (pkgs.writeTextDir "etc/systemd/system/user-1000.slice.d/60-oom-protect-finn.conf" ''
      [Slice]
      MemoryHigh=4G
      MemoryMax=4500M
    '')
  ];
}
