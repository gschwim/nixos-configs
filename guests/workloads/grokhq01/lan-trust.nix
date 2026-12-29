# grokhq01: no firewall filtering for the home LAN (enp5s0, 172.16.0.225).
# Requested by Greg 2026-12-17: "we want grokhq01 to have no firewall on our network here."
# enp5s0 becomes trusted, like tailscale0. Firewall stays enabled for every other interface.
# Supersedes the per-port enp5s0 openings (22000/21027 syncthing, 5950 x11vnc, 8787 ferb preview), which are left in place harmlessly.
{ ... }:
{
  networking.firewall.trustedInterfaces = [ "enp5s0" ];
}
