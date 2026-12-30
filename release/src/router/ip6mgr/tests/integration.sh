#!/bin/bash
# End-to-end test: real kernel, real dnsmasq, real ip6tables, real clients,
# in network namespaces. Run as root on any Linux box with IPv6:
#
#   tests/integration.sh [path to an ip6tables multi-call binary]
#   QUICK=1 tests/integration.sh ...    only installing, the page and the switch
#
# needs: iproute2 dnsmasq busybox iptables ndisc6 isc-dhcp-client netcat-openbsd
#
#   isp ---- rtr ---- br0  : c1 (SLAAC client)  c2 (DHCPv6 client)
#                 \-- br52 : v1 (guest VLAN client)  r2 (downstream router) ---- d1
#
# The mock "service restart_dnsmasq" writes the same IPv6 lines as the
# firmware's rc/services.c and rc/sdn.c, then runs the postconf hooks.
HERE=$(dirname "$(readlink -f "$0")")
XT="${1:-}"
W=$(mktemp -d /tmp/ip6mgr-test.XXXXXX)
pass=0 fail=0
export W

cleanup() {
	pkill -F "$W/main.pid" 2>/dev/null; pkill -F "$W/sdn.pid" 2>/dev/null
	for n in isp rtr c1 c2 v1 r2 d1; do
		ip netns pids $n 2>/dev/null | xargs -r kill -9 2>/dev/null
		ip netns del $n 2>/dev/null
	done
	[ -n "$KEEP" ] || rm -rf "$W"
}
trap cleanup EXIT
ok()   { pass=$((pass + 1)); echo "  ok    $1"; }
bad()  { fail=$((fail + 1)); echo "  FAIL  $1"; [ -n "$2" ] && echo "        $2"; }
t()    { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d" "$*"; fi; }
nt()   { local d="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$d" "unexpectedly worked: $*"; else ok "$d"; fi; }
has()  { if printf '%s' "$2" | grep -q -- "$3"; then ok "$1"; else bad "$1" "wanted '$3' in: $(echo "$2" | tr '\n' '|')"; fi; }
hasnt(){ if printf '%s' "$2" | grep -q -- "$3"; then bad "$1" "did not want '$3' in: $(echo "$2" | tr '\n' '|')"; else ok "$1"; fi; }
N()    { local n=$1; shift; ip netns exec "$n" "$@"; }

# --------------------------------------------------------------- the router --
mkdir -p "$W"/{bin,mock,nvram,jffs/scripts,addon,run,etc}
# The addon runs with BusyBox tools first, like on the router
for a in $(busybox --list); do case $a in ip|modprobe|service|logger|ping*|nc|sh|mount|umount) ;; *) ln -s "$(command -v busybox)" "$W/bin/$a" ;; esac; done
if [ -n "$XT" ]; then
	for a in ip6tables ip6tables-restore ip6tables-save; do ln -s "$(readlink -f "$XT")" "$W/mock/$a"; done
else
	for a in ip6tables ip6tables-restore ip6tables-save; do ln -s "$(command -v ip6tables-legacy${a#ip6tables} || command -v $a)" "$W/mock/$a"; done
fi
cat > "$W/mock/nvram" <<'M'
#!/bin/sh
case "$1" in
	get) cat "$W/nvram/$2" 2>/dev/null || echo ;;
	set) echo "${2#*=}" > "$W/nvram/${2%%=*}" ;;
