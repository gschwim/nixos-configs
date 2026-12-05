# Bot access on grokhq01 (blushda parity + per-bot logins, approved by Greg 2026-10-15).
# Per-bot accounts: key-only SSH, normal users, no wheel/sudo. Shared group gsvault owns the GS vault.
# Private keys live on grokbot-box only (/home/box/agent-data/shared/grokhq01-keys); only pubkeys here.
{ pkgs, lib, ... }:
let
  botKeys = {
    pepper = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICfEsO6PYdUGcf0/sp0da3cJzL6qpSWJPFpliM47xj1q pepper@grokhq01";
    homer = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJSWlzp68UD93FJrEuYkk/y5MwBSOoUaXhdzmpUroZ5H homer@grokhq01";
    sparks = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJgrz9psQHOa5KN8NHBxs7VtZ4Dn/wD2Te3dwIzPhoDZ sparks@grokhq01";
    tracy = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExkyIURTdtf8IOB12dKC9tW63Xj9A/TGWNKijjPGLXq tracy@grokhq01";
    design = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEaujl7xxJNAKFQqHlPWdOKwhtnz0VYLTRguDd1AvA5T design@grokhq01";
    avi = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICgTnWAyiA1QZyj95yWK7IZ+IgJ8t/hI8F2LO+DAPXNi avi@grokhq01";
    doc = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHLsNgWxbeWGGGbSR5rwRJiEI9FiFtyzHy6e0fn7mBF+ doc@grokhq01";
    mira = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJI8p6HKbdwi9BgCXrao45DR7UH33pzlcxAxJIWjsLGv mira@grokhq01";
    creator = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK4unVCFBm5Ck4DICzaQ4Gx64z35qhT9mwBUv7Byn25T creator@grokhq01";
    it = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIxtMFYt5OoDVa4jmac7hwWP5L8CRv0mHaj5Jgr+95y2 it@grokhq01";
    ferb = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL65uoY3G3+NiD93s+4ySbgzzfmesoV78Mel9Cx9Uifi ferb@grokhq01";
  };
in {
  users.groups.gsvault = { };
  users.users = {
    finn.extraGroups = [ "gsvault" ];
    syncthing.extraGroups = [ "gsvault" ];
  } // lib.mapAttrs (name: key: {
    isNormalUser = true;
    description = "Bot ${name}";
    extraGroups = [ "gsvault" ];
    hashedPassword = "!";                       # no password login; SSH key only
    linger = true;                              # user systemd timers run without a login (Greg 2026-10-26)
    openssh.authorizedKeys.keys = [ key ];
  }) botKeys;

  services.openssh.settings = { PasswordAuthentication = lib.mkForce false; KbdInteractiveAuthentication = lib.mkForce false; };

  # Bitrail Zimbra mail ports (25/587/143/993) present a self-signed cert (CN=zimbra01.local).
  # Public cert pinned here so bot scripts can verify it (cafile + check_hostname off). Finn 2026-10-26.
  environment.etc."ssl/bitrail-zimbra.pem".source = ./bitrail-zimbra-selfsigned.pem;

  # Tools bots used on blushda: python3, rg, git, pdftotext, curl, jq.
  environment.systemPackages = with pkgs; [ git python3 ripgrep poppler-utils curl jq rsync file ];

  # New files written by Syncthing stay group-writable.
  systemd.services.syncthing.serviceConfig.UMask = lib.mkForce "0002";

  # Vault: group gsvault, group-writable, setgid dirs; re-applied each boot before syncthing
  # (overrides the 0750/0700 modes from grokhq01-syncthing.nix tmpfiles).
  systemd.services.gs-vault-perms = {
    description = "Group-writable GS vault (gsvault)";
    wantedBy = [ "multi-user.target" ];
    before = [ "syncthing.service" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      chgrp gsvault /srv/sync && chmod 0750 /srv/sync
      chgrp -R gsvault /srv/sync/GS
      chmod -R g+rwX /srv/sync/GS
      ${pkgs.findutils}/bin/find /srv/sync/GS -type d -exec chmod g+s {} +
    '';
  };

  # Convenience path ~/GS for finn and every bot.
  systemd.tmpfiles.rules = [ "L+ /home/finn/GS - - - - /srv/sync/GS" ]
    ++ map (b: "L+ /home/${b}/GS - - - - /srv/sync/GS") (builtins.attrNames botKeys);
}
