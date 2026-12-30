package main

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"log"
	"net/netip"
	"os"
	"sort"
	"time"
)

// DHCPv6 numbers, RFC 8415
const (
	msgSolicit   = 1
	msgAdvertise = 2
	msgRequest   = 3
	msgConfirm   = 4
	msgRenew     = 5
	msgRebind    = 6
	msgReply     = 7
	msgRelease   = 8
	msgDecline   = 9
	msgInfoReq   = 11

	optClientID = 1
	optServerID = 2
	optIANA     = 3
	optIAAddr   = 5
	optStatus   = 13
	optDNS      = 23
	optIAPD     = 25
	optIAPrefix = 26
	optRefresh  = 32

	stNoAddrs   = 2
	stNoBinding = 3
	stNotOnLink = 4
	stNoPrefix  = 6
)

const (
	maxLeases  = 4096
	maxPDPerID = 4 // prefixes one client may hold
	oldValid   = 7200
)

type Config struct {
	Block              netip.Prefix // /48 to /63
	DNS                netip.Addr
	Mode               string
	Lease              uint32
	RouterLife         int
	PoolStart, PoolEnd uint16
	StateFile          string
	MAC                []byte
	MTU                int
}

// Lease is an address (Len 128) or a delegated prefix. Index is relative to
// the block, so that leases survive a change of prefix.
type Lease struct {
	DUID    string `json:"duid"`
	IAID    uint32 `json:"iaid"`
	Len     int    `json:"len"`
	Index   uint32 `json:"index"` // host part, or the number of the first /64
	Peer    string `json:"peer"`
	Expires int64  `json:"expires"`
	Text    string `json:"prefix"` // for the status page
}

type State struct {
	Block    string   `json:"block"`
	Old      string   `json:"old,omitempty"`
	OldUntil int64    `json:"old_until,omitempty"`
	Leases   []*Lease `json:"leases"`
}

type Server struct {
	cfg      Config
	now      func() time.Time
	route    func(add bool, p netip.Prefix, via netip.Addr)
	leases   []*Lease
	old      netip.Prefix // previous block, being phased out
	oldUntil int64
	duid     []byte
}

func NewServer(cfg Config, now func() time.Time, route func(bool, netip.Prefix, netip.Addr)) *Server {
	s := &Server{cfg: cfg, now: now, route: route}
	s.duid = append([]byte{0, 3, 0, 1}, cfg.MAC...) // DUID-LL, Ethernet
	s.load()
	for _, l := range s.leases {
		s.setRoute(l, true)
	}
	s.save()
	return s
}

// ---------------------------------------------------------------- leases --

func (s *Server) size() uint32 { return 1 << (64 - s.cfg.Block.Bits()) }

func blockAdd(b netip.Prefix, n uint32) netip.Addr {
	a := b.Masked().Addr().As16()
	binary.BigEndian.PutUint64(a[:8], binary.BigEndian.Uint64(a[:8])+uint64(n))
	return netip.AddrFrom16(a)
}

func (s *Server) value(l *Lease) netip.Prefix {
	if l.Len == 128 {
		a := s.cfg.Block.Addr().As16()
		binary.BigEndian.PutUint16(a[14:], uint16(l.Index))
		return netip.PrefixFrom(netip.AddrFrom16(a), 128)
	}
	return netip.PrefixFrom(blockAdd(s.cfg.Block, l.Index), l.Len)
}

func (s *Server) setRoute(l *Lease, add bool) {
	if l.Len == 128 {
		return
	}
	via, err := netip.ParseAddr(l.Peer)
	if err != nil {
		return
	}
	s.route(add, s.value(l), via)
}

func (s *Server) load() {
	if s.cfg.StateFile == "" {
		return
	}
	data, err := os.ReadFile(s.cfg.StateFile)
	if err != nil {
		return
	}
	var st State
	if json.Unmarshal(data, &st) != nil {
		return
	}
	now := s.now().Unix()
	if p, err := netip.ParsePrefix(st.Block); err == nil && p != s.cfg.Block {
		s.old, s.oldUntil = p.Masked(), now+oldValid
	} else if p, err := netip.ParsePrefix(st.Old); err == nil && st.OldUntil > now && p != s.cfg.Block {
		s.old, s.oldUntil = p.Masked(), st.OldUntil
	}
	for _, l := range st.Leases {
		if l == nil || l.Expires <= now || !s.valid(l) || s.taken(l.Len, l.Index) {
			continue
		}
		s.leases = append(s.leases, l)
	}
}

func (s *Server) valid(l *Lease) bool {
	if l.Len == 128 {
		return l.Index >= uint32(s.cfg.PoolStart) && l.Index <= uint32(s.cfg.PoolEnd)
	}
	if l.Len <= s.cfg.Block.Bits() || l.Len > 64 {
		return false
	}
	n := uint32(1) << (64 - l.Len)
	return l.Index > 0 && l.Index%n == 0 && l.Index+n <= s.size()
}