esac
M
printf '#!/bin/sh\nshift 2; echo "$*" >> "$W/log"\n' > "$W/mock/logger"
printf '#!/bin/sh\necho "$*" >> "$W/cru"\n' > "$W/mock/cru"
cat > "$W/mock/service" <<'M'
#!/bin/bash
[ "$1" = restart_dnsmasq ] || exit 0
echo x >> "$W/restarts"
for i in main sdn; do pkill -F "$W/$i.pid" 2>/dev/null; done; sleep 0.3
P=$(nvram get ipv6_prefix); L="$W/etc/dnsmasq.conf"; S="$W/etc/dnsmasq-1.conf"
cat > "$L" <<C
pid-file=$W/main.pid
user=root
bind-dynamic
interface=br0
interface=pptp*
no-dhcp-interface=pptp*
no-resolv
no-hosts
dhcp-leasefile=$W/main.leases
dhcp-range=lan,192.168.50.2,192.168.50.254,255.255.255.0,86400s
dhcp-option=lan,3,192.168.50.1
ra-param=br0,10,600
enable-ra
quiet-ra
dhcp-range=lan,${P}1000,${P}2000,64,86400
dhcp-option=lan,option6:23,[::]
address=/router.test/192.168.50.1
C
cat > "$S" <<C
pid-file=$W/sdn.pid
user=root
bind-interfaces
listen-address=192.168.52.1
no-resolv
no-hosts
dhcp-range=br52,192.168.52.2,192.168.52.254,255.255.255.0,86400s
dhcp-option=br52,3,192.168.52.1
dhcp-leasefile=$W/sdn.leases
address=/router.test/192.168.52.1
dhcp-authoritative
C
[ -x "$W/jffs/scripts/dnsmasq.postconf" ] && "$W/jffs/scripts/dnsmasq.postconf" "$L"
[ -x "$W/jffs/scripts/dnsmasq-sdn.postconf" ] && "$W/jffs/scripts/dnsmasq-sdn.postconf" "$S" 1
/usr/sbin/dnsmasq -C "$L" --log-facility="$W/main.log" || echo "MAIN dnsmasq failed" >> "$W/log"
/usr/sbin/dnsmasq -C "$S" --log-facility="$W/sdn.log" || echo "SDN dnsmasq failed" >> "$W/log"
M
# "ip netns exec" hides bind mounts from everyone else, so copy instead
printf '#!/bin/sh\ncat "$3" > "$4"\n' > "$W/mock/mount"; printf '#!/bin/sh\n' > "$W/mock/umount"
chmod +x "$W"/mock/{nvram,logger,cru,service,mount,umount}
nv() { echo "$2" > "$W/nvram/$1"; }
nv lan_ifname br0; nv ipv6_service dhcp6; nv jffs2_on 1; nv jffs2_scripts 1; nv ipv6_fw_enable 1
nv wan0_primary 1; nv productid TEST
nv subnet_rl '<0>br0>192.168.50.1>255.255.255.0>1<1>br52>192.168.52.1>255.255.255.0>1>192.168.52.2>192.168.52.254>86400>>,>>0>>0>0'
# The web UI: enough of /www, and the firmware's own helper.sh functions
mkdir -p "$W"/www/{user,require/modules}
echo '{url: "Advanced_IPv6_Content.asp", tabName: "IPv6"},' > "$W/www/require/modules/menuTree.js"
nv rc_support "ipv6 am_addons mssid"
cat > "$W/helper.sh" <<'M'
am_get_webui_page() {
	am_webui_page="none"
	for i in 1 2 3; do
		page="$W/www/user/user$i.asp"
		if [ -f "$page" ] && [ "$(md5sum < "$1")" = "$(md5sum < "$page")" ]; then am_webui_page="user$i.asp"; return
		elif [ "$am_webui_page" = "none" ] && [ ! -f "$page" ]; then am_webui_page="user$i.asp"; fi
	done
}
M
echo other > "$W/www/user/user1.asp"	# another addon was here first
printf 'other_key keep\n' > "$W/custom_settings.txt"
export IP6MGR_WWW="$W/www" IP6MGR_MENU="$W/menuTree.js" IP6MGR_HELPER="$W/helper.sh" IP6MGR_SETTINGS="$W/custom_settings.txt"
# The shipped daemon is an ARM program, so the test uses a native build
PDD_BIN="${PDD_BIN:-$W/ip6mgr-pdd}"
[ -x "$PDD_BIN" ] || (cd "$HERE/../pdd" && CGO_ENABLED=0 go build -o "$PDD_BIN" .)
export IP6MGR_BASE="$W/addon" IP6MGR_RUN="$W/run" IP6MGR_SCRIPTS="$W/jffs/scripts"
RP="$W/mock:$W/bin:/usr/sbin:/usr/bin:/sbin:/bin"
R()   { ip netns exec rtr env PATH="$RP" "$@"; }
# Debian's BusyBox shell prefers its own "ip" and "logger" over the PATH, which
# the firmware's does not. Commands run in BusyBox ash, hooks in /bin/sh.
cat > "$W/mock/ash-shim" <<'M'
ip() { /sbin/ip "$@"; }
modprobe() { /sbin/modprobe "$@"; }
logger() { "$W/mock/logger" "$@"; }
mount() { "$W/mock/mount" "$@"; }
umount() { "$W/mock/umount" "$@"; }
. "$W/addon/ip6mgr.sh"
M
MGR() { R busybox sh "$W/mock/ash-shim" "$@"; }

