{ ... }:
{
  # Ferb 7e7.co preview (user service 7e7-site-preview, python http.server :8787), LAN only.
  # Requested by Greg via Ferb 2026-11-12. tailscale0 is already trusted.
  networking.firewall.interfaces.enp5s0.allowedTCPPorts = [ 8787 ];
}