func (s *Server) save() {
	if s.cfg.StateFile == "" {
		return
	}
	st := State{Block: s.cfg.Block.String(), Leases: []*Lease{}}
	if s.old.IsValid() {
		st.Old, st.OldUntil = s.old.String(), s.oldUntil
	}
	for _, l := range s.leases {
		l.Text = s.value(l).String()
		st.Leases = append(st.Leases, l)
	}
	data, err := json.Marshal(st)
	if err == nil {
		tmp := s.cfg.StateFile + ".tmp"
		if err = os.WriteFile(tmp, append(data, '\n'), 0o600); err == nil {
			err = os.Rename(tmp, s.cfg.StateFile)
		}
	}
	if err != nil {
		log.Printf("lease file: %v", err)
	}
}

// Sweep removes what has expired.
func (s *Server) Sweep() {
	now := s.now().Unix()
	keep := s.leases[:0]
	changed := false
	for _, l := range s.leases {
		if l.Expires > now {
			keep = append(keep, l)
		} else {
			s.setRoute(l, false)
			changed = true
		}
	}
	s.leases = keep
	if s.old.IsValid() && s.oldUntil <= now {
		s.old = netip.Prefix{}
		changed = true
	}
	if changed {
		s.save()
	}
}

// Close removes the routes but keeps the lease file for the next start.
func (s *Server) Close() {
	for _, l := range s.leases {
		s.setRoute(l, false)
	}
}

func (s *Server) taken(length int, index uint32) bool {
	n := uint32(1)
	if length < 64 {
		n = 1 << (64 - length)
	}
	for _, l := range s.leases {
		if (l.Len == 128) != (length == 128) {
			continue
		}
		m := uint32(1)
		if l.Len < 64 {
			m = 1 << (64 - l.Len)
		}
		if index < l.Index+m && l.Index < index+n {
			return true
		}
	}
	return false
}

func (s *Server) find(duid string, iaid uint32, pd bool) *Lease {
	for _, l := range s.leases {
		if l.DUID == duid && l.IAID == iaid && (l.Len != 128) == pd {
			return l
		}
	}
	return nil
}

func (s *Server) allocAddr(duid string, iaid uint32) *Lease {
	n := uint32(s.cfg.PoolEnd) - uint32(s.cfg.PoolStart) + 1
	h := uint32(2166136261) // FNV-1a: the same client tends to get the same address
	for i := 0; i < len(duid); i++ {
		h = (h ^ uint32(duid[i])) * 16777619
	}
	h ^= iaid
	for i := uint32(0); i < n; i++ {
		idx := uint32(s.cfg.PoolStart) + (h%n+i)%n
		if !s.taken(128, idx) {
			return &Lease{DUID: duid, IAID: iaid, Len: 128, Index: idx}
		}
	}
	return nil
}

// allocPrefix tries the size the client asked for, then smaller ones.
func (s *Server) allocPrefix(duid string, iaid uint32, want int, hint netip.Addr) *Lease {
	held := 0
	for _, l := range s.leases {
		if l.DUID == duid && l.Len != 128 {
			held++
		}
	}
	if held >= maxPDPerID {
		return nil
	}
	bits := s.cfg.Block.Bits()
	if want == 0 {
		want = bits + 2
	}
	if want <= bits {
		want = bits + 1
	}
	if want > 64 {
		want = 64
	}
	if hint.IsValid() && s.cfg.Block.Contains(hint) {
		h, b := hint.As16(), s.cfg.Block.Addr().As16()
		l := &Lease{DUID: duid, IAID: iaid, Len: want,
			Index: uint32(binary.BigEndian.Uint64(h[:8]) - binary.BigEndian.Uint64(b[:8]))}
		if s.valid(l) && !s.taken(l.Len, l.Index) {
			return l
		}
	}
	for ; want <= 64; want++ {
		n := uint32(1) << (64 - want)
		// From the top down, which keeps large holes in one piece. Index 0
		// is the network's own /64.
		for idx := s.size() - n; idx > 0; idx -= n {
			if !s.taken(want, idx) {
				return &Lease{DUID: duid, IAID: iaid, Len: want, Index: idx}
			}
		}
	}
	return nil
}

// ---------------------------------------------------------------- DHCPv6 --

type option struct {
	code uint16
	data []byte
}

// parseOptions fails on anything that does not add up to the last byte.
func parseOptions(b []byte) ([]option, bool) {
	var out []option
	for len(b) > 0 {
		if len(b) < 4 {
			return nil, false
		}
		n := int(binary.BigEndian.Uint16(b[2:]))
		if len(b) < 4+n {
			return nil, false
		}
		out = append(out, option{binary.BigEndian.Uint16(b), b[4 : 4+n]})
		b = b[4+n:]
	}
	return out, true
}