# The IPv6 firewall as the firmware builds it (abridged from rc/firewall.c)
firmware_fw() {
	R ip6tables-restore <<F
*filter
:INPUT ACCEPT [0:0]
:FORWARD DROP [0:0]
:OUTPUT ACCEPT [0:0]
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
-A INPUT -i br0 -m state --state NEW -j ACCEPT
-A INPUT -i lo -m state --state NEW -j ACCEPT
-A INPUT -p ipv6-icmp -j ACCEPT
-A INPUT -j DROP
-A FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT
-A FORWARD -i br0 -o wan0 -j ACCEPT
-A FORWARD -i br0 -o br0 -j ACCEPT
COMMIT
F
	R ip6tables -t nat -F
	[ -x "$W/jffs/scripts/firewall-start" ] && {
		R "$W/jffs/scripts/firewall-start" wan0
		# the hook runs in the background; done once the last jump is in
		local i; for i in $(seq 1 30); do sleep 1; R ip6tables -t nat -S POSTROUTING | grep -q IP6MGR && break; done
	}
}
set_pd() { # PREFIX LEN: what the firmware does when a delegation arrives
	local net; net=$1
	nv ipv6_prefix "$1"; nv ipv6_prefix_length "$2"
	N rtr ip -6 addr flush dev br0 scope global
	N rtr ip -6 addr add "${net}1/64" dev br0 nodad
	N isp ip -6 route flush proto static
	N isp ip -6 route add "$1/$2" via fe80::2 dev isp0 proto static
}

# ------------------------------------------------------------- the topology --
for n in isp rtr c1 c2 v1 r2 d1; do ip netns add $n; N $n ip link set lo up; done
ip link add isp0 netns isp type veth peer name wan0 netns rtr
for b in br0 br52; do N rtr ip link add $b type bridge; N rtr ip link set $b up; done
for c in c1:br0 c2:br0 v1:br52 r2:br52; do
	n=${c%:*}; ip link add eth0 netns $n type veth peer name p$n netns rtr
	N rtr ip link set p$n master ${c#*:} up
done
N c1 ip link set eth0 address 02:00:00:00:00:c1; N c2 ip link set eth0 address 02:00:00:00:00:c2
N v1 ip link set eth0 address 02:00:00:00:00:d1
N r2 ip link set eth0 address 02:00:00:00:00:e1; N r2 ip link set eth0 up
ip link add lan0 netns r2 type veth peer name eth0 netns d1; N r2 ip link set lan0 up; N d1 ip link set eth0 up
N r2 sysctl -qw net.ipv6.conf.all.forwarding=1; N r2 sysctl -qw net.ipv6.conf.eth0.accept_ra=2
for n in c1 c2 v1; do N $n ip link set eth0 up; done
for m in xt_tcpudp xt_state xt_NETMAP xt_MASQUERADE ip6table_nat ip6table_filter ip6table_mangle; do modprobe $m 2>/dev/null; done
N isp ip link set isp0 up; N rtr ip link set wan0 up
N rtr sysctl -qw net.ipv6.conf.all.forwarding=1; N isp sysctl -qw net.ipv6.conf.all.forwarding=1
# As with PPPoE: only link-local addresses on the WAN link itself
N isp ip -6 addr add fe80::1/64 dev isp0 nodad; N rtr ip -6 addr add fe80::2/64 dev wan0 nodad
N isp ip -6 addr add 2001:db8:beef::1/128 dev lo
N rtr ip -6 route add default via fe80::1 dev wan0
N rtr ip addr add 192.168.50.1/24 dev br0; N rtr ip addr add 192.168.52.1/24 dev br52
SRV=2001:db8:beef::1
# A server that answers with the address it sees
cat > "$W/srv.py" <<'P'
import socket,sys
s=socket.socket(socket.AF_INET6); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('::',int(sys.argv[1]))); s.listen(8)
while 1:
    c,a=s.accept(); c.sendall(a[0].encode()+b'\n'); c.close()
P
N isp python3 "$W/srv.py" 7000 & N c1 python3 "$W/srv.py" 7000 & N v1 python3 "$W/srv.py" 7000 &
N rtr python3 "$W/srv.py" 8080 &
seen() { N "$1" timeout 6 nc -6 -w 5 "${2:-$SRV}" "${3:-7000}" </dev/null; }

join() { # SLAAC like Android: never speaks DHCPv6
	local n=$1
	N $n ip link set eth0 down; N $n sysctl -qw net.ipv6.conf.eth0.accept_ra=1
	N $n sysctl -qw net.ipv6.conf.eth0.accept_dad=0; N $n ip link set eth0 up
	local i; for i in $(seq 1 16); do addrs $n | grep -q . && break; sleep 1; done
}
addrs() { N $1 ip -6 addr show dev eth0 scope global -deprecated | sed -n 's/^ *inet6 \([^ /]*\).*/\1/p'; }
dhcp6() { # a client that only does DHCPv6, with the route from the RA
	local n=$1; pkill -F "$W/$n.dh" 2>/dev/null
	N $n ip link set eth0 down; N $n sysctl -qw net.ipv6.conf.eth0.accept_ra=1
	N $n sysctl -qw net.ipv6.conf.eth0.autoconf=0; N $n ip link set eth0 up; sleep 3
	: > "$W/$n.lease"
	N $n timeout 25 dhclient -6 -1 -v -pf "$W/$n.dh" -lf "$W/$n.lease" -sf /bin/true eth0 > "$W/$n.dhlog" 2>&1
	local a; a=$(sed -n 's/^ *iaaddr \([^ ]*\) .*/\1/p' "$W/$n.lease" | tail -1)
	[ -n "$a" ] && N $n ip -6 addr add "$a/64" dev eth0 nodad
	echo "$a"
}
ra() { N $1 rdisc6 -1 -r 3 -w 3000 eth0 2>/dev/null; }

