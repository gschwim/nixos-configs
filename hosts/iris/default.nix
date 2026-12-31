{ config, lib, ... }:
{
  imports = [ ./hardware-configuration.nix ];

  # ── GTX 1080 Ti passthrough + break-glass local console ───────────────────
  # The 1080 Ti (0000:42:00.0 10de:1b06 + HDMI audio 0000:42:00.1 10de:10ef,
  # alone in IOMMU group 30) is iris's only display. On a normal boot it is
  # claimed by vfio-pci in the initrd so an Incus VM can own it cleanly.
  # The `console` specialisation (systemd-boot menu entry) turns that off, so
  # nouveau drives the card and Greg gets a local console if iris is ever
  # unreachable over the network. BIOS/UEFI and the boot menu always show on
  # the card either way.
  options.iris.gpuPassthrough = lib.mkOption {
    type        = lib.types.bool;
    default     = true;
    description = ''
      Bind the GTX 1080 Ti and its HDMI-audio function to vfio-pci at boot and
      blacklist nouveau. Set to false by the `console` specialisation.
    '';
  };

  config = {
    networking.hostName = "iris";
    networking.hostId   = "feedface";          # 8-hex, unique per host (ZFS)
    time.timeZone       = "America/Phoenix";

    my.host.role = "server";
    my.host.management.enable = true;          # iris needs outbound SSH to other hosts

    my.disko = {
      enable   = true;
      disk     = "/dev/nvme0n1";                   # confirm at install
      swapSize = "4G";
    };

    my.network.static = {
      enable       = true;
      interface    = "enp3s0";                   # confirm at install
      bridge       = "users1";                   # mgmt IP lives on the users1 bridge;
                                                 # enp3s0's native VLAN is shared with
                                                 # incus instances (attach to users1).
      address      = "172.16.1.248";           # placeholder — choose real value
      prefixLength = 24;
      gateway      = "172.16.1.254";
      nameservers  = [ "172.16.1.253" ];
    };

    # Tagged VLAN trunks on enp3s0, each enslaved by an incus L2-passthrough
    # bridge: enp3s0.100 → infra100, enp3s0.104 → cloud104, enp3s0.106 → dmz106.
    networking.vlans."enp3s0.100" = {
      id = 100;
      interface = "enp3s0";
    };
    networking.vlans."enp3s0.104" = {
      id = 104;
      interface = "enp3s0";
    };
    networking.vlans."enp3s0.106" = {
      id = 106;
      interface = "enp3s0";
    };

    # Default-on toggles (openssh, networking baseline, home-manager) need no entry.
    my.services.incus.enable = true;
    my.services.incus.cluster.enable = false; # we will enable clustering if/when needed
    # This host's VLAN trunks. The incus module enslaves each into its bridge and
    # pins incus to start after the respective <iface>-netdev (cold-boot race fix).
    my.services.incus.infra100Trunk = "enp3s0.100";
    my.services.incus.cloud104Trunk = "enp3s0.104";
    my.services.incus.dmz106Trunk = "enp3s0.106";

    # IOMMU stays on for every boot entry, including `console` (harmless there,
    # and keeps the host passthrough-capable).
    boot.kernelParams = [ "amd_iommu=on" "iommu=pt" ]
      ++ lib.optionals config.iris.gpuPassthrough [ "vfio-pci.ids=10de:1b06,10de:10ef" ];

    boot.initrd.kernelModules = lib.mkIf config.iris.gpuPassthrough [
      "vfio_pci" "vfio" "vfio_iommu_type1"
    ];
    boot.blacklistedKernelModules = lib.mkIf config.iris.gpuPassthrough [ "nouveau" ];

    specialisation.console.configuration = {
      iris.gpuPassthrough = false;
    };

    # IT deployment access, using the existing it key in lib/users.nix.
    my.users.extra = [ "it" ];
    users.users.it.extraGroups = [ "wheel" ];
    nix.settings.trusted-users = [ "root" "@wheel" ];

    system.stateVersion = "25.11";
  };
}
