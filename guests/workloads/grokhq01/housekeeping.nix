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
  nix.gc = { automatic = true; dates = "weekly"; options = "--delete-older-than 14d"; };
  nix.settings.auto-optimise-store = true;
  services.journald.extraConfig = "SystemMaxUse=500M";

  systemd.services.grokbot-sand-update-cleanup = {
    description = "Delete leftover Grok Bot .sand-update-* dirs older than 24h, keeping the newest";
    path = [ pkgs.coreutils pkgs.findutils ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = false;
      ReadWritePaths = [ "/home/schwim/grokbot" ];
      NoNewPrivileges = true;
    };
    script = ''
      set -euo pipefail
      base=/home/schwim/grokbot
      if [ ! -d "$base" ]; then
        echo "grokbot-sand-update-cleanup: $base does not exist; nothing to do"
        exit 0
      fi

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
        exit 0
      fi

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
