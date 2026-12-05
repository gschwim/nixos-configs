# Self-hosted Tailscale DERP relay: derp.bitrail.com (public 184.183.25.50 -> 172.16.0.225).
# Was a hand-started tmux test process (2026-10-17); made a boot-time service 2026-10-22
# after a rebuild wiped a hand-added firewall rule (outage 08:53-09:58 MST).
{ pkgs, inputs, ... }:
{
  networking.firewall.allowedTCPPorts = [ 8443 ];   # DERP over TLS
  networking.firewall.allowedUDPPorts = [ 3478 ];   # STUN

  systemd.services.derper = {
    description = "Tailscale DERP relay (derp.bitrail.com)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" "tailscaled.service" ];
    serviceConfig = {
      User = "finn";
      Group = "users";
      WorkingDirectory = "/home/finn/derper-test";
      # -verify-clients checks peers against the local tailscaled.
      ExecStart = "${inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system}.tailscale.derper}/bin/derper -c /home/finn/derper-test/derper.key -a :8443 -http-port -1 -stun-port 3478 -certmode manual -certdir /home/finn/derper-test/certs -hostname derp.bitrail.com -verify-clients";
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      Restart = "always";
      RestartSec = 5;
    };
  };
}
