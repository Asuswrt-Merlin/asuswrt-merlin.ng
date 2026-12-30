# ip6mgr

IPv6 for every LAN and VLAN on [Asuswrt-Merlin](https://www.asuswrt-merlin.net/).

**1. SLAAC and DHCPv6 clients on the same network.**
The firmware makes you choose. With "Stateful", its router advertisements turn SLAAC off, so devices that only do SLAAC (Android, many IoT devices) get no address. With "Stateless" there are no DHCPv6 leases. `mixed` mode offers both at once and each device uses what it supports.

**2. IPv6 on guest networks and VLANs, whatever prefix the ISP gives you.**
A network can use a public /64 of its own (`native`), or a private prefix that is translated 1:1 to a public one on the way out (`npt`), as NAT does for IPv4. `npt` works even if the ISP delegates a single /64.

**3. Prefix delegation to downstream routers.**
A network can be given a block (such as a /60) instead of a single /64. Routers connected to it then get prefixes of their own by DHCPv6. The firmware cannot do this.

Everything can be set up on a page in the router's web UI (Advanced Settings > IPv6 > IPv6 Manager) or on the command line. No Entware or USB drive needed.

> **Status: 0.1.0, not yet run on a physical router.** See [Testing](#testing).

## Switch it on

It is part of the firmware, and off by default. IPv6 has to be working on the main LAN first.

* **Web UI:** Advanced Settings > IPv6 > IPv6 Manager, set *Enable IPv6 Manager* to *Yes*, and *Apply*. No SSH needed.
* **SSH:** `ip6mgr enable`

By default this puts the main LAN in `mixed` mode and changes nothing else.

While it is on, one tagged line is added to each of these scripts in `/jffs/scripts`: `firewall-start`, `nat-start`, `services-start`, `wan-event`, `dnsmasq.postconf`, `dnsmasq-sdn.postconf`. Your own lines in them are kept. Custom scripts are switched on if they were not. The settings are in `/jffs/addons/ip6mgr`.

Switching it off removes those lines, all firewall rules, addresses and routes, and hands everything back to the firmware. The settings are kept for next time.

## Use

```sh
ip6mgr doctor                 # what this router supports, and what is wrong
ip6mgr ifaces                 # bridges you can add
ip6mgr add br52               # mixed mode, native if possible, npt if not
ip6mgr add br53 slaac npt     # choose for yourself
ip6mgr add br54 mixed auto pd=60       # delegate prefixes to routers on br54
ip6mgr add br55 mixed native subnet=42 # use the ISP prefix's subnet 42 (hex)
ip6mgr status
ip6mgr del br53
ip6mgr settings               # global settings
ip6mgr set LEASE_TIME=7200 RA_INTERVAL=30
ip6mgr restart                # apply everything again
ip6mgr disable
ip6mgr reset                  # off, and back to the default settings
```

The page and the command line work on the same settings and can do the same things:

| Web page | Command line |
|---|---|
| Enable IPv6 Manager: Yes / No | `enable`, `disable` |
| Network tables, Add, Remove | `add`, `del`, `ifaces` |
| Advanced | `settings`, `set` |
| Status, Refresh | `status` |
| Restart, Diagnostics, Reset | `restart`, `doctor`, `reset` |

### Address modes

| Mode | RA flags | SLAAC | DHCPv6 address | DHCPv6 options |
|---|---|---|---|---|
| `mixed` (default) | M O A | yes | yes | yes |
| `slaac` | A | yes | no | no |
| `stateless` | O A | yes | no | yes |
| `stateful` | M O | no | yes | yes |
| `off` | none | no | no | no |

### Upstream modes

| Mode | Clients get | The internet sees |
|---|---|---|
| `auto` (default) | `native` if the prefix has a spare /64, else `npt` | |
| `native` | a public /64 | the client's own address |
| `npt` | a private /64 that never changes | a public prefix with the same host part |
| `masq` | a private /64 that never changes | the router's address |
| `none` | a private /64 | nothing, local only |

`npt` uses a spare /64 of its own if there is one, and otherwise shares the main LAN's. If `npt` cannot work on a router, it falls back to `masq`, and `status` says why.

### Prefix delegation

On a network with `pd`, a small daemon (`ip6mgr-pdd`) replaces dnsmasq for router advertisements and DHCPv6. dnsmasq still does DNS and IPv4 there.

* Routers get the size they ask for if it fits, or a quarter of the block if they do not ask. One client can hold up to 4 prefixes.
* It needs `mixed`, `stateless` or `stateful` mode.
* `native` needs a prefix from the ISP that is larger than the block. With only a /64, use `masq`: downstream routers then get private prefixes. `npt` needs a public block of the same size, and falls back to `masq` without one.
* If the ISP changes the prefix, downstream routers get the new one when they renew, within 10 minutes.

This is about handing prefixes out. How large a prefix the ISP gives you is set by the ISP and the firmware's IPv6 page.

### Options per network

| Option | Default | Meaning |
|---|---|---|
| `isolate=1` | on, except on the main LAN | The network reaches the internet and the router's DNS/DHCP, nothing else |
| `inbound=1` | off | Let the firmware's IPv6 firewall rules decide on incoming connections, instead of dropping them all. With `npt` this needs a /64 of its own |

| `pd=56`..`pd=63` | off | Reserve a block of this size. Its first /64 is for the network itself, the rest is handed to downstream routers |
| `subnet=HEX` | automatic | Which subnet of the ISP's prefix to use. With `pd` it is the first subnet of the block |

Global settings (RA timers, lease time, DHCPv6 pool, internal prefix) are in `/jffs/addons/ip6mgr/ip6mgr.conf`. Change them with `ip6mgr set`, or edit the file and run `ip6mgr restart`.

## Compatibility

`doctor` tells you what your router can do. From the firmware source (December 2026):

| | Address modes, `native`, `none` | `masq` | `npt` |
|---|---|---|---|
| Models with ip6tables 1.8.x | yes | yes | yes |
| Older firmware with ip6tables 1.4.15 | yes | yes | falls back to `masq` |
| Kernels without IPv6 NAT | yes | no | no |

Prefix delegation does not depend on any of this. `ip6mgr-pdd` is a static 32-bit ARM program, which both 32-bit and 64-bit models can run.

ip6tables 1.4.15 only lacks the userspace half of `NETMAP`; the kernels have the other half. `iptables-1.4.x` in this tree has been given it, so models built from this tree have `npt` too.

Asus stock firmware does not run user scripts, so it is not supported.

## Good to know

* **Dual-stack devices usually prefer IPv4 on `npt`, `masq` and `none` networks.** That is how operating systems rank private `fd..` addresses (RFC 6724), not a fault. IPv6-only destinations work. To have IPv6 preferred, set `INTERNAL_PREFIX` to a /48 outside `fc00::/7` that you will never need to reach.
* **`npt` is stateful.** It uses `NETMAP`, not the stateless RFC 6296 targets `SNPT`/`DNPT`, because those rewrite packets where connection tracking cannot follow, and the firmware's firewall depends on it.
* **Hardware acceleration.** If translated connections stall or are slow, set `SKIP_ACCEL=1`. It keeps them off Broadcom's flow accelerator, if the firmware has the `SKIPLOG` target for IPv6.
* **Passthrough mode and prefixes longer than /64:** the main LAN is left to the firmware. Other networks can use `masq`.
* **VPN Fusion and dual WAN:** only the primary IPv6 WAN is handled. With `isolate=1` a network cannot leave through a VPN over IPv6.
* **YazFi and VLAN scripts:** any bridge or interface can be added if it exists and the main dnsmasq may serve it.

## Testing

```sh
tests/unit.sh                          # address maths, config parser, subnet allocation
(cd pdd && go test ./...)              # the delegation daemon
sudo tests/integration.sh              # end to end, in network namespaces
sudo tests/integration.sh /path/to/xtables-multi    # with another ip6tables
```

The end-to-end test needs Go, to build the daemon for the test machine. It runs the real script against a real kernel, dnsmasq and ip6tables, with SLAAC and DHCPv6 clients, a guest VLAN, a downstream router and an ISP that changes the prefix. nvram and the `service` command are mocked to write the same configuration as the firmware source.

It cannot cover Broadcom's flow acceleration, Wi-Fi or AiMesh. Those need a real router.

## Building ip6mgr-pdd

`bin/ip6mgr-pdd` is built from [`pdd/`](pdd) with the Go standard library only:

```sh
cd pdd
CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=5 go build -trimpath -ldflags '-s -w' -o ../bin/ip6mgr-pdd .
```
