# grokhq01 housekeeping.
# 2026-11-06: disk housekeeping after / hit 100% (box-snapshot ENOSPC).
#   Per Greg ("fix it. It's yours to manage!").
# 2026-11-21: daily cleanup of leftover Grok Bot .sand-update-* dirs
#   (~144M each, one per grokbot-app update/restart). Keeps the newest
#   directory even if it is older than 24h, in case an update is in progress.
#   Per Greg ("You have carte blanche on that system, so do whatever you need to.").
# 2026-11-22: the app downloads and stages updates (.sand-update-*/sand-update-<ver>-N.AppImage,
#   sand-update-apply-marker.json phase=staged) but cannot replace its own AppImage under
#   appimage-run, so it stayed on 1.2.0 and re-downloaded 1.2.3 on every restart. grokbot-app
#   preStart now adopts a staged, newer AppImage before launch (previous copy kept as
#   Grok_Bot.AppImage.prev). Never blocks startup. Per Greg ("update the app first").
{ pkgs, ... }: {
  nix.gc = { automatic = true; dates = "daily"; options = "--delete-older-than 7d"; };
  # 2026-12-30: unrooted builds of eight hosts filled / in about nine minutes.
  # Collect unreferenced store paths during builds, between the daily GC runs.
  nix.settings.min-free = 5 * 1024 * 1024 * 1024;  # 5 GiB: start GC
  nix.settings.max-free = 15 * 1024 * 1024 * 1024; # 15 GiB: stop GC
  nix.optimise.automatic = true;
  nix.settings.auto-optimise-store = true;
  services.journald.extraConfig = "SystemMaxUse=500M";

  # Age out only rebuildable compiler caches.
  systemd.tmpfiles.rules = [
    "e /home/pepper/.cache/go-build - - - 7d"
    "e /home/ferb/.cache/pip - - - 14d"
  ];

  # Remove only old Docker build cache; leave containers, images and volumes alone.
  systemd.services.docker-build-cache-prune = {
    description = "Prune old Docker build cache";
    after = [ "docker.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.docker}/bin/docker builder prune --force --filter until=168h";
    };
    startAt = "weekly";
  };

  systemd.services.grokbot-sand-update-cleanup = {
    description = "Delete leftover Grok Bot .sand-update-* dirs and stale appimage-run unpack dirs older than 24h, keeping the newest";
    path = [ pkgs.coreutils pkgs.findutils pkgs.gnugrep ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = false;
      ReadWritePaths = [
        "/home/schwim/grokbot"
        "/home/schwim/.cache/appimage-run"
      ];
      NoNewPrivileges = true;
    };
    script = ''
      set -euo pipefail
      base=/home/schwim/grokbot
      if [ ! -d "$base" ]; then
        echo "grokbot-sand-update-cleanup: $base does not exist; skipping .sand-update-* cleanup"
      else

      newest=
      newest_mtime=0
      count=0
      while IFS= read -r -d $'\0' path; do
        count=$((count + 1))
        mtime=$(stat -c %Y "$path")
        if [ "$mtime" -ge "$newest_mtime" ]; then
          newest_mtime=$mtime
          newest=$path
        fi
      done < <(find "$base" -maxdepth 1 -mindepth 1 -type d -name '.sand-update-*' -print0)

      if [ "$count" -eq 0 ]; then
        echo "grokbot-sand-update-cleanup: no .sand-update-* directories found"
      else

      echo "grokbot-sand-update-cleanup: found $count dir(s); newest is $newest"
      now=$(date +%s)
      cutoff=$((now - 86400))
      deleted=0

      while IFS= read -r -d $'\0' path; do
        case "$path" in
          "$base"/.sand-update-*) ;;
          *)
            echo "grokbot-sand-update-cleanup: refusing unexpected path: $path"
            exit 1
            ;;
        esac
        if [ "$path" = "$newest" ]; then
          echo "grokbot-sand-update-cleanup: keep (newest): $path"
          continue
        fi
        mtime=$(stat -c %Y "$path")
        if [ "$mtime" -lt "$cutoff" ]; then
          echo "grokbot-sand-update-cleanup: deleting (older than 24h): $path"
          rm -rf -- "$path"
          deleted=$((deleted + 1))
        else
          echo "grokbot-sand-update-cleanup: keep (newer than 24h): $path"
        fi
      done < <(find "$base" -maxdepth 1 -mindepth 1 -type d -name '.sand-update-*' -print0)

      echo "grokbot-sand-update-cleanup: done; deleted $deleted dir(s)"
      fi
      fi

      # 2026-12-19: prune stale unpacked AppImage dirs under ~/.cache/appimage-run
      # (one ~400M dir per AppImage hash; old ones pile up after app updates).
      # Always keep the newest dir by mtime and any dir a running process uses.
      ai=/home/schwim/.cache/appimage-run
      if [ ! -d "$ai" ]; then
        echo "grokbot-sand-update-cleanup: $ai does not exist; skipping appimage-run cleanup"
        exit 0
      fi

      inuse=$(mktemp)
      trap 'rm -f "$inuse"' EXIT
      for f in /proc/[0-9]*/maps; do
        grep -o -- "$ai/[^/[:space:]]*" "$f" 2>/dev/null || true
      done >> "$inuse"
      for l in /proc/[0-9]*/exe /proc/[0-9]*/cwd; do
        t=$(readlink "$l" 2>/dev/null || true)
        case "$t" in "$ai"/*) printf '%s\n' "$t" ;; esac
      done >> "$inuse"
      for l in /proc/[0-9]*/fd/*; do
        t=$(readlink "$l" 2>/dev/null || true)
        case "$t" in "$ai"/*) printf '%s\n' "$t" ;; esac
      done >> "$inuse"

      ai_newest=
      ai_newest_mtime=0
      ai_count=0
      while IFS= read -r -d $'\0' path; do
        ai_count=$((ai_count + 1))
        mtime=$(stat -c %Y "$path")
        if [ "$mtime" -ge "$ai_newest_mtime" ]; then
          ai_newest_mtime=$mtime
          ai_newest=$path
        fi
      done < <(find "$ai" -maxdepth 1 -mindepth 1 -type d -print0)

      if [ "$ai_count" -eq 0 ]; then
        echo "grokbot-sand-update-cleanup: no appimage-run directories found"
        exit 0
      fi

      echo "grokbot-sand-update-cleanup: appimage-run: found $ai_count dir(s); newest is $ai_newest"
      now=$(date +%s)
      cutoff=$((now - 86400))
      ai_deleted=0
      while IFS= read -r -d $'\0' path; do
        case "$path" in
          "$ai"/?*) ;;
          *)
            echo "grokbot-sand-update-cleanup: refusing unexpected path: $path"
            exit 1
            ;;
        esac
        if [ "$path" = "$ai_newest" ]; then
          echo "grokbot-sand-update-cleanup: appimage-run keep (newest): $path"
          continue
        fi
        if grep -q -- "^$path\(/\|$\)" "$inuse"; then
          echo "grokbot-sand-update-cleanup: appimage-run keep (in use): $path"
          continue
        fi
        mtime=$(stat -c %Y "$path")
        if [ "$mtime" -lt "$cutoff" ]; then
          echo "grokbot-sand-update-cleanup: appimage-run deleting (older than 24h): $path"
          rm -rf -- "$path"
          ai_deleted=$((ai_deleted + 1))
        else
          echo "grokbot-sand-update-cleanup: appimage-run keep (newer than 24h): $path"
        fi
      done < <(find "$ai" -maxdepth 1 -mindepth 1 -type d -print0)

      echo "grokbot-sand-update-cleanup: appimage-run done; deleted $ai_deleted dir(s)"
    '';
  };

  systemd.timers.grokbot-sand-update-cleanup = {
    description = "Daily leftover Grok Bot update-folder cleanup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      OnBootSec = "10min";
      Persistent = true;
      Unit = "grokbot-sand-update-cleanup.service";
    };
  };

  # Adopt a staged Grok Bot update before the app starts (runs as schwim, the service User).
  systemd.services.grokbot-app.preStart = ''
    (
      set -u
      base=/home/schwim/grokbot
      cfg="/home/schwim/.config/Grok Bot"
      marker="$cfg/sand-update-apply-marker.json"
      status="$cfg/desktop-status.json"
      jq=${pkgs.jq}/bin/jq
      log() { echo "grokbot-update-adopt: $*"; }
      [ -f "$marker" ] && [ -f "$status" ] || { log "no staged update"; exit 0; }
      phase=$($jq -r '.phase // empty' "$marker")
      target=$($jq -r '.targetVersion // empty' "$marker")
      current=$($jq -r '.appVersion // empty' "$status")
      [ "$phase" = staged ] && [ -n "$target" ] && [ -n "$current" ] || { log "marker not staged ($phase/$target/$current)"; exit 0; }
      if [ "$target" = "$current" ] || [ "$(printf '%s\n%s\n' "$current" "$target" | sort -V | tail -n1)" != "$target" ]; then
        log "staged $target is not newer than running $current"; exit 0
      fi
      cand=$(ls -t "$base"/.sand-update-*/sand-update-"$target"-*.AppImage 2>/dev/null | head -n1)
      [ -n "$cand" ] || { log "no AppImage found for $target"; exit 0; }
      size=$(stat -c %s "$cand")
      magic=$(head -c4 "$cand" | od -An -tx1 | tr -d ' \n')
      if [ "$magic" != 7f454c46 ] || [ "$size" -lt 100000000 ]; then
        log "refusing $cand (magic=$magic size=$size)"; exit 0
      fi
      if ${pkgs.diffutils}/bin/cmp -s "$cand" "$base/Grok_Bot.AppImage"; then
        log "$target already installed"; exit 0
      fi
      cp -p "$base/Grok_Bot.AppImage" "$base/Grok_Bot.AppImage.prev" &&
      cp "$cand" "$base/Grok_Bot.AppImage.new" &&
      chmod 755 "$base/Grok_Bot.AppImage.new" &&
      mv -f "$base/Grok_Bot.AppImage.new" "$base/Grok_Bot.AppImage" &&
      log "adopted $target from $cand (was $current; previous kept as Grok_Bot.AppImage.prev)" ||
      log "adopt of $target failed; keeping current AppImage"
    ) || true
  '';
}
