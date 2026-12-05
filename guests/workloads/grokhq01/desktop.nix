# grokhq01 desktop agent workhorse: GNOME + xrdp (tailscale-only), Chrome, KeePassXC.
{ config, lib, pkgs, ... }:
{
  networking.hostName = "grokhq01";
  # GNOME enables NetworkManager by default; cloud-init/networkd must stay sole owner of enp5s0.
  networking.networkmanager.enable = lib.mkForce false;
  time.timeZone = "America/Phoenix";
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  services.xserver.enable = true;
  services.displayManager.gdm.enable = true;
  services.displayManager.gdm.autoSuspend = false;
  services.desktopManager.gnome.enable = true;

  # Always-on VM: never sleep.
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;
  services.logind.settings.Login = {
    HandleLidSwitch = "ignore";
    IdleAction = "ignore";
  };
  programs.dconf.profiles.user.databases = [{
    settings."org/gnome/settings-daemon/plugins/power" = {
      sleep-inactive-ac-type = "nothing";
      sleep-inactive-battery-type = "nothing";
    };
  }];

  # RDP on 3389: allowed on LAN (allowedTCPPorts below) and via trusted tailscale0.
  # GNOME 49 has no X11 session, so xrdp runs XFCE.
  services.xserver.desktopManager.xfce.enable = true;
  services.xrdp = {
    enable = true;
    openFirewall = false;
    # Private D-Bus session bus per RDP session: otherwise a stale/orphaned
    # session for the same user (e.g. left over after an xrdp-sesman restart)
    # owns org.xfce.SessionManager on the shared systemd user bus and every
    # new xfce4-session exits immediately -> client gets disconnected.
    defaultWindowManager = "${pkgs.writeShellScript "xrdp-startxfce" ''
      exec ${pkgs.dbus}/bin/dbus-run-session -- ${pkgs.xfce.xfce4-session}/bin/startxfce4
    ''}";
  };

  # Firewall: 22 on LAN (openssh default), tailscale UDP (overlay), rest via tailscale0.
  networking.firewall.enable = true;
  networking.firewall.allowedTCPPorts = [ 22 3389 ];

  nixpkgs.config.allowUnfree = true;
  environment.systemPackages = with pkgs; [ google-chrome keepassxc ];
}
