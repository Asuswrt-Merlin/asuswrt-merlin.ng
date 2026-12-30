package main

import (
	"encoding/binary"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type bench struct {
	*Server
	clock  time.Time
	routes map[string]string
}

func newBench(t testing.TB, block, mode, state string) *bench {
	b := &bench{clock: time.Unix(1_800_000_000, 0), routes: map[string]string{}}
	b.Server = b.start(block, mode, state)
	return b
}

func (b *bench) start(block, mode, state string) *Server {
	p := netip.MustParsePrefix(block)
	return NewServer(Config{Block: p, DNS: netip.MustParseAddr("fe80::1"), Mode: mode, Lease: 3600,
		RouterLife: 600, PoolStart: 0x1000, PoolEnd: 0x1fff, StateFile: state,
		MAC: []byte{2, 0, 0, 0, 0, 1}, MTU: 1500},
		func() time.Time { return b.clock },
		func(add bool, p netip.Prefix, via netip.Addr) {
			if add {
				b.routes[p.String()] = via.String()
			} else {
				delete(b.routes, p.String())
			}
		})
}

var peer = netip.MustParseAddr("fe80::99%br52")

func ia(code uint16, id uint32, inner ...[]byte) []byte {
	d := binary.BigEndian.AppendUint32(nil, id)
	d = append(d, 0, 0, 0, 0, 0, 0, 0, 0)
	for _, i := range inner {
		d = append(d, i...)
	}
	return putOption(nil, code, d)
}

func (b *bench) msg(typ byte, client string, parts ...[]byte) []byte {
	m := []byte{typ, 1, 2, 3}
	m = putOption(m, optClientID, []byte(client))
	switch typ {
	case msgRequest, msgRenew, msgRelease, msgDecline:
		m = putOption(m, optServerID, b.duid)
	}
	for _, p := range parts {
		m = append(m, p...)
	}
	return m
}

// got describes the IAs of a reply: "2001:db8::/62+3600" or "status6".
func got(t testing.TB, reply []byte) string {
	if reply == nil {
		return "nothing"
	}
	opts, ok := parseOptions(reply[4:])
	if !ok {
		t.Fatalf("malformed reply %x", reply)
	}
	var out []string
	for _, o := range opts {
		if o.code != optIANA && o.code != optIAPD {
			continue
		}
		inner, ok := parseOptions(o.data[12:])
		if !ok {
			t.Fatalf("malformed IA %x", o.data)
		}
		for _, i := range inner {
			switch i.code {
			case optStatus:
				out = append(out, "status"+string('0'+i.data[1]))
			default:
				v := iaValues(putOption(nil, i.code, i.data))[0]
				alive := i.data[len(i.data)-1] | i.data[len(i.data)-2]
				if i.code == optIAPrefix {
					alive = i.data[7] | i.data[6]
				}
				s := v.String()
				if alive == 0 {
					s += "-gone"
				}
				out = append(out, s)
			}
		}
	}
	return strings.Join(out, " ")
}

func want(t testing.TB, what, g, w string) {
	t.Helper()
	if g != w {
		t.Errorf("%s: got %q, want %q", what, g, w)
	}
}

func prefixHint(s string) []byte { return leaseOption(netip.MustParsePrefix(s), 0, 0) }

func TestDelegation(t *testing.T) {
	b := newBench(t, "2001:db8:0:f0::/60", "mixed", "")
	pd := ia(optIAPD, 1)
	r := b.Handle(b.msg(msgSolicit, "routerA", pd), peer)
	want(t, "advertise type", string('0'+r[0]), "2")
	want(t, "advertise", got(t, r), "2001:db8:0:fc::/62")
	want(t, "nothing kept for a solicit", strings.Join(b.Leases(), " "), "")
	want(t, "request", got(t, b.Handle(b.msg(msgRequest, "routerA", pd), peer)), "2001:db8:0:fc::/62")
	want(t, "route", b.routes["2001:db8:0:fc::/62"], "fe80::99")
	want(t, "same again", got(t, b.Handle(b.msg(msgRequest, "routerA", pd), peer)), "2001:db8:0:fc::/62")
	want(t, "size hint", got(t, b.Handle(b.msg(msgRequest, "routerB", ia(optIAPD, 1, prefixHint("::/64"))), peer)), "2001:db8:0:fb::/64")
	want(t, "too large a hint", got(t, b.Handle(b.msg(msgRequest, "routerC", ia(optIAPD, 1, prefixHint("::/48"))), peer)), "2001:db8:0:f4::/62")
	want(t, "exact hint", got(t, b.Handle(b.msg(msgRequest, "routerD", ia(optIAPD, 1, prefixHint("2001:db8:0:f2::/63"))), peer)), "2001:db8:0:f2::/63")
	want(t, "release", got(t, b.Handle(b.msg(msgRelease, "routerA", pd), peer)), "")
	want(t, "route removed", b.routes["2001:db8:0:fc::/62"], "")
	want(t, "renew unknown", got(t, b.Handle(b.msg(msgRenew, "routerA", pd), peer)), "status3")
	want(t, "rebind unknown", got(t, b.Handle(b.msg(msgRebind, "routerA", pd), peer)), "nothing")
	b.clock = b.clock.Add(3601 * time.Second)
	b.Sweep()
	want(t, "expired", strings.Join(b.Leases(), " "), "")
	if len(b.routes) != 0 {
		t.Errorf("routes left: %v", b.routes)
	}
}

func TestExhaustionNeverOverlaps(t *testing.T) {
	b := newBench(t, "2001:db8:0:f8::/61", "mixed", "")
	n := 0
	for i := 0; i < 20; i++ {
		r := got(t, b.Handle(b.msg(msgRequest, "client"+string('A'+rune(i)), ia(optIAPD, 7, prefixHint("::/64"))), peer))
		if r != "status6" {
			n++
		}
	}
	if n != 7 {
		t.Errorf("delegated %d /64s out of a /61, want 7", n)
	}
	for _, l := range b.Leases() {
		if l == "2001:db8:0:f8::/64" {
			t.Error("the network's own /64 was given away")
		}
	}
	b = newBench(t, "2001:db8:0:f0::/60", "mixed", "")
	for i := uint32(0); i < 20; i++ {
		b.Handle(b.msg(msgRequest, "greedy", ia(optIAPD, i, prefixHint("::/64"))), peer)
	}
	if len(b.Leases()) != maxPDPerID {
		t.Errorf("one client holds %d prefixes", len(b.Leases()))
	}
}

func TestAddresses(t *testing.T) {
	b := newBench(t, "2001:db8:0:f0::/60", "mixed", "")
	r := got(t, b.Handle(b.msg(msgRequest, "host", ia(optIANA, 1), ia(optIAPD, 1)), peer))
	if !strings.HasPrefix(r, "2001:db8:0:f0::1") || !strings.HasSuffix(r, "/128 2001:db8:0:fc::/62") {
		t.Errorf("address and prefix together: %q", r)
	}
	addr := strings.Fields(r)[0]
	a := leaseOption(netip.MustParsePrefix(addr), 0, 0)
	b.Handle(b.msg(msgDecline, "host", ia(optIANA, 1, a)), peer)
	if again := got(t, b.Handle(b.msg(msgRequest, "host", ia(optIANA, 1)), peer)); again == addr {
		t.Error("a declined address was handed out again")
	}
	if c := b.Handle(b.msg(msgConfirm, "host", ia(optIANA, 1, a)), peer); c == nil {
		t.Error("no answer to confirm")
	}
	s := newBench(t, "2001:db8:0:f0::/60", "stateless", "")
	want(t, "stateless", got(t, s.Handle(s.msg(msgSolicit, "host", ia(optIANA, 1)), peer)), "status2")
}

func TestRestartAndNewPrefix(t *testing.T) {
	f := filepath.Join(t.TempDir(), "leases")
	b := newBench(t, "2001:db8:0:f0::/60", "mixed", f)
	b.Handle(b.msg(msgRequest, "routerA", ia(optIAPD, 1)), peer)
	b.Close()
	b.Server = b.start("2001:db8:0:f0::/60", "mixed", f)
	want(t, "route after restart", b.routes["2001:db8:0:fc::/62"], "fe80::99")
	b.Close()
	b.Server = b.start("2001:db8:1:f0::/60", "mixed", f)
	want(t, "route in the new prefix", b.routes["2001:db8:1:fc::/62"], "fe80::99")
	r := b.Handle(b.msg(msgRenew, "routerA", ia(optIAPD, 1, prefixHint("2001:db8:0:fc::/62"))), peer)
	want(t, "renew swaps the prefix", got(t, r), "2001:db8:1:fc::/62 2001:db8:0:fc::/62-gone")
	if n := strings.Count(string(b.RA(false)), string([]byte{3, 4, 64})); n != 2 {
		t.Errorf("RA carries %d prefixes, want new and old", n)
	}
	b.clock = b.clock.Add(oldValid * time.Second)
	b.Sweep()
	if n := strings.Count(string(b.RA(false)), string([]byte{3, 4, 64})); n != 1 {
		t.Errorf("RA still carries the old prefix")
	}
}

func TestIgnored(t *testing.T) {
	b := newBench(t, "2001:db8:0:f0::/60", "mixed", "")
	good := b.msg(msgRequest, "routerA", ia(optIAPD, 1))
	for name, m := range map[string][]byte{
		"empty": {}, "short": {1, 2, 3}, "relay": append([]byte{12}, good[1:]...),
		"truncated": good[:len(good)-1], "no client id": {1, 0, 0, 0},
		"reply": append([]byte{7}, good[1:]...),
		"other server": func() []byte {
			m := putOption([]byte{msgRequest, 0, 0, 0}, optClientID, []byte("routerA"))
			return append(putOption(m, optServerID, []byte("someone else")), ia(optIAPD, 1)...)
		}(),
	} {
		if r := b.Handle(m, peer); r != nil {
			t.Errorf("%s: answered with %x", name, r)
		}
	}
	if len(b.Leases()) != 0 {
		t.Error("leases were created")
	}
}

func FuzzHandle(f *testing.F) {
	b := newBench(f, "2001:db8:0:f0::/60", "mixed", "")
	for typ := byte(1); typ < 12; typ++ {
		f.Add(b.msg(typ, "routerA", ia(optIANA, 1), ia(optIAPD, 1, prefixHint("::/62"))))
	}
	f.Fuzz(func(t *testing.T, m []byte) {
		if r := b.Handle(m, peer); r != nil {
			got(t, r)
		}
		seen := map[uint32]bool{}
		for _, l := range b.leases {
			if !b.valid(l) {
				t.Fatalf("invalid lease %+v", l)
			}
			if l.Len == 128 {
				continue
			}
			for i := uint32(0); i < 1<<(64-l.Len); i++ {
				if seen[l.Index+i] {
					t.Fatal("overlapping prefixes")
				}
				seen[l.Index+i] = true
			}
		}
	})
}