flags() { # NET-NS M O A
	local r; r=$(ra $1)
	has "$5: managed=$2"    "$r" "Stateful address conf. *: *$2"
	has "$5: other=$3"      "$r" "Stateful other conf. *: *$3"
	has "$5: autonomous=$4" "$r" "Autonomous address conf. *: *$4"
}

# ------------------------------------------------------------------- tests --
echo "ip6tables: $(R ip6tables --version), kernel $(uname -r)"
set_pd 2001:db8:aa00:: 64; firmware_fw
echo "== stock firmware, 'stateful' selected in the web UI"
R service restart_dnsmasq; sleep 2
flags c1 Yes Yes No "stock"
join c1; [ -z "$(addrs c1)" ] && ok "SLAAC-only client gets no address (the problem to solve)" || bad "baseline" "$(addrs c1)"

echo "== install: main LAN in mixed mode"
printf '#!/bin/sh\necho custom >> "$W/custom"\nexit 0\n' > "$W/jffs/scripts/firewall-start"; chmod +x "$W/jffs/scripts/firewall-start"
mkdir "$W/src"; cp "$HERE/../ip6mgr.sh" "$W/src/"
# In the firmware tree the page is with the others in www/
ASP="$HERE/../ip6mgr.asp"; [ -f "$ASP" ] || ASP="$HERE/../../www/Advanced_IPv6Manager.asp"
cp "$ASP" "$W/src/ip6mgr.asp"; cp "$PDD_BIN" "$W/src/ip6mgr-pdd"
R sh "$W/src/ip6mgr.sh" install > "$W/install.out" 2>&1; sleep 3
has "installer finishes" "$(cat "$W/install.out")" "installed"
flags c1 Yes Yes Yes "mixed"
join c1; A1=$(addrs c1); has "SLAAC client gets an address" "$A1" "^2001:db8:aa00:0:0:ff:fe00:c1\|^2001:db8:aa00::ff:fe00:c1"
A2=$(dhcp6 c2); has "DHCPv6 client gets a lease on the same LAN" "$A2" "^2001:db8:aa00::1[0-9a-f]*$"
has "DHCPv6 lease carries a DNS server" "$(cat "$W/c2.lease")" "dhcp6.name-servers"
t "SLAAC client reaches the internet"  N c1 ping -6 -c1 -W3 $SRV
t "DHCPv6 client reaches the internet" N c2 ping -6 -c1 -W3 -I "$A2" $SRV
t "the two clients reach each other"   N c1 ping -6 -c1 -W3 "$A2"
eqs=$(seen c1); [ "$eqs" = "$A1" ] && ok "native LAN is not translated" || bad "native LAN" "$eqs vs $A1"
has "IPv4 DHCP setup is untouched" "$(cat "$W/etc/dnsmasq.conf")" "^dhcp-range=lan,192.168.50.2,"

delegate() { # get a prefix like a downstream router would, and use it on its LAN
	pkill -F "$W/r2.dh" 2>/dev/null; : > "$W/r2.lease"; N r2 ip -6 addr flush dev lan0 scope global
	N r2 timeout 25 dhclient -6 -P -1 -v -pf "$W/r2.dh" -lf "$W/r2.lease" -sf /bin/true eth0 > "$W/r2.dhlog" 2>&1
	DP=$(sed -n 's/^ *iaprefix \([^ ]*\) .*/\1/p' "$W/r2.lease" | tail -1)
	[ -n "$DP" ] || return 1
	N r2 ip -6 addr add "${DP%/*}1/64" dev lan0 nodad
	N d1 ip -6 addr flush dev eth0 scope global; N d1 ip -6 route flush default 2>/dev/null
	N d1 ip -6 addr add "${DP%/*}5/64" dev eth0 nodad; N d1 ip -6 route add default via "${DP%/*}1"
}

