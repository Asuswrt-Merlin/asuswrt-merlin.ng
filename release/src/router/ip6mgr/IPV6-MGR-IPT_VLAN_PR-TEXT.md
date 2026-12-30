### What

Adds `ip6mgr`, an optional IPv6 manager for the LAN side, with a page in the web UI. It does nothing until the user runs `ip6mgr install`, the same way amtm is bundled.

1. **SLAAC and DHCPv6 on the same network.** The "Stateful" setting turns off the autonomous flag, so SLAAC-only devices such as Android get no address. `mixed` mode serves both.
2. **IPv6 for guest networks and VLANs.** Per network: a public /64, 1:1 prefix translation (`NETMAP`), NAT66, or local only. Isolated from the LAN and closed to incoming connections by default.
3. **Prefix delegation to downstream routers**, which dnsmasq cannot do.

### Changes

- `release/src/router/ip6mgr/`: new. Shell script, web page (addons API), delegation daemon with source, tests, README.
- `release/src/router/Makefile`: one line, builds it when `RTCONFIG_IPV6` is set.
- `iptables-1.4.x`: the ip6tables `NETMAP` target. The tree already has it in 1.4.18 and 1.8.11, and the kernels support it. Taken from 1.4.18, adapted to 1.4.x. Not built on kernels older than 3.9.

No existing file other than the two Makefiles is touched.

### Please note

- `bin/ip6mgr-pdd` is a prebuilt static ARM binary (3.4 MB), because the firmware build has no Go toolchain. The source is in `pdd/`, uses only the Go standard library, and the README has the build command. I can drop it from this PR. Everything except prefix delegation works without it.
- If you would rather not bundle the addon, I am happy to reduce this to the `iptables-1.4.x` change.

### Testing

- End-to-end tests in network namespaces on Linux 6.8, with real dnsmasq, SLAAC and DHCPv6 clients, a VLAN, a downstream router and an ISP prefix change. nvram and `service` are mocked. Run with ip6tables 1.4.15 from this tree and with 1.8.10.
- `iptables-1.4.x` with the new target cross-compiled with the arm_softfp gcc 10.3 toolchain from am-toolchains.
- The daemon has unit tests and was fuzzed.
- **Not done yet:** a complete firmware build, and a run on a physical router. Interaction with Broadcom flow acceleration is therefore unknown.