func putOption(b []byte, code uint16, data []byte) []byte {
	b = binary.BigEndian.AppendUint16(b, code)
	b = binary.BigEndian.AppendUint16(b, uint16(len(data)))
	return append(b, data...)
}

func status(code uint16) []byte {
	return putOption(nil, optStatus, binary.BigEndian.AppendUint16(nil, code))
}

func (s *Server) timers() (t1, t2, pref, valid uint32) {
	valid = s.cfg.Lease
	pref = valid / 4 * 3
	// Renew often: it is how downstream routers learn about a new prefix
	t1 = min(valid/2, 600)
	return t1, max(t1, valid/8*5), pref, valid
}

func leaseOption(p netip.Prefix, pref, valid uint32) []byte {
	a := p.Addr().As16()
	var d []byte
	if p.Bits() == 128 {
		d = append(d, a[:]...)
		d = binary.BigEndian.AppendUint32(d, pref)
		return putOption(nil, optIAAddr, binary.BigEndian.AppendUint32(d, valid))
	}
	d = binary.BigEndian.AppendUint32(d, pref)
	d = binary.BigEndian.AppendUint32(d, valid)
	d = append(d, byte(p.Bits()))
	return putOption(nil, optIAPrefix, append(d, a[:]...))
}

// iaValues lists the addresses or prefixes inside an IA option.
func iaValues(body []byte) []netip.Prefix {
	opts, ok := parseOptions(body)
	if !ok {
		return nil
	}
	var out []netip.Prefix
	for _, o := range opts {
		switch {
		case o.code == optIAAddr && len(o.data) >= 24:
			a, _ := netip.AddrFromSlice(o.data[:16])
			out = append(out, netip.PrefixFrom(a, 128))
		case o.code == optIAPrefix && len(o.data) >= 25 && o.data[8] <= 128:
			a, _ := netip.AddrFromSlice(o.data[9:25])
			out = append(out, netip.PrefixFrom(a, int(o.data[8])))
		}
	}
	return out
}

