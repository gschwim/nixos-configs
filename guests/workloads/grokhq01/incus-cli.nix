# grokhq01: Incus CLI client only (no daemon/QEMU) so Finn can manage Incus on iris (172.16.1.248:8443).
# Added 2026-12-23.
{ pkgs, ... }:
{
  environment.systemPackages = [ pkgs.incus.client ];
}
