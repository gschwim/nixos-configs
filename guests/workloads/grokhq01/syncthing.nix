# Always-on Syncthing peer for Greg's Obsidian vault (GS), so sync doesn't depend on blushda.
# Folder ID matches blushda's "obsidian" folder (eztts-z9exd).
# Initial sync was receiveonly; switched to sendreceive 2026-10-14 once 100% in sync with blushda.
# Also: agents-keepass (encrypted agents.kdbx only) with grokbot-box — NOT under GS.
{ lib, ... }:
let
  folderType = "sendreceive";
  grokbotBox = "4ZCAABX-TQRGVHE-F2KAU2C-3PMDSEH-LLJNZDT-V4QN4EY-QSMOBFG-5D5MVQS"; # 2026-11-17: new box identity after Oct 17 rebuild (was DLII7X7)
  blushda = "ML4DKQO-PLMPVGC-RA37DPH-ZEB6Q5Y-OWIIP44-QIJ3ROC-MHVNYVP-RZ3B3QK";
in {
  services.syncthing = {
    enable = true;
    user = "syncthing"; group = "syncthing";          # dedicated system user (module default)
    dataDir = "/srv/sync";
    configDir = "/srv/sync/.config/syncthing";
    guiAddress = "127.0.0.1:8384";                    # GUI/API local only (ssh -L to use)
    openDefaultPorts = false;                         # firewall handled below
    overrideDevices = true;
    overrideFolders = true;
    settings = {
      options = { urAccepted = -1; relaysEnabled = true; globalAnnounceEnabled = true; localAnnounceEnabled = true; };
      gui.insecureSkipHostcheck = false;
      devices = {
        "blushda" = { id = blushda; addresses = [ "tcp://172.16.1.200:22000" "dynamic" ]; };  # hub / source of truth
        "grokbot-box" = { id = grokbotBox; addresses = [ "tcp://100.117.227.54:22000" "dynamic" ]; };  # agent box, via tailnet
      };
      folders."eztts-z9exd" = {
        label = "obsidian";
        path = "/srv/sync/GS";
        type = folderType;
        ignorePerms = true;                      # vault uses setgid dirs; RestrictSUIDSGID blocks chmod
        devices = [ "blushda" "grokbot-box" ];   # phone/iPad sync only with blushda (hub); box via tailnet
        versioning = { type = "staggered"; params = { cleanInterval = "3600"; maxAge = "2592000"; }; };
      };
      # Encrypted KeePass DB for bots. Keyfile + passphrase are NOT here (see /var/lib/agent-secrets).
      # Prefer one writer (box); conflicts possible if both sides edit — document locking.
      folders."agents-keepass" = {
        label = "Agents KeePass";
        path = "/srv/sync/agents-keepass";
        # 2026-11-17 (Greg asked to re-share): sendonly so grokhq01 copy is canonical and an older
        # Mac/box copy can never overwrite it. Box (DLII7X7) identity was lost 2026-10-17; blushda
        # now gets the DB straight from grokhq01. Revert to folderType once sides agree.
        type = folderType; # reverted 2026-11-17 19:3x MST: blushda 100% in sync, Greg adding keys on Mac
        ignorePerms = true;
        devices = [ "grokbot-box" "blushda" ];
        versioning = { type = "staggered"; params = { cleanInterval = "3600"; maxAge = "2592000"; }; };
      };
    };
  };
  systemd.tmpfiles.rules = [
    "d /srv/sync 0750 syncthing syncthing -"
    "d /srv/sync/GS 0750 syncthing syncthing -"
    "d /srv/sync/agents-keepass 2770 syncthing syncthing -"
  ];

  # Sync protocol: LAN (enp5s0, for phone/iPad/blushda direct) + tailnet (tailscale0 already trusted).
  # 21027/udp = LAN local discovery. GUI 8384 is never exposed.
  networking.firewall.interfaces.enp5s0 = {
    allowedTCPPorts = [ 22000 ];
    allowedUDPPorts = [ 22000 21027 ];
  };
}