// Handle processes one client message and returns the reply, or nil.
func (s *Server) Handle(msg []byte, peer netip.Addr) []byte {
	if len(msg) < 4 {
		return nil
	}
	typ := msg[0]
	opts, ok := parseOptions(msg[4:])
	if !ok {
		return nil
	}
	var client, server []byte
	ias := 0
	for _, o := range opts {
		switch o.code {
		case optClientID:
			client = o.data
		case optServerID:
			server = o.data
		case optIANA, optIAPD:
			ias++
		}
	}
	if len(client) > 130 || ias > 8 || (client == nil && typ != msgInfoReq) || (client != nil && len(client) < 3) {
		return nil
	}
	switch typ {
	case msgSolicit, msgConfirm, msgRebind:
		if server != nil {
			return nil
		}
	case msgRequest, msgRenew, msgRelease, msgDecline:
		if !bytes.Equal(server, s.duid) {
			return nil
		}
	case msgInfoReq:
		if ias > 0 || (server != nil && !bytes.Equal(server, s.duid)) {
			return nil
		}
	default:
		return nil
	}

	s.Sweep()
	reply := []byte{msgReply, msg[1], msg[2], msg[3]}
	if typ == msgSolicit {
		reply[0] = msgAdvertise
	}
	reply = putOption(reply, optServerID, s.duid)
	if client != nil {
		reply = putOption(reply, optClientID, client)
	}

	duid := hex.EncodeToString(client)
	dirty, useful := false, false
	if typ == msgConfirm {
		values := 0
		var code uint16
		for _, o := range opts {
			if o.code == optIANA && len(o.data) >= 12 {
				for _, v := range iaValues(o.data[12:]) {
					values++
					if !netip.PrefixFrom(s.cfg.Block.Addr(), 64).Contains(v.Addr()) {
						code = stNotOnLink
					}
				}
			}
		}
		if values == 0 {
			return nil
		}
		return append(reply, status(code)...)
	}
	for _, o := range opts {
		if (o.code != optIANA && o.code != optIAPD) || len(o.data) < 12 {
			continue
		}
		pd := o.code == optIAPD
		iaid := binary.BigEndian.Uint32(o.data)
		asked := iaValues(o.data[12:])
		l := s.find(duid, iaid, pd)
		var body []byte // options inside the IA
		grant := false

		switch typ {
		case msgSolicit, msgRequest:
			if l == nil && len(s.leases) < maxLeases {
				if pd {
					want, hint := 0, netip.Addr{}
					if len(asked) > 0 {
						want, hint = asked[0].Bits(), asked[0].Addr()
					}
					l = s.allocPrefix(duid, iaid, want, hint)
				} else if s.cfg.Mode != "stateless" {
					l = s.allocAddr(duid, iaid)
				}
				if l != nil && typ == msgRequest {
					s.leases = append(s.leases, l)
				}
			}
			grant = l != nil
		case msgRenew, msgRebind:
			grant = l != nil
			if l == nil && typ == msgRebind {
				continue // another server may know this client
			}
		case msgRelease, msgDecline:
			if l != nil {
				s.setRoute(l, false)
				if typ == msgDecline && !pd {
					// Someone else uses it: keep it out of the pool for a while
					l.DUID, l.Expires = "declined", s.now().Unix()+3600
				} else {
					l.Expires = 0
				}
				dirty = true
			} else {
				body = status(stNoBinding)
			}
		}

		t1, t2, pref, valid := s.timers()
		if grant {
			useful = true
			v := s.value(l)
			body = append(body, leaseOption(v, pref, valid)...)
			if typ != msgSolicit {
				for _, a := range asked { // take back what is no longer valid
					if a != v && typ != msgRequest {
						body = append(body, leaseOption(a, 0, 0)...)
					}
				}
				l.Expires = s.now().Unix() + int64(valid)
				if p := peer.WithZone("").String(); l.Peer != p || typ == msgRequest {
					if l.Peer != "" && l.Peer != p {
						s.setRoute(l, false)
					}
					l.Peer = p
				}
				s.setRoute(l, true)
				dirty = true
			}
		} else {
			t1, t2 = 0, 0
			switch {
			case typ == msgSolicit || typ == msgRequest:
				if pd {
					body = status(stNoPrefix)
				} else {
					body = status(stNoAddrs)
				}
			case typ == msgRenew:
				body = status(stNoBinding)
			}
		}
		ia := binary.BigEndian.AppendUint32(nil, iaid)
		ia = binary.BigEndian.AppendUint32(ia, t1)
		ia = binary.BigEndian.AppendUint32(ia, t2)
		reply = putOption(reply, o.code, append(ia, body...))
	}
	switch typ {
	case msgRebind:
		if !useful {
			return nil
		}
	case msgRelease, msgDecline:
		reply = append(reply, status(0)...)
	case msgInfoReq:
		reply = putOption(reply, optRefresh, binary.BigEndian.AppendUint32(nil, 600))
	}
	dns := s.cfg.DNS.As16()
	reply = putOption(reply, optDNS, dns[:])
	if dirty {
		s.Sweep()
		s.save()
	}
	return reply
}

// ---------------------------------------------------- router advertisement --

// RA builds the advertisement. The kernel fills in the checksum.
func (s *Server) RA(final bool) []byte {
	flags := byte(0x40) // O: other configuration by DHCPv6
	if s.cfg.Mode != "stateless" {
		flags |= 0x80 // M: addresses by DHCPv6
	}
	life := s.cfg.RouterLife
	if final {
		life = 0
	}
	b := []byte{134, 0, 0, 0, 64, flags, byte(life >> 8), byte(life), 0, 0, 0, 0, 0, 0, 0, 0}
	b = append(b, 1, 1)
	b = append(b, s.cfg.MAC...)
	b = append(b, 5, 1, 0, 0)
	b = binary.BigEndian.AppendUint32(b, uint32(s.cfg.MTU))

	prefix := func(p netip.Prefix, valid, pref uint32) {
		pf := byte(0x80) // on-link
		if s.cfg.Mode != "stateful" {
			pf |= 0x40 // autonomous: SLAAC
		}
		a := p.Addr().As16()
		b = append(b, 3, 4, 64, pf)
		b = binary.BigEndian.AppendUint32(b, valid)
		b = binary.BigEndian.AppendUint32(b, pref)
		b = append(b, 0, 0, 0, 0)
		b = append(b, a[:8]...)
		b = append(b, 0, 0, 0, 0, 0, 0, 0, 0)
	}
	_, _, pref, valid := s.timers()
	prefix(s.cfg.Block, valid, pref)
	if left := s.oldUntil - s.now().Unix(); s.old.IsValid() && left > 0 {
		prefix(s.old, uint32(left), 0) // stop using it for new connections
	}
	if !final {
		dns := s.cfg.DNS.As16()
		b = append(b, 25, 3, 0, 0)
		b = binary.BigEndian.AppendUint32(b, valid)
		b = append(b, dns[:]...)
	}
	return b
}

// Leases returns a sorted copy, for the tests.
func (s *Server) Leases() []string {
	var out []string
	for _, l := range s.leases {
		out = append(out, s.value(l).String())
	}
	sort.Strings(out)
	return out
}
