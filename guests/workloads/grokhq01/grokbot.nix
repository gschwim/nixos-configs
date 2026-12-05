# Grok Bot desktop app, always on, so grokhq01 is a registered computer for Greg's agents
# (off-box recovery path). Added 2026-10-21.
# - Official AppImage (cursor.com/download/bot feed) at /home/schwim/grokbot/Grok_Bot.AppImage,
#   run via appimage-run as schwim (Greg; switched from finn 2026-10-21) on a private Xvfb display :50 (cookie auth, no TCP).
# - x11vnc exposes :50 on port 5950, reachable on LAN (enp5s0, firewall-opened 2026-10-22 per Greg) and Tailscale.
#   VNC password: /var/lib/grokbot-vnc/passwd (rfbauth, schwim 0600); plaintext copy for Greg in
#   /home/schwim/grokbot-vnc-password.txt (schwim 0600).
{ pkgs, ... }:
let
  user = "schwim";
  home = "/home/schwim";
  display = ":50";
  xdir = "${home}/.grokbot-x";
  xauthFile = "${xdir}/Xauthority";
  tsIp = "100.102.143.65";
  # Sign-in links the app opens go to a dedicated Chrome profile on :50 (visible over VNC).
  browser = pkgs.writeShellScript "grokbot-browser" ''
    exec ${pkgs.google-chrome}/bin/google-chrome-stable --user-data-dir=${home}/.config/grokbot-signin-chrome --no-first-run --password-store=basic "$@"
  '';
  xEnv = { DISPLAY = display; XAUTHORITY = xauthFile; HOME = home; };
in {
  systemd.services.grokbot-xvfb = {
    description = "Grok Bot: virtual X display ${display}";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      User = user;
      Restart = "always";
      RestartSec = 5;
    };
    script = ''
      set -eu
      install -d -m 0700 ${xdir}
      rm -f ${xauthFile}; install -m 0600 /dev/null ${xauthFile}
      ${pkgs.xauth}/bin/xauth -q -f ${xauthFile} add ${display} MIT-MAGIC-COOKIE-1 "$(${pkgs.util-linux}/bin/mcookie)"
      exec ${pkgs.xorg.xorgserver}/bin/Xvfb ${display} -auth ${xauthFile} -screen 0 1440x900x24 -nolisten tcp
    '';
  };

  systemd.services.grokbot-app = {
    description = "Grok Bot desktop app (always on, display ${display})";
    wantedBy = [ "multi-user.target" ];
    requires = [ "grokbot-xvfb.service" ];
    after = [ "grokbot-xvfb.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    partOf = [ "grokbot-xvfb.service" ];
    environment = xEnv // { BROWSER = "${browser}"; };
    path = with pkgs; [ xdg-utils coreutils bash dbus ];
    serviceConfig = {
      User = user;
      WorkingDirectory = home;
      Restart = "always";
      RestartSec = 10;
    };
    script = ''
      for i in $(seq 1 30); do [ -S /tmp/.X11-unix/X50 ] && break; sleep 1; done
      exec ${pkgs.dbus}/bin/dbus-run-session -- ${pkgs.appimage-run}/bin/appimage-run ${home}/grokbot/Grok_Bot.AppImage --no-sandbox --password-store=basic
    '';
  };

  systemd.services.grokbot-vnc = {
    description = "Grok Bot: VNC view of display ${display} (LAN enp5s0 + Tailscale)";
    wantedBy = [ "multi-user.target" ];
    requires = [ "grokbot-xvfb.service" ];
    after = [ "grokbot-xvfb.service" "tailscaled.service" ];
    partOf = [ "grokbot-xvfb.service" ];
    environment = xEnv;
    serviceConfig = {
      User = user;
      Restart = "always";
      RestartSec = 10;
    };
    script = ''
      for i in $(seq 1 30); do [ -S /tmp/.X11-unix/X50 ] && break; sleep 1; done
      exec ${pkgs.x11vnc}/bin/x11vnc -display ${display} -auth ${xauthFile} -listen 0.0.0.0 -rfbport 5950 \
        -rfbauth /var/lib/grokbot-vnc/passwd -forever -shared -noxdamage -noipv6 -quiet
    '';
  };

  networking.firewall.interfaces.enp5s0.allowedTCPPorts = [ 5950 ];
  # DERP relay ports now live in grokhq01-derper.nix.

  systemd.tmpfiles.rules = [ "d /var/lib/grokbot-vnc 0700 ${user} users - -" ];
}
