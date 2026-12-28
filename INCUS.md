# Incus operations on pleiades

Quick reference for launching instances on the incus host. The source of truth for all networks and profiles is [modules/services/incus.nix](modules/services/incus.nix).

## Networks

| Name | Type | Subnet | DHCP | NAT | Notes |
| --- | --- | --- | --- | --- | --- |
| `incusbr0` | NAT bridge | auto | yes | yes | Default isolated network. Containers reach the internet via SNAT; no inbound. |
| `infra100` | L2 bridge over `<iface>.100` | 172.16.0.0/24 | none (set via cloud-init) | no | Pure pass-through (VLAN 100). No IP on the bridge, no dnsmasq. Instances reach the upstream gateway 172.16.0.254 directly. |
| `cloud104` | L2 bridge over `<iface>.104` | 172.16.4.0/24 | none (set via cloud-init) | no | Pure pass-through (VLAN 104), identical shape to infra100. Upstream gateway 172.16.4.254. |
| `dmz106` | L2 bridge over `<iface>.106` | 172.16.6.0/24 | none (set via cloud-init) | no | Pure pass-through (VLAN 106, Public DMZ), identical shape to infra100. Upstream gateway 172.16.6.254. DNS is that gateway: the DMZ firewall blocks LAN DNS 172.16.1.253. |
| `users1` | **NixOS-managed** bridge over the host's primary NIC (`enp3s0`/`dong0`) | 172.16.1.0/24 (native VLAN) | from the LAN's DHCP, if any | no | **Not an incus-managed network.** The bridge carries the host's own mgmt IP and bridges the native/untagged VLAN (modules/networking/static.nix). Instances join via the `net-users1` profile (a `bridged` NIC, `parent = users1`). |

## Profile menu

Compose multiple profiles on launch — later profiles override same-named devices in earlier ones.

| Category | Profile | Effect |
| --- | --- | --- |
| Bootstrap | `default` | Root disk on `default` pool + `eth0` on `incusbr0`. |
| | `basebuild01` | Standalone starter: same root + eth0 as `default`, plus cloud-init (apt update/upgrade, openssh-server + neovim + zsh, sudo user with SSH key). Apply alone — no need to also apply `default`. |
| Network | `net-incusbr0` | `eth0` on `incusbr0` (NAT). |
| | `net-infra100` | `eth0` on `infra100` (VLAN 100). Attachment only — no DHCP, so set the IP via `incus-launch`/cloud-init or inside the instance. |
| | `net-cloud104` | `eth0` on `cloud104` (VLAN 104). Same: attachment only, set the IP yourself. |
| | `net-dmz106` | `eth0` on `dmz106` (VLAN 106). Same: attachment only, set the IP yourself. |
| | `net-users1` | `eth0` bridged onto `users1` (host primary NIC, native VLAN 172.16.1.0/24). DHCPs from the LAN if it has DHCP; else inject a static IP. |

