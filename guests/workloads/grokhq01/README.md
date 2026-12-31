# grokhq01

Named Incus guest breed: `nixosConfigurations.grokhq01`. It is the existing
grokhq01 VM (UEFI, systemd-boot, ext4 root by label, cloud-init static
address), promoted from the hand-written `/etc/nixos` that was layered on the
guest image. Not a pet: no disko, agenix, ZFS hostId, or SSH-CA host cert.

`lib/mkGuest.nix` already adds `incus-virtual-machine.nix` and
`guests/base.nix`. This directory is the workload.

## Host-info

`guests/base.nix` sets `my.host.role = "server"`. `desktop.nix` enables GNOME,
GDM, and xrdp directly and does **not** set `my.desktop.gnome.enable`.
`/etc/nixos-host-info` therefore says `DESKTOP_ENVIRONMENT=none` while GNOME
is running, so hmctl selects `linux-x86` (role=server) rather than
`linux-x86-desktop`. `networking.hostName = "grokhq01"` makes
`HOSTNAME` and `FLAKE_TARGET` match the flake attr.

## Users

schwim comes from the catalog's default `admins` set (`lib/users.nix`), the
same account the old base inlined. finn, it, ferb, and the other bots are
defined in this directory (`default.nix`, `bots.nix`, and the group modules).
`my.users.extra` stays empty. Do not add the catalog's finn entry: it includes
the `finn@grokhq01-web01-deploy` key, which this host does not have.

## nixpkgs-unstable

Flake input `nixpkgs-unstable` is pinned to `c555305170f8` and referenced
here (`default.nix` tailscale, `derper.nix` derper) and by mail01
(Stalwart 1.x, Node for Bulwark). 25.11's tailscale is 1.90.9; this pin
is 1.104.7. Do not `nix flake update` the whole lock; grokhq01 moves
with `nixpkgs` (`nixos-25.11`) when the fleet does.

## Build

Evaluating any output of this repo fetches the private `allys-website` input
only if that output uses it (web01 does; grokhq01 does not). finn on grokhq01
has the `github-allys` SSH alias. Build from a clean worktree of the commit
(untracked data files are invisible to a git flake):

```
nix build --no-link --print-out-paths .#nixosConfigurations.grokhq01.config.system.build.toplevel
```

No `switch`, `boot`, `test`, or `--target-host` until Greg says so. The
lockout-critical pieces are declarative SSH keys, cloud-init/networkd (the
static address is injected by Incus, not by these files), the firewall,
tailscale, and the grokbot units and timers.

After this is what the machine runs, point `/etc/nixos` at this repo (or
`nixctl switch`) and republish the box-recovery kit (`box-selfheal --publish`).
The copies under `/srv/sync/box-recovery/grokhq01/` otherwise stop matching.

## What stays imperative

No agenix on guests. These files hold public keys, Syncthing device IDs, and
the public Zimbra cert only. Seeded by hand, never committed:

- `/var/lib/agent-secrets/` (keyfile, passphrase, kdbx backups)
- `/var/lib/tailscale/tailscaled.state` (tailscale login; no auth key in Nix)
- `/etc/ssh/ssh_host_*_key`
- Syncthing identity under `/srv/sync/.config/syncthing/`
- `/var/lib/grokbot-vnc/passwd` and `/home/schwim/grokbot-vnc-password.txt`
- `/home/finn/derper-test/` (derper key and certs)
- `/var/lib/zeppbridge/token.env`
- `/var/lib/syncthing-health/box-help-webhook.env`
- per-bot `~/secrets/` and the Grok Bot AppImage at
  `/home/schwim/grokbot/Grok_Bot.AppImage`

Tailscale flags that are not set here stay at the defaults the box already
runs: no exit node, no advertised routes, `RouteAll=false`, `RunSSH=false`.

## Snapshot deduplication and older Zepp exports

The hourly box-snapshot job hardlinks identical files within snapshots and, separately, within Syncthing historical .stversions directories. It never hardlinks snapshots to the live replica. When identical snapshot files had different modification times, each snapshot records the originals in .box-dedupe-mtimes.json. After copying a snapshot elsewhere, run: python3 guests/workloads/grokhq01/box-snapshot-dedupe.py restore-mtimes SNAPSHOT RESTORED_COPY

zepp-compress.service compresses older Zepp JSON and CSV exports to verified .gz files and keeps the newest day uncompressed.

## Low disk space

Nix starts garbage collection during builds when free space falls below 5 GiB and collects until 15 GiB are free. The scheduled Nix GC remains daily at midnight and deletes generations older than 7 days.

The hourly box-snapshot job and a separate five-minute check start pruning old snapshots when free space falls below 10 GiB. They prune toward 12 GiB, always keeping the three newest snapshots. If space is still low, they collect unreferenced Nix store paths, at most once every 30 minutes, without deleting system generations.
