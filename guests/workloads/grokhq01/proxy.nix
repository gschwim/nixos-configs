# Forward HTTP(S) proxy for Grok Bot agent browsers on the box -> Greg's home egress.
# Reachable ONLY over the tailnet: port 8888 is not in the global allow list;
# tailscale0 is a trusted interface. tinyproxy ACL also limits clients to tailnet/loopback.
{ ... }:
{
  services.tinyproxy = {
    enable = true;
    settings = {
      Port = 8888;
      Listen = "0.0.0.0";   # firewall restricts to tailscale0; avoids boot-order dependency on the 100.x IP
      Allow = [ "127.0.0.1" "100.64.0.0/10" ];
      Timeout = 600;
      MaxClients = 200;
      DisableViaHeader = true;
      LogLevel = "Warning";
    };
  };
}
