# Box recovery for grokbot-box (the Grok Bot agent box). Added 2026-10-21 per Greg.
# - box-recovery     : sendreceive, small "source of truth" kit (box-selfheal, /etc canonicals, crontab block, apt list, README)
# - box-home / box-workspace : box is sendonly, grokhq01 receiveonly = near-continuous replica of /home/box and /workspace
# - hourly hardlink snapshots of the replica into /srv/box-snapshots (48 hourly / 30 daily / 12 monthly)
# NOTE: the box's current device (4ZCAABX, since 2026-10-17) was only added at runtime before; it is declared here and
# appended (list merge) to the existing GS folder's device list so a rebuild keeps GS exactly as it runs now.
# The GS folder definition itself in grokhq01-syncthing.nix is unchanged.
{ config, pkgs, lib, ... }:
let
  box2 = "4ZCAABX-TQRGVHE-F2KAU2C-3PMDSEH-LLJNZDT-V4QN4EY-QSMOBFG-5D5MVQS";
  replicaVersioning = { type = "staggered"; params = { cleanInterval = "3600"; maxAge = "604800"; }; };  # 7 days (was 14; hourly box-snapshots already keep history)
  # 2026-11-06 (grokhq01 hit 100% disk): excludes for reinstallable/cache churn, 12 hourly / 7 daily /
  # 4 weekly retention, and a free-space floor (prune oldest, keep >= 3) so / can never wedge again.
  snapExcludes = [
    ".stversions/" ".syncthing.*.tmp" "~syncthing~*.tmp"
    "__pycache__/" ".pytest_cache/" ".mypy_cache/" ".ruff_cache/" ".uv/" "node_modules/"
    "/box-replica/workspace/.venv*/" "/box-replica/workspace/venv/" "/box-replica/workspace/venv-*/" ".venv/"
    "/box-replica/workspace/blender-app/"
    "/box-replica/home/.npm/" "/box-replica/home/.cache/" "/box-replica/home/.local/venv-*/" "/box-replica/home/.local/opt/*.tar.xz"
    "uv/cache/" "pip/cache/"
  ] ++ lib.concatMap (d: [ "/box-replica/home/chrome-profile/**/${d}" "/box-replica/home/.config/google-chrome*/**/${d}" ]) [
    "Cache/" "Code Cache/" "GPUCache/" "DawnGraphiteCache/" "DawnWebGPUCache/" "DawnCache/" "GraphiteDawnCache/"
    "ShaderCache/" "GrShaderCache/" "CacheStorage/" "ScriptCache/" "OptimizationGuide*/" "optimization_guide_model_store/"
    "BrowserMetrics*" "Crashpad/" "component_crx_cache/" "extensions_crx_cache/"
  ];
  excludeArgs = lib.concatMapStringsSep " " (p: "--exclude=${lib.escapeShellArg p}") snapExcludes;
  dedupeScript = pkgs.writeScript "box-snapshot-dedupe" ''
    #!${pkgs.python3.interpreter}
    ${builtins.readFile ./box-snapshot-dedupe.py}
  '';
  snapScript = pkgs.writeShellScript "box-snapshot" ''
    set -eu
    export PATH=${lib.makeBinPath [ pkgs.rsync pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.gawk pkgs.util-linux ]}
    exec 9>/run/box-snapshot.lock; flock -n 9 || exit 0
    SRC=/srv/sync; DST=/srv/box-snapshots
    MIN_FREE_KB=$((10*1024*1024)); TARGET_FREE_KB=$((12*1024*1024)); MIN_KEEP=3
    install -d -m 0700 "$DST"
    snaps(){ ls -1 "$DST" | grep -E '^20[0-9]{6}-[0-9]{4}$' | sort; }
    freekb(){ df -Pk "$DST" | awk 'NR==2{print $4}'; }
    floor(){ # once free < 10 GiB, delete oldest snapshots until 12 GiB, keeping the newest $MIN_KEEP
      [ "$(freekb)" -lt "$MIN_FREE_KB" ] || return 0
      while [ "$(freekb)" -lt "$TARGET_FREE_KB" ] && [ "$(snaps | wc -l)" -gt "$MIN_KEEP" ]; do
        o=$(snaps | head -1); [ -n "$o" ] || break
        echo "box-snapshot: free $(( $(freekb)/1024 )) MB, pruning oldest $o (floor 10 GiB, target 12 GiB)"
        rm -rf "''${DST:?}/$o"
      done
      if [ "$(freekb)" -lt "$MIN_FREE_KB" ]; then
        # Snapshots cannot provide enough space; reclaim only unreferenced Nix paths.
        # Preserve system generations and run this fallback at most every 30 minutes.
        gcstamp=/run/box-snapshot-nix-gc
        t=$(date +%s); last=0
        if [ -r "$gcstamp" ]; then last=$(cat "$gcstamp" 2>/dev/null || true); fi
        if ! [[ "$last" =~ ^[0-9]+$ ]]; then last=0; fi
        if [ $((t-last)) -ge 1800 ]; then
          echo "$t" > "$gcstamp" || true
          echo "box-snapshot: still below 10 GiB free; collecting unreferenced Nix store paths"
          timeout 10m ${config.nix.package}/bin/nix-store --gc >/dev/null 2>&1 \
            || echo "box-snapshot: fallback Nix GC failed or timed out" >&2
        fi
        if [ "$(freekb)" -lt "$MIN_FREE_KB" ]; then
          echo "box-snapshot: WARNING free $(( $(freekb)/1024 )) MB is still below 10 GiB; $(snaps | wc -l) snapshots kept (minimum $MIN_KEEP)" >&2
        fi
      fi
    }
    dedupe(){
      install -d -m 0700 /var/lib/box-snapshot-dedupe
      BOX_DEDUPE_CACHE=/var/lib/box-snapshot-dedupe/snapshots.json ${dedupeScript} snapshots \
        || echo "box-snapshot: snapshot deduplication failed; continuing" >&2
      runuser -u syncthing -- ${dedupeScript} versions \
        || echo "box-snapshot: version deduplication failed; continuing" >&2
    }
    if [ "''${1:-}" = "--prune-only" ]; then
      floor
      exit 0
    fi
    now=$(date +%Y%m%d-%H%M)
    prev=$(snaps | tail -1 || true); [ -n "$prev" ] && prev="$DST/$prev"
    tmp="$DST/.inprogress-$now"; rm -rf "$DST"/.inprogress-*
    trap 'rm -rf "$tmp"' EXIT   # never leave a half-written snapshot behind (e.g. on ENOSPC)
    # Enforce the floor first, in case deduplication is slow or the disk is already full.
    floor
    # Reclaim duplicate backup content before considering the free-space floor again.
    dedupe
    floor
    ignore_existing=
    if [ -n "$prev" ] && [ -f "$prev/.box-dedupe-mtimes.json" ]; then
      if ${dedupeScript} preseed "$prev" "$tmp"; then
        ignore_existing=--ignore-existing
      else
        echo "box-snapshot: prelinking failed; taking a normal snapshot" >&2
        rm -rf "$tmp"
      fi
    fi
    rc=0
    rsync -a --delete --delete-excluded --numeric-ids ''${ignore_existing:+"$ignore_existing"} ''${prev:+--link-dest="$prev"} \
      ${excludeArgs} "$SRC/box-replica" "$SRC/box-recovery" "$tmp/" || rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 24 ] || exit "$rc"   # 24 = files vanished mid-copy (live replica): fine
    mv "$tmp" "$DST/$now"; trap - EXIT; ln -sfn "$now" "$DST/latest"
    # retention: newest per hour (12), per day (7), per ISO week (4)
    keep=$( { snaps | sort -r | awk '{h=substr($0,1,11); if(!(h in s)){s[h]=1; if(++n<=12) print}}';
              snaps | sort -r | awk '{d=substr($0,1,8); if(!(d in s)){s[d]=1; if(++n<=7) print}}';
              for x in $(snaps | sort -r); do echo "$(date -d "''${x%-*}" +%G%V) $x"; done | awk '{if(!($1 in s)){s[$1]=1; if(++n<=4) print $2}}'; } | sort -u)
    for s in $(snaps); do echo "$keep" | grep -qx "$s" || rm -rf "''${DST:?}/$s"; done
    dedupe
    floor
    echo "box-snapshot: $now ok; $(snaps | wc -l) snapshots kept; free $(( $(freekb)/1024/1024 )) GB"
  '';
  replicaStignoreSync = pkgs.writeScript "box-replica-stignore" ''
    #!${pkgs.python3.interpreter}
    ${builtins.readFile ./box-replica-stignore.py}
  '';