if [ -z "$QUICK" ]; then
echo "== guest VLAN with a single /64 from the ISP (npt, or masq where unsupported)"
MGR add br52 mixed auto; sleep 3
ST=$(MGR status); echo "$ST" | sed 's/^/      | /'
flags v1 Yes Yes Yes "VLAN"
join v1; G=$(addrs v1); has "VLAN client gets an internal address" "$G" "^fd"
t "VLAN client reaches the internet" N v1 ping -6 -c1 -W3 $SRV
S=$(seen v1)
if echo "$ST" | grep -q 'br52.* npt '; then
	NPT=1
	[ "$S" = "2001:db8:aa00:0:0:ff:fe00:d1" ] || [ "$S" = "2001:db8:aa00::ff:fe00:d1" ] &&
		ok "prefix is translated 1:1, host part kept ($G -> $S)" || bad "npt mapping" "$G -> $S"
else
	NPT=0; has "masquerade fallback works ($G -> $S)" "$S" "^2001:db8:aa00:"
	has "and the reason is shown" "$ST" "no NETMAP target"
fi
VD=$(dhcp6 v1); has "DHCPv6 works on the VLAN too" "$VD" "^fd.*:1[0-9a-f]*$"
N v1 sysctl -qw net.ipv6.conf.eth0.autoconf=1; join v1
RT=$(N rtr ip -6 addr show dev br52 scope global | sed -n 's/^ *inet6 \([^ /]*\).*/\1/p')
has "router answers DNS for the VLAN over IPv6" "$(N v1 timeout 5 busybox nslookup router.test "$RT" 2>&1)" "192.168.52.1"
nt "VLAN cannot reach a LAN host"         seen v1 "$A1"
nt "VLAN cannot reach the router's web UI" seen v1 "$RT" 8080
nt "VLAN cannot reach it on the LAN address" seen v1 2001:db8:aa00::1 8080
t  "LAN still reaches the router's web UI" seen c1 2001:db8:aa00::1 8080
t  "LAN client still reaches the internet" N c1 ping -6 -c1 -W3 $SRV

echo "== traffic for unknown ports is not let in"
nt "internet cannot connect to a LAN client" seen isp "$A1"

echo "== address modes on the VLAN"
for m in "slaac No No Yes" "stateless No Yes Yes" "stateful Yes Yes No"; do
	set -- $m; MGR add br52 $1 auto; sleep 2; flags v1 $2 $3 $4 "$1"
done
MGR add br52 off auto; sleep 2
[ -z "$(ra v1 | grep 'Prefix ')" ] && ok "off: nothing is advertised" || bad "off mode"
MGR add br52 mixed auto; sleep 2; join v1

echo "== the firmware rebuilds its firewall"
firmware_fw
t "VLAN is back after a firewall restart" N v1 ping -6 -c1 -W3 $SRV
nt "and still isolated" seen v1 "$A1"
has "the user's own firewall-start still runs" "$(cat "$W/custom")" custom
R ip6tables -t nat -F; nt "(nat table flushed behind our back)" N v1 ping -6 -c1 -W2 $SRV
MGR check; t "the periodic check repairs it" N v1 ping -6 -c1 -W3 $SRV
B=$(wc -l < "$W/restarts"); MGR check; MGR check; MGR apply
[ "$(wc -l < "$W/restarts")" = "$B" ] && ok "no needless dnsmasq restarts" || bad "restart loop"

echo "== the ISP changes the prefix"
set_pd 2001:db8:bb00:: 64; MGR check; sleep 3
S=$(seen v1); has "VLAN keeps working with the new prefix ($S)" "$S" "^2001:db8:bb00:"
[ "$(addrs v1)" = "$G" ] && ok "VLAN client did not have to change its address" || bad "renumbered" "$(addrs v1)"
sleep 8; has "LAN clients get the new prefix" "$(addrs c1)" "^2001:db8:bb00:"

echo "== a /56 from the ISP"
set_pd 2001:db8:cc00:: 56; MGR check; sleep 4
ST=$(MGR status); has "auto switches the VLAN to native" "$ST" "br52.* native  *2001:db8:cc00:ff::"
join v1; G=$(addrs v1); has "VLAN client has a public address" "$G" "2001:db8:cc00:ff:"
[ "$(seen v1)" = "$(echo "$G" | grep 2001)" ] && ok "and is not translated" || bad "native VLAN" "$(seen v1) vs $G"
nt "VLAN is still isolated from the LAN" seen v1 2001:db8:cc00::1 8080
nt "internet cannot connect to the VLAN client" seen isp "$(echo "$G" | grep 2001)"
if [ $NPT = 1 ]; then
	MGR add br52 mixed npt; sleep 3; join v1; S=$(seen v1)
	has "npt uses a /64 of its own when there is one ($S)" "$S" "^2001:db8:cc00:ff:"
	nt "inbound is closed by default" seen isp "$S"
	has "unused addresses in it are rejected, not looped" "$(N rtr ip -6 route show type unreachable)" "2001:db8:cc00:ff::/64"
	nt "(no route back to the ISP for them)" N rtr ip -6 route get 2001:db8:cc00:ff::9
	MGR add br52 mixed npt inbound=1; sleep 3
	nt "inbound=1 alone does not bypass the firmware firewall" seen isp "$S"
	R ip6tables -A FORWARD -m state --state NEW -p tcp --dport 7000 -j ACCEPT	# as the web UI writes it
	t "inbound=1 plus a firewall rule lets a connection in" seen isp "$S"
	MGR add br0 mixed npt; sleep 3; join c1
	[ "$(addrs c1 | grep -c .)" = 1 ] && has "main LAN can be translated as well" "$(addrs c1)" "^fd" || bad "LAN npt" "$(addrs c1)"
	has "and reaches the internet" "$(seen c1)" "^2001:db8:cc00:"
	MGR add br0 mixed native; sleep 2