These `net-*` profiles are **single-NIC** (each defines `eth0`, so two can't compose) and don't inject an IP on the no-DHCP nets — for multi-NIC or one-shot static-IP injection, use `incus-launch`.
| Storage | `storage-10GB` / `40GB` / `80GB` / `100GB` | Sized root disk on `default` pool. |
| | `disk-default` | Root disk on `default` pool, unsized. |
| CPU | `cpu-1` / `cpu-4` / `cpu-8` | `limits.cpu` =N. |
| Memory | `mem-1GB` / `mem-2GB` / `mem-4GB` / `mem-8GB` / `mem-16GB` | `limits.memory` =N. |

## Deploy on `infra100` with a static IP

`infra100` is a pure L2 pass-through — no DHCP on the bridge. Each instance needs its IP/gateway/DNS injected via cloud-init at launch. The `incus-launch` command (installed system-wide on any host with `my.services.incus.enable = true`; source at [scripts/incus-launch.sh](scripts/incus-launch.sh)) does this in one shot.

```
incus-launch <name> <image> [--vm] <net>:<ip>[/<prefix>] [<net>:<ip>...] [-- <extra incus flags>]
```

Use a cloud-init-capable image — `ubuntu:<release>` (official Ubuntu remote) is the easy choice; the minimal `images:ubuntu/<release>` variants do not ship cloud-init.

Pick an unused address in 172.16.0.0/24 (avoid the gateway `.254` and anything in `incus list`).

### Container

```bash
incus-launch web01 ubuntu:26.04 infra100:172.16.0.50 \
  -- -p basebuild01 -p storage-40GB -p mem-4GB
```

### VM

```bash
incus-launch web02 ubuntu:26.04 --vm infra100:172.16.0.50 \
  -- -p basebuild01 -p storage-40GB -p cpu-4 -p mem-4GB
```

### Two NICs (e.g., infra100 + vlan3)

```bash
incus-launch web03 ubuntu:26.04 --vm infra100:172.16.0.50 vlan3:10.0.3.50 \
  -- -p basebuild01 -p storage-40GB -p mem-4GB
```

`basebuild01` is the recommended starter — it provides the root disk, cloud-init for the admin user, *and* an `eth0` on `incusbr0` that `incus-launch` overrides to your chosen network. You don't need to also apply `-p default`.

The script auto-generates a stable MAC per `(instance-name, network-name)` pair and writes a netplan that matches on MAC, so the same instance name always gets the same MACs (upstream ARP caches stay valid across re-launches) and multi-NIC matching can't get confused by kernel naming.

### Adding a new L2-passthrough network

1. Define the incus network in [modules/services/incus.nix](modules/services/incus.nix) (mirror the `infra100` shape: `bridge.external_interfaces = "<trunk>"`, `ipv4.address = "none"`).
2. Add a row to the `NET_GW`/`NET_DNS`/`NET_PREFIX` tables at the top of [scripts/incus-launch.sh](scripts/incus-launch.sh).
3. `nixos-rebuild switch` on each host that runs incus. Plan for a reboot ([see the network-changes-need-a-reboot pattern](#troubleshooting)).

## Verify it worked

```bash
incus list web01                                      # state Running, IPv4 = 172.16.0.50
incus exec web01 -- ip -4 addr                        # 172.16.0.50/24 on eth0 (container) or enpXsY (VM)
incus exec web01 -- ip route                          # default via 172.16.0.254
incus exec web01 -- resolvectl dns                    # 172.16.1.253 (or check /etc/resolv.conf)
incus exec web01 -- ping -c 2 172.16.0.254            # reach the upstream gateway
```

If `incus list` shows the instance Running but with no IPv4, see Troubleshooting below.

> **VMs vs containers and interface names.** Containers see the NIC as `eth0` (incus presents the veth's container side with that name). VMs see it as whatever their kernel's predictable naming yields — typically `enp5s0` or `ens3`. `incus-launch` sidesteps this entirely by matching on the MAC it generated, not the interface name. Don't reach inside the VM and assume `eth0`.

## Change the IP later

The MAC the script generates is keyed on `(instance-name, network-name)`, so re-launching the same instance name gets the same MAC. Easiest path is to delete and re-launch with the new IP:

```bash
incus delete --force web01
incus-launch web01 ubuntu:26.04 infra100:172.16.0.51 -- -p default -p storage-40GB
```

In-place change without rebuild (preserves instance state):

```bash
# Render the netplan you want, then:
incus config set web01 cloud-init.network-config="version: 2
ethernets:
  net0:
    match: { macaddress: \"<mac>\" }      # same MAC as currently configured
    addresses: [172.16.0.51/24]
    gateway4: 172.16.0.254
    nameservers: { addresses: [172.16.1.253] }
"
incus exec web01 -- cloud-init clean --logs
incus exec web01 -- cloud-init init
incus exec web01 -- netplan apply
```

(Get the existing MAC from `incus config show web01 --expanded | grep hwaddr`.)

## Other lifecycle operations

```bash
incus list                              # all instances
incus start  web01
incus stop   web01
incus restart web01
incus exec   web01 -- bash              # shell inside (containers)
incus console web01                     # serial console (VMs)
incus delete --force web01              # tear down; --force skips the running check
incus snapshot create web01 pre-upgrade
incus snapshot restore web01 pre-upgrade
```

## NixOS guests (cattle)

The instances above are launched from upstream images (`ubuntu:…`, `images:…`).
For **NixOS** guests we run a different model: a single golden image built from
this repo, launched as many disposable, identical **cattle** VMs — the intended
home for **Docker workloads**. They are *not* fleet pets: no `hosts/<name>/` dir,
no per-guest hostId, no per-guest agenix key or SSH-CA. Replace, don't babysit.

The config is [guests/base.nix](guests/base.nix) (flake attr
`nixosConfigurations.guest`, built by [lib/mkGuest.nix](lib/mkGuest.nix)): Docker
enabled, and the admin SSH keys + standalone home-manager CLI + tooling inherited
from [modules/base](modules/base/default.nix) — so **SSH access and
home-manager behave exactly as on the pets** (`ssh schwim@<guest>` with your
existing key; `home-manager switch --flake <dotfiles-repo>#<attr>` inside).

VMs (not containers) so Docker "just works" — own kernel, overlay2, no
`security.nesting`/fuse-overlayfs-on-ZFS grief.

> For how guests are *composed* (base + workload overlays, breeds, the local
> `.zlocal` overlay pattern, and promotion), see [docs/guests.md](docs/guests.md).
> This section is the operational runbook; that doc is the model.

### Build once, launch many

Run on the **incus host** (a Linux x86_64 box — the Mac can't build
x86_64-linux). `incus-guest` is installed system-wide wherever
`my.services.incus.enable = true` (source: [scripts/incus-guest.sh](scripts/incus-guest.sh)).

```bash
cd ~/src/nixos-configs
incus-guest build                       # nix build + incus image import (alias: nixos-guest)
incus-guest launch dock01               # NAT (incusbr0/DHCP), zero-config
incus-guest launch dock02 -- -p storage-80GB -p mem-8GB   # compose profiles
```

Static IP on an L2 network reuses the existing helper — the golden image is just
a local alias:

```bash
incus-launch dock03 nixos-guest --vm infra100:172.16.0.60 -- -p mem-4GB
```

### Verify

```bash
incus list dock01                                  # Running, has an IPv4
incus exec dock01 -- docker run --rm hello-world   # "Hello from Docker!"
incus exec dock01 -- sudo -u schwim home-manager --version
ssh schwim@<dock01-ip> -- docker ps                # your admin key gets you in
incus delete --force dock01                        # teardown is trivial (cattle)
```

> **Ephemeral state.** Replacing a guest destroys its root disk. Put Docker
> volumes / app data on a **separate incus disk device or bind mount**, never the
> root. To ship a new base (docker/tooling/HM change): edit `guests/base.nix`,
> `incus-guest build` (re-imports over the alias), then relaunch — don't
> `nixos-rebuild` in place (that's the pet path).

> **Host key is not CA-signed.** Cattle present an ephemeral host key (fresh per
> instance), so you get a TOFU / "new host key" prompt rather than the pets'
> CA-verified silent connect. `incus exec` sidesteps SSH entirely.

## Clustering (`orion-1`)

Cluster membership is defined in **one place** — [lib/incus-clusters.nix](lib/incus-clusters.nix):

```nix
{
  orion-1 = { seed = "iris"; members = [ "iris" "pleiades" ]; };
}
```

The incus module derives each host's role from this map: the **seed** (`iris`)
defines the cluster-wide pools/networks/profiles and bootstraps the cluster; a
**member** (`pleiades`) inherits that config when it joins. Each node's cluster
address is read from its own `my.network.static.address` (no duplicated IPs).
The resolved topology is written to `/etc/incus-cluster.json` and surfaced by the
`incus-cluster` helper ([scripts/incus-cluster](scripts/incus-cluster)).

**Pull a node out:** `my.services.incus.cluster.enable = false;` in its
`hosts/<host>/default.nix` (reverts to a standalone daemon on `:8443`); or
`incus-cluster leave` to remove a live member.

### Why a helper instead of pure preseed

Incus join tokens are **single-use and expire (~3h)**, the trust-password was
removed, and the NixOS preseed is **one-shot** (first init only). So the join
step is inherently imperative. The helper keeps it driven from the central
topology — it mints a fresh token on the seed over SSH at join time, so there
are no token secrets to commit or rotate.

### Bring up the cluster

```bash
# On the seed (iris) — non-destructive, keeps existing data:
sudo incus-cluster enable
incus-cluster status                 # topology + `incus cluster list`

# On a member (pleiades) — ONE-TIME, DESTRUCTIVE (wipes local incus):
sudo incus-cluster join              # SSHes the seed for a token, resets, joins
```

`incus-cluster token <member>` mints a token by hand if you want to join a node
manually. The full per-member `member_config` Incus requires — storage-pool
`source` **and** `zfs.pool_name`, plus the L2-passthrough `bridge.external_interfaces`
trunks (`infra100`, `cloud104`, `dmz106`) — is supplied automatically at join, from the descriptor. The join also
resets local Incus to a clean slate first (empties the ZFS pool, wipes
`/var/lib/incus`, and deletes leftover `incusbr0`/`infra100`/`cloud104`/`dmz106` bridge devices
that would otherwise make the join fail with a misleading "Network not found").

### Caveats

- **Quorum / HA.** A 2-node cluster has **no fault tolerance** — losing either
  member stalls the cluster DB (Incus uses Raft; majority of 2 is 2). `pleiades`
  is a come-and-go laptop, so until a **3rd stable node** exists, run `iris` as a
  healthy 1-node cluster and treat `pleiades` as an optional guest. A laptop that
  *vanishes* (vs. a graceful `incus-cluster leave`) strands quorum until it
  returns or you `incus cluster remove --force` it.
- **Join is destructive.** `incus-cluster join` wipes the joiner's local Incus
  (instances/images/profiles). `incus export` anything worth keeping first.
- **VLAN trunks are per-host.** Each host sets `my.services.incus.infra100Trunk`,
  `my.services.incus.cloud104Trunk`, and `my.services.incus.dmz106Trunk` to its
  local trunk subif (`enp3s0.100` / `.104` / `.106` on `iris`, `dong0.100` /
  `.104` / `.106` on `pleiades`) and declares a matching
  `networking.vlans."<trunk>"`. A host that omits a trunk gets an inert bridge
  for that network (created, but with no external port); it still clusters fine.

## Troubleshooting

**Instance has no IPv4 after first boot.**

1. Did cloud-init actually consume the network-config? The image must ship cloud-init — `images:ubuntu/<release>` minimal variants do *not*; use `ubuntu:<release>` instead.
   ```bash
   incus exec web01 -- which cloud-init
   incus exec web01 -- cat /etc/netplan/*.yaml
   ```
   Expect a netplan that includes your address/gateway/nameservers. If the netplan is some default (e.g., `dhcp4: true` only), cloud-init didn't run or didn't get the config.

2. Did the launch carry the right config?
   ```bash
   incus config show web01 | grep -A20 network-config
   ```

3. Force a cloud-init re-run (in case it ran before networking was ready):
   ```bash
   incus exec web01 -- cloud-init clean --logs
   incus exec web01 -- cloud-init init
   incus exec web01 -- netplan apply
   incus exec web01 -- ip -4 addr
   ```

**Instance has the right IP but can't reach the upstream gateway (172.16.0.254).**

L2 path through the bridge is broken. Diagnose from pleiades:

```bash
ip -d link show dong0.100                 # exists, up, vlan id 100?
bridge link show | grep dong0.100         # master infra100 state forwarding?
ping -c 2 -I infra100 172.16.0.254         # can pleiades reach the gateway via the bridge?
```

- If `dong0.100` is missing → the VLAN subif didn't come up; `systemctl status dong0.100-netdev.service` and start it if needed.
- If `bridge link` doesn't show dong0.100 enslaved → incus didn't enslave it. `sudo systemctl restart incus.service` usually fixes; if not, `sudo ip link set dong0.100 master infra100`.
- If pleiades itself can't ping the gateway via infra100 → upstream switch isn't trunking VLAN 100 on the dong0 port, or the gateway isn't on VLAN 100.

**Rebooted pleiades, infra100 bridge has no ports.**

This is the cold-boot race between `dong0.100-netdev.service` and `incus.service`. The systemd ordering edge in [hosts/pleiades/default.nix](hosts/pleiades/default.nix) (`systemd.services.incus.after = [ "dong0.100-netdev.service" ]; wants = [ ... ];`) prevents it. If it recurs, confirm the edge is still present and active: `systemctl show incus.service -p After | grep dong0.100-netdev`.
