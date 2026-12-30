// ip6mgr-pdd: router advertisements, DHCPv6 addresses and DHCPv6 prefix
// delegation for one LAN interface.
//
// ip6mgr runs it on networks that hand out prefixes to downstream routers,
// which the firmware's dnsmasq cannot do. The first /64 of the block belongs
// to the network itself, the rest is delegated.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const soReusePort = 15 // missing from package syscall on 32-bit ARM

func listenConfig(iface *net.Interface, group string) net.ListenConfig {
	return net.ListenConfig{Control: func(_, _ string, c syscall.RawConn) error {
		var err error
		cerr := c.Control(func(fd uintptr) {
			s := int(fd)
			_ = syscall.SetsockoptInt(s, syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
			_ = syscall.SetsockoptInt(s, syscall.SOL_SOCKET, soReusePort, 1)
			if err = syscall.SetsockoptString(s, syscall.SOL_SOCKET, syscall.SO_BINDTODEVICE, iface.Name); err != nil {
				return
			}
			_ = syscall.SetsockoptInt(s, syscall.IPPROTO_IPV6, syscall.IPV6_MULTICAST_IF, iface.Index)
			_ = syscall.SetsockoptInt(s, syscall.IPPROTO_IPV6, syscall.IPV6_MULTICAST_HOPS, 255)
			_ = syscall.SetsockoptInt(s, syscall.IPPROTO_IPV6, syscall.IPV6_UNICAST_HOPS, 255)
			_ = syscall.SetsockoptInt(s, syscall.IPPROTO_IPV6, syscall.IPV6_MULTICAST_LOOP, 0)
			mreq := &syscall.IPv6Mreq{Interface: uint32(iface.Index)}
			copy(mreq.Multiaddr[:], net.ParseIP(group).To16())
			err = syscall.SetsockoptIPv6Mreq(s, syscall.IPPROTO_IPV6, syscall.IPV6_JOIN_GROUP, mreq)
		})
		if cerr != nil {
			return cerr
		}
		return err
	}}
}

func setRoute(iface string) func(add bool, p netip.Prefix, via netip.Addr) {
	return func(add bool, p netip.Prefix, via netip.Addr) {
		verb := "del"
		if add {
			verb = "replace"
		}
		args := []string{"-6", "route", verb, p.String()}
		if add {
			args = append(args, "via", via.WithZone("").String())
		}
		args = append(args, "dev", iface, "metric", "512")
		if out, err := exec.Command("ip", args...).CombinedOutput(); err != nil && add {
			log.Printf("ip %s: %s", strings.Join(args, " "), strings.TrimSpace(string(out)))
		}
	}
}

func main() {
	log.SetFlags(0)
	log.SetPrefix("ip6mgr-pdd: ")
	ifname := flag.String("i", "", "interface")
	block := flag.String("p", "", "prefix block, for example 2001:db8:0:f0::/60")
	dns := flag.String("dns", "", "DNS server address to announce")
	mode := flag.String("m", "mixed", "mixed, stateless or stateful")
	lease := flag.Int("lease", 3600, "lease time in seconds")
	raEvery := flag.Int("ra", 10, "seconds between router advertisements")
	raLife := flag.Int("life", 600, "router lifetime in seconds, 0 = not a default router")
	pool := flag.String("pool", "1000-1fff", "DHCPv6 address pool, hexadecimal")
	state := flag.String("state", "", "lease file")
	version := flag.Bool("version", false, "print the version and exit")
	flag.Parse()
	if *version {
		fmt.Println("ip6mgr-pdd 1")
		return
	}

	cfg := Config{Mode: *mode, Lease: uint32(*lease), RouterLife: *raLife, StateFile: *state}
	var err error
	if cfg.Block, err = netip.ParsePrefix(*block); err != nil || !cfg.Block.Addr().Is6() {
		log.Fatalf("bad -p %q", *block)
	}
	cfg.Block = cfg.Block.Masked()
	if b := cfg.Block.Bits(); b < 48 || b > 63 {
		log.Fatal("the block must be between /48 and /63")
	}
	if cfg.DNS, err = netip.ParseAddr(*dns); err != nil {
		log.Fatalf("bad -dns %q", *dns)
	}
	lo, hi, ok := strings.Cut(*pool, "-")
	a, err1 := strconv.ParseUint(lo, 16, 16)
	b, err2 := strconv.ParseUint(hi, 16, 16)
	if !ok || err1 != nil || err2 != nil || a < 2 || b < a {
		log.Fatalf("bad -pool %q", *pool)
	}
	cfg.PoolStart, cfg.PoolEnd = uint16(a), uint16(b)
	switch *mode {
	case "mixed", "stateless", "stateful":
	default:
		log.Fatalf("bad -m %q", *mode)
	}
	if *lease < 120 || *lease > 30*86400 || *raEvery < 4 || *raEvery > 1800 || *raLife < 0 || *raLife > 9000 {
		log.Fatal("a timer is out of range")
	}

	iface, err := net.InterfaceByName(*ifname)
	if err != nil {
		log.Fatal(err)
	}
	if len(iface.HardwareAddr) != 6 {
		log.Fatal("the interface has no Ethernet address")
	}
	cfg.MAC, cfg.MTU = iface.HardwareAddr, iface.MTU

	srv := NewServer(cfg, time.Now, setRoute(*ifname))
	var mu sync.Mutex

	dc, err := func() (net.PacketConn, error) {
		lc := listenConfig(iface, "ff02::1:2")
		return lc.ListenPacket(context.Background(), "udp6", "[::]:547")
	}()
	if err != nil {
		log.Fatal(err)
	}
	rc, err := func() (net.PacketConn, error) {
		lc := listenConfig(iface, "ff02::2")
		return lc.ListenPacket(context.Background(), "ip6:ipv6-icmp", "::")
	}()
	if err != nil {
		log.Fatal(err)
	}
	allNodes := &net.IPAddr{IP: net.ParseIP("ff02::1"), Zone: *ifname}
	sendRA := func(final bool) {
		mu.Lock()
		ra := srv.RA(final)
		mu.Unlock()
		if _, err := rc.WriteTo(ra, allNodes); err != nil {
			log.Printf("router advertisement: %v", err)
		}
	}

	go func() {
		buf := make([]byte, 65536)
		for {
			n, from, err := dc.ReadFrom(buf)
			if err != nil {
				log.Fatal(err)
			}
			ua, ok := from.(*net.UDPAddr)
			if !ok {
				continue
			}
			src := ua.AddrPort().Addr()
			// Clients always speak from their link-local address
			if !src.IsLinkLocalUnicast() {
				continue
			}
			mu.Lock()
			reply := srv.Handle(buf[:n], src)
			mu.Unlock()
			if reply != nil {
				_, _ = dc.WriteTo(reply, ua)
			}
		}
	}()

	solicited := make(chan struct{}, 1)
	go func() {
		buf := make([]byte, 2048)
		for {
			n, _, err := rc.ReadFrom(buf)
			if err != nil {
				log.Fatal(err)
			}
			if n >= 8 && buf[0] == 133 {
				select {
				case solicited <- struct{}{}:
				default:
				}
			}
		}
	}()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	tick := time.NewTicker(time.Duration(*raEvery) * time.Second)
	sweep := time.NewTicker(15 * time.Second)
	sendRA(false)
	for {
		select {
		case <-tick.C:
			sendRA(false)
		case <-solicited:
			sendRA(false)
			time.Sleep(200 * time.Millisecond) // rate limit
		case <-sweep.C:
			mu.Lock()
			srv.Sweep()
			mu.Unlock()
		case <-stop:
			sendRA(true)
			mu.Lock()
			srv.Close()
			mu.Unlock()
			return
		}
	}
}