in {
  services.syncthing.settings = {
    devices."grokbot-box-20261017" = { id = box2; addresses = [ "tcp://100.117.227.54:22000" ]; };
    folders."eztts-z9exd".devices = [ "grokbot-box-20261017" ];   # list-merge: keeps the runtime GS device set
    folders."box-recovery" = {
      label = "box-recovery"; path = "/srv/sync/box-recovery"; type = "sendreceive";
      devices = [ "grokbot-box-20261017" ]; ignorePerms = false;
      fsWatcherEnabled = true; fsWatcherDelayS = 1;
      versioning = { type = "staggered"; params = { cleanInterval = "3600"; maxAge = "7776000"; }; };
    };
    folders."box-home" = {
      label = "box-home (replica of grokbot-box /home/box)"; path = "/srv/sync/box-replica/home"; type = "receiveonly";
      devices = [ "grokbot-box-20261017" ]; ignorePerms = false; fsWatcherEnabled = true; fsWatcherDelayS = 1;
      order = "newestFirst";   # newest writes land first (lowest RPO while a backlog drains)
      # 2026-12-30 IT+Finn (Greg: discuss and decide backup size): no Syncthing versioning here.
      # The hourly /srv/box-snapshots copies of /srv/sync/box-replica are the rollback.
      versioning = null;
    };
    folders."box-workspace" = {
      label = "box-workspace (replica of grokbot-box /workspace)"; path = "/srv/sync/box-replica/workspace"; type = "receiveonly";
      devices = [ "grokbot-box-20261017" ]; ignorePerms = false; fsWatcherEnabled = true; fsWatcherDelayS = 1;
      order = "newestFirst";   # newest writes land first (lowest RPO while a backlog drains)
      # 2026-12-30 IT+Finn (Greg: discuss and decide backup size): no Syncthing versioning here.
      # The hourly /srv/box-snapshots copies of /srv/sync/box-replica are the rollback.
      versioning = null;
    };
  };
  # Kit dir is 2750 syncthing:boxrecovery so finn and it can read the SoT kit.
  # Do not put operators in group syncthing (the daemon's private group). That
  # would not grant box-replica or snapshots anyway (those stay 0700), and
  # wipe execution still runs as finn: the app sandbox (schwim) cannot sudo,
  # so it hops to finn@localhost; `it` has no sudo and must not read the
  # replica, snapshots, or Syncthing identity used to build the bootstrap tar.
  users.groups.boxrecovery = { };
  users.users.finn.extraGroups = [ "boxrecovery" ];
  users.users.it.extraGroups = [ "boxrecovery" ];
  systemd.services.box-recovery-perms = {
    description = "Keep /srv/sync/box-recovery traversable by the boxrecovery group";
    after = [ "syncthing.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "box-recovery-perms" ''
        set -euo pipefail
        chgrp boxrecovery /srv/sync/box-recovery
        chmod 2750 /srv/sync/box-recovery
      '';
    };
  };
  systemd.tmpfiles.rules = [
    "d /srv/sync/box-recovery 2750 syncthing boxrecovery -"
    "d /srv/sync/box-replica 0700 syncthing syncthing -"
    "d /srv/sync/box-replica/home 0700 syncthing syncthing -"
    "d /srv/sync/box-replica/workspace 0700 syncthing syncthing -"
    "d /srv/box-snapshots 0700 root root -"
  ];
  systemd.services.box-snapshot = {
    description = "Hourly hardlink snapshot of the grokbot-box replica";
    serviceConfig = { Type = "oneshot"; ExecStart = snapScript; Nice = 10; IOSchedulingClass = "idle"; };
  };
  # A large build can fill the disk between hourly snapshots.
  systemd.services.box-snapshot-floor = {
    description = "Enforce the grokhq01 free-space floor by pruning old box snapshots";
    serviceConfig = { Type = "oneshot"; ExecStart = "${snapScript} --prune-only"; Nice = 10; };
  };
  systemd.timers.box-snapshot-floor = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*:0/5"; AccuracySec = "30s"; };
  };
  systemd.timers.box-snapshot = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "hourly"; Persistent = true; RandomizedDelaySec = "2m"; };
  };
  # 2026-10-22: Grok Bot app (runs as schwim, sandboxed: no sudo/su) reaches finn via ssh localhost only.
  users.users.finn.openssh.authorizedKeys.keys = [ ''from="127.0.0.1,::1" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPSgY8OeGzeIHePo+570kAvi2f5ebrFMIPAXJsjOcmTa schwim@grokhq01-app-box-recovery'' ];

  # 2026-12-08 IT (Greg approved 13:49 MST): keep the grokhq01 replica folders' .stignore equal to the
  # kit copies. .stignore is never synced by Syncthing, and box-selfheal only installs the kit copies on
  # the box, so /srv/sync/box-replica/{home,workspace}/.stignore stayed at the 2026-12-02 version while
  # the kit moved on (2026-12-06). grokhq01 then still indexed files the box ignores, which showed up as
  # a false "box still needs ..." backlog in syncthing-health.
  # box-replica-stignore.path watches ONLY the kit sources (never the replica), so it cannot loop.
  # The service (box-replica-stignore.py) copies a source into the matching replica .stignore only when
  # the content differs (atomic rename in the same directory, existing owner/mode kept), then asks
  # Syncthing to rescan that folder (POST /rest/db/scan?folder=<id>). It also runs once at boot/activation.
  systemd.services.box-replica-stignore = {
    description = "Install kit .stignore copies into the box-home/box-workspace replicas and rescan";
    after = [ "syncthing.service" ];
    wants = [ "syncthing.service" ];
    wantedBy = [ "multi-user.target" ];
    # Triggered by the path unit; a burst of kit changes must never trip the start rate limit.
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "oneshot";
      User = "syncthing";
      Group = "syncthing";
      # Let a kit copy that is still being written (Syncthing temp+rename) settle before we read it.
      ExecStartPre = "${pkgs.coreutils}/bin/sleep 2";
      ExecStart = replicaStignoreSync;
      # Worst case ~2 x (10 s POST wait + 120 s status poll) + 2 s settle; leave headroom.
      TimeoutStartSec = "10min";
      RuntimeDirectory = "box-replica-stignore";       # /run/box-replica-stignore (flock)
      StateDirectory = "box-replica-stignore";         # /var/lib/box-replica-stignore (pending rescans)
      RuntimeDirectoryMode = "0700";
      StateDirectoryMode = "0700";
      Nice = 10;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ "/srv/sync/box-replica" ];    # replica .stignore files
      ReadOnlyPaths = [ "/srv/sync/box-recovery" "/srv/sync/.config/syncthing" ];  # kit sources; config.xml (API key)
    };
  };
  systemd.paths.box-replica-stignore = {
    description = "Watch the box-recovery kit .stignore copies for changes";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = [
      "/srv/sync/box-recovery/stignore/box-home.stignore"
      "/srv/sync/box-recovery/stignore/box-workspace.stignore"
      # Directory too: Syncthing replaces files by rename, which a watch on the old inode can miss.
      # The directory holds only the two kit stignore files.
      "/srv/sync/box-recovery/stignore"
    ];
  };
}