fi

echo "== prefix delegation to a downstream router on the VLAN (/60 out of the /56)"
N d1 python3 "$W/srv.py" 7000 &
MGR add br52 mixed native pd=60; sleep 4
MGR status | sed 's/^/      | /'
flags v1 Yes Yes Yes "delegating VLAN"
join v1; has "VLAN client uses the first /64 of the block" "$(addrs v1)" "^2001:db8:cc00:f0:"
VD=$(dhcp6 v1); has "DHCPv6 addresses still work beside it" "$VD" "^2001:db8:cc00:f0::1[0-9a-f]*$"
N v1 sysctl -qw net.ipv6.conf.eth0.autoconf=1; join v1
t "downstream router is given a prefix" delegate; echo "      | $DP"
has "it is a /62 from the block" "$DP" "^2001:db8:cc00:fc::/62$"
has "the router has a route to it" "$(N rtr ip -6 route show dev br52)" "2001:db8:cc00:fc::/62 via fe80::ff:fe00:e1"
S=$(seen d1); [ "$S" = "2001:db8:cc00:fc::5" ] && ok "a device behind it reaches the internet untranslated" || bad "behind the router" "$S"
nt "the internet cannot connect to that device" seen isp 2001:db8:cc00:fc::5
nt "that device cannot reach the main LAN" seen d1 2001:db8:cc00::1 8080
has "undelegated space is rejected" "$(N rtr ip -6 route show type unreachable)" "2001:db8:cc00:f0::/60"
B=$(cat "$W/run/pddpid.br52"); MGR check; MGR check
[ "$(cat "$W/run/pddpid.br52")" = "$B" ] && ok "the daemon is left alone when nothing changed" || bad "daemon restarts"
kill "$B"; sleep 1; MGR check; nt "(old daemon is gone)" kill -0 "$B"
t "the periodic check restarts a dead daemon" kill -0 "$(cat "$W/run/pddpid.br52")"
has "and the delegation survives" "$(N rtr ip -6 route show dev br52)" "2001:db8:cc00:fc::/62 via"
MGR add br52 mixed npt pd=60; sleep 3; delegate
if [ $NPT = 1 ]; then
	X=${DP%::*}; X=${X#"${X%?}"}	# position in the block must be the same on both sides
	has "npt: whole block is translated ($DP)" "$(seen d1)" "^2001:db8:cc00:f$X::5$"
else
	has "masq: device behind the router is translated ($DP)" "$(seen d1)" "^2001:db8:cc00:"
fi
MGR add br0 mixed native pd=60; sleep 4
has "the main LAN can delegate too" "$(MGR status)" "br0.*2001:db8:cc00:0::/60"
join c1; has "and keeps its addresses" "$(addrs c1)" "^2001:db8:cc00:0:0:ff:fe00:c1\|^2001:db8:cc00::ff:fe00:c1"
A2=$(dhcp6 c2); has "with DHCPv6 beside SLAAC" "$A2" "^2001:db8:cc00::1[0-9a-f]*$"
MGR add br0 mixed native; sleep 3
[ ! -f "$W/run/pddpid.br0" ] && ok "switching delegation off stops the daemon" || bad "daemon left on br0"
flags c1 Yes Yes Yes "back on dnsmasq"

else	# QUICK
	set_pd 2001:db8:cc00:: 56; MGR check
	N d1 python3 "$W/srv.py" 7000 &
	MGR add br52 mixed auto >/dev/null; sleep 1
fi

echo "== choosing the subnet"
MGR add br52 mixed native subnet=42; sleep 3
has "subnet=42 is used" "$(MGR status)" "br52.* native  *2001:db8:cc00:42::"
MGR add br52 mixed native subnet=0; has "the LAN's own subnet is refused" "$(MGR status)" "subnet is used by another network"

echo "== web page"
J="$W/www/user/ip6mgr/status.json"
has "page is mounted beside other addons" "$(cat "$W/www/user/user2.asp")" "IPv6 Manager"
has "menu entry is there" "$(cat "$W/www/require/modules/menuTree.js")" 'user2.asp", tabName: "IPv6 Manager"'
t "status is valid JSON" python3 -m json.tool "$J"
web() { # what httpd does when the page is applied: write the settings, raise the event
	echo "ip6mgr_cfg $1" >> "$W/custom_settings.txt"
	R "$W/jffs/scripts/service-event" start ip6mgr
	for i in $(seq 1 200); do sleep 1; grep -q "\"req\":\"${1%%;*}\"" "$J" && return; done; return 1
}
S0="INTERNAL_PREFIX=auto;RA_INTERVAL=10;RA_LIFETIME=600;LEASE_TIME=1800;DHCP6_START=1000;DHCP6_END=1fff;SKIP_ACCEL=0"
t "a change from the page is applied" web "101;ENABLED=1;$S0;net,br0,mixed,native,slot=0,isolate=0,inbound=0,pd=0;net,br52,stateless,masq,slot=1,isolate=1,inbound=0,pd=0"
has "without an error" "$(cat "$J")" '"req":"101","error":""'
has "network is reconfigured" "$(MGR status)" "br52 *stateless *masq"
has "settings are taken over" "$(cat "$W/addon/ip6mgr.conf")" "^LEASE_TIME=1800"
[ "$(cat "$W/custom_settings.txt")" = "other_key keep" ] && ok "the shared settings file is left clean" || bad "custom_settings.txt" "$(cat "$W/custom_settings.txt")"
B=$(cat "$W/addon/ip6mgr.conf")
web "102;ENABLED=1;$S0;net,br52,wrong,masq,slot=1"
has "a bad request is refused with a reason" "$(cat "$J")" '"req":"102","error":"mode must be'
web '103;ENABLED=1;net,br52;$(touch,'"$W"'/pwned),masq'
has "odd characters are refused" "$(cat "$J")" '"req":"103","error":"unexpected characters'
[ "$(cat "$W/addon/ip6mgr.conf")" = "$B" ] && [ ! -e "$W/pwned" ] && ok "and nothing was changed" || bad "bad request had an effect"
web "104;ENABLED=1;$S0;net,br0,mixed,native,slot=0"; sleep 2
hasnt "a network removed in the page is cleaned up" "$(N rtr ip -6 addr show dev br52)" "scope global"
web "105;ENABLED=0;$S0;net,br0,mixed,native,slot=0;net,br52,mixed,auto,slot=1"
hasnt "switching off in the page removes the rules" "$(R ip6tables-save)" IP6MGR
web "106;ENABLED=1;$S0;net,br0,mixed,native,slot=0;net,br52,mixed,auto,slot=1"
has "and on again brings them back" "$(R ip6tables-save)" IP6MGR
act() { web "$1;ACTION=$2"; }
t "Refresh button" act 107 refresh
t "Diagnostics button" act 108 doctor
has "sends the report" "$(python3 -c 'import json,sys;print("\n".join(json.load(open(sys.argv[1]))["result"]["report"]))' "$J")" "IPv6 NAT table"
t "Restart button" act 109 restart; has "network still there" "$(MGR status)" "br52 *mixed"
t "Reset button" act 110 reset
has "reset switches off" "$(MGR status)" "disabled"; hasnt "and forgets the VLAN" "$(MGR status)" br52
MGR set LEASE_TIME=1200 RA_INTERVAL=20
has "set changes settings" "$(MGR settings | tr '\n' ' ')" "RA_INTERVAL=20 .*LEASE_TIME=1200"
nt "set refuses nonsense" MGR set LEASE_TIME=soon
has "and keeps the old value" "$(MGR settings)" "LEASE_TIME=1200"
MGR add br52 mixed auto >/dev/null
MGR disable; hasnt "disable works" "$(R ip6tables-save)" IP6MGR
MGR enable; has "enable works" "$(R ip6tables-save)" IP6MGR; sleep 2
t "status is still valid JSON" python3 -m json.tool "$J"

echo "== masq and none"
MGR add br52 slaac masq; sleep 3; join v1
has "masq: the server sees the router's prefix" "$(seen v1)" "^2001:db8:cc00:"
MGR add br52 slaac none; sleep 3; join v1
has "none: local address only" "$(addrs v1)" "^fd"; nt "none: no internet" N v1 ping -6 -c1 -W2 $SRV

echo "== stop, start, uninstall"
MGR stop; sleep 2
hasnt "stop removes the firewall chains" "$(R ip6tables-save)" IP6MGR
hasnt "stop removes the VLAN address" "$(N rtr ip -6 addr show dev br52)" "scope global"
has "stop gives the LAN back to the firmware" "$(cat "$W/etc/dnsmasq.conf")" "^dhcp-range=lan,2001:db8:cc00::1000,2001:db8:cc00::2000,64,86400"
MGR add br52 mixed auto >/dev/null; MGR start; sleep 3; join v1; t "start brings everything back" N v1 ping -6 -c1 -W3 $SRV
MGR uninstall >/dev/null; sleep 2
hasnt "uninstall leaves no rules" "$(R ip6tables-save)" IP6MGR
hasnt "uninstall leaves no menu entry" "$(cat "$W/www/require/modules/menuTree.js")" "IPv6 Manager"
[ "$(ls "$W/www/user")" = user1.asp ] && ok "uninstall leaves only the other addon's page" || bad "pages" "$(ls "$W/www/user")"
hasnt "uninstall leaves no daemon" "$(ps ax)" "ip6mgr-pdd -i"
hasnt "uninstall leaves no routes" "$(N rtr ip -6 route)" unreachable
[ "$(ls "$W/jffs/scripts")" = firewall-start ] && ok "uninstall leaves only the user's script" || bad "scripts" "$(ls "$W/jffs/scripts")"
[ "$(cat "$W/jffs/scripts/firewall-start")" = "$(printf '#!/bin/sh\necho custom >> "$W/custom"\nexit 0')" ] && ok "exactly as it was" || bad "script changed"
[ ! -e "$W/addon" ] && ok "uninstall removes its folder" || bad "folder left"
echo "== as part of the firmware, switched on in the web page only"
mkdir -p "$W/rom"; cp "$HERE/../ip6mgr.sh" "$W/rom/ip6mgr"; chmod +x "$W/rom/ip6mgr"; cp "$PDD_BIN" "$W/rom/ip6mgr-pdd"
cp "$W/src/ip6mgr.asp" "$W/www/Advanced_IPv6Manager.asp"
export IP6MGR_ROM_BIN="$W/rom/ip6mgr" IP6MGR_ROM_SHARE="$W/rom"
ROM() { R "$W/rom/ip6mgr" "$@"; }
rcweb() { # httpd saves the settings, rc runs "ip6mgr web"
	echo "ip6mgr_cfg $1" >> "$W/custom_settings.txt"; ROM web
	grep -q "\"req\":\"${1%%;*}\",\"error\":\"\"" "$J"
}
nv jffs2_scripts 0; set_pd 2001:db8:cc00:: 56; firmware_fw
t "status before anything was ever set up" rcweb "201;ACTION=refresh"
has "says it is off and built in" "$(cat "$J")" '"enabled":0,"builtin":1'
[ ! -e "$W/addon/ip6mgr.conf" ] && ok "looking does not configure anything" || bad "config was written"
t "switch it on in the page" rcweb "202;ENABLED=1;$S0;net,br0,mixed,native,slot=0;net,br52,mixed,auto,slot=1,pd=60"
[ "$(R nvram get jffs2_scripts)" = 1 ] && ok "custom scripts were switched on for it" || bad "jffs2_scripts"
[ ! -f "$W/jffs/scripts/service-event" ] && ok "no second handler for page requests" || bad "service-event hook"
sleep 4; flags c1 Yes Yes Yes "LAN"; join v1
t "VLAN reaches the internet" N v1 ping -6 -c1 -W3 $SRV
t "delegation works" delegate
firmware_fw; t "survives a firewall restart" N v1 ping -6 -c1 -W3 $SRV
has "only settings are kept in /jffs" "$(ls "$W/addon" | tr '\n' ' ')" "^ip6mgr.conf \(ula \)\{0,1\}$"
t "switch it off in the page" rcweb "203;ENABLED=0;$S0;net,br0,mixed,native,slot=0;net,br52,mixed,auto,slot=1,pd=60"
hasnt "no rules left" "$(R ip6tables-save)" IP6MGR; hasnt "no daemon left" "$(ps ax)" "ip6mgr-pdd -i"
hasnt "no hooks left" "$(cat "$W"/jffs/scripts/*)" ip6mgr
has "LAN is back with the firmware" "$(cat "$W/etc/dnsmasq.conf")" "^dhcp-range=lan,2001:db8:cc00::1000"
has "the networks are remembered" "$(ROM status)" "br52 *mixed"
ROM enable; has "the command line switches it on too" "$(ROM status)" "enabled"; ROM disable
hasnt "nothing failed along the way" "$(grep -v "web.conf\|LEASE_TIME must\|nothing was changed" "$W/log")" "failed\|ERROR\|could not"

echo; echo "integration: $pass passed, $fail failed"
[ $fail = 0 ] || { echo "--- log"; tail -30 "$W/log" | sed 's/^/      | /'; }
[ $fail = 0 ]
