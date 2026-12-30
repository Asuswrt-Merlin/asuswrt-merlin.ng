#!/bin/sh
# Unit tests for the address maths and the config parser. No root needed.
# Usage: tests/unit.sh   (or: busybox sh tests/unit.sh)
HERE=$(dirname "$(readlink -f "$0")")
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export IP6MGR_LIB=1 IP6MGR_BASE="$T" IP6MGR_RUN="$T/run" IP6MGR_SCRIPTS="$T/scripts"
nvram() { [ "$2" = lan_ifname ] && echo br0; }
logger() { :; }
. "$HERE/../ip6mgr.sh"
pass=0 fail=0
eq() {
	if [ "$2" = "$3" ]; then pass=$((pass + 1))
	else fail=$((fail + 1)); echo "FAIL $1: expected '$3', got '$2'"; fi
}
ok()  { if ( eval "$2" ) >/dev/null 2>&1; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1"; fi; }
nok() { if ( eval "$2" ) >/dev/null 2>&1; then fail=$((fail + 1)); echo "FAIL $1"; else pass=$((pass + 1)); fi; }

eq "expand"        "$(ip6_groups 2001:db8::1)"              "2001 db8 0 0 0 0 0 1"
eq "expand mid"    "$(ip6_groups 2001:DB8:0:00aB::5:6/64)"  "2001 db8 0 ab 0 0 5 6"
eq "expand ::"     "$(ip6_groups ::)"                       "0 0 0 0 0 0 0 0"
eq "expand full"   "$(ip6_groups 1:2:3:4:5:6:7:8)"          "1 2 3 4 5 6 7 8"
eq "expand tail"   "$(ip6_groups fd12:3456:789a::)"         "fd12 3456 789a 0 0 0 0 0"
for bad in "" 1:2:3 1::2::3 12345:: g:: 1:2:3:4:5:6:7:8:9 ::ffff:1.2.3.4 1:::2 '::$(id)'; do
	nok "reject '$bad'" "ip6_groups '$bad'"
done
eq "net /64"       "$(ip6_net64 2001:db8:1:2:3::4 64 0)"    "2001:db8:1:2::"
eq "net /56 top"   "$(ip6_net64 2001:db8:1:ab00:: 56 255)"  "2001:db8:1:abff::"
eq "net /56 host"  "$(ip6_net64 2001:db8:1:ab12:: 56 3)"    "2001:db8:1:ab03::"
eq "net /60"       "$(ip6_net64 2001:db8:1:abc0:: 60 15)"   "2001:db8:1:abcf::"
eq "net /61"       "$(ip6_net64 2001:db8:1:abc8:: 61 7)"    "2001:db8:1:abcf::"
eq "net /48"       "$(ip6_net64 fd00:1:2:: 48 4097)"        "fd00:1:2:1001::"
eq "net /32"       "$(ip6_net64 2001:db8:: 32 5)"           "2001:db8:0:5::"
eq "max /56"       "$(subnet_max 56)" 255
eq "max /63"       "$(subnet_max 63)" 1
eq "max /64"       "$(subnet_max 64)" 0
eq "max /40"       "$(subnet_max 40)" 65535

cfg() { printf '%b' "$1" > "$T/ip6mgr.conf"; }
cfg 'ENABLED=1\r\n# c\n\tRA_INTERVAL=30 # x\nnet br0 mixed native slot=0\nnet br52 slaac npt slot=3 inbound=1\n'
ok  "good config" conf_load
conf_load
eq "nets" "$NETS" "br0 br52"
eq "interval" "$RA_INTERVAL" 30
net_get br52; eq "net_get" "$N_MODE $N_UP $N_SLOT $N_ISO $N_IN" "slaac npt 3 1 1"
net_get br0;  eq "lan not isolated" "$N_ISO" 0
for bad in 'FOO=1' 'ENABLED=yes' 'LEASE_TIME=1h' 'INTERNAL_PREFIX=fd00::/64' 'DHCP6_START=12345' 'garbage' \
	'net br1 mixed npt' 'net br1 both npt slot=1' 'net br1 mixed nat slot=1' 'net br1;id mixed npt slot=1' \
	'net br1 mixed npt slot=1 foo=1' 'net br1 mixed npt slot=1\nnet br2 mixed npt slot=1' \
	'net br1 mixed npt slot=1\nnet br1 mixed npt slot=2' 'net br1 mixed npt slot=x' 'net br1 mixed npt slot=9999999999999'; do
	cfg "$bad\n"; nok "reject config: $bad" conf_load
done

for bad in 'net br1 slaac npt slot=1 pd=60' 'net br1 mixed npt slot=1 pd=55' 'net br1 mixed npt slot=1 pd=64' \
	'net br1 mixed npt slot=201 pd=60' 'net br1 mixed npt slot=1 subnet=xyz'; do
	cfg "$bad\n"; nok "reject config: $bad" conf_load
done

# Places in the delegated prefix
alloc() { # PDLEN CONFIG -> "br0:0/1 br52:ff/1 ..."
	PD=2001:db8:: PDLEN="$1"; cfg "$2"; conf_load; subnet_alloc
	printf '%s' "$IDXDB" | while read -r i x n; do
		if [ "$x" -ge 0 ]; then printf '%s:%x/%s ' "$i" "$x" "$n"; else printf '%s:%s/%s ' "$i" "$x" "$n"; fi
	done
}
L='net br0 mixed native slot=0\n'
eq "alloc /56" "$(alloc 56 "${L}net br1 mixed auto slot=1\nnet br2 mixed npt slot=2\n")" "br0:0/1 br1:ff/1 br2:fe/1 "
eq "alloc /64" "$(alloc 64 "${L}net br1 mixed auto slot=1\n")" "br0:0/1 br1:-1/1 "
eq "alloc block below singles" "$(alloc 56 "${L}net br1 mixed auto slot=1\nnet br2 mixed auto slot=2 pd=60\n")" "br0:0/1 br1:ff/1 br2:e0/16 "
eq "alloc two blocks" "$(alloc 56 "${L}net br1 mixed auto slot=1 pd=60\nnet br2 mixed auto slot=2 pd=60\n")" "br0:0/1 br1:f0/16 br2:e0/16 "
eq "alloc LAN block" "$(alloc 60 "net br0 mixed native slot=0 pd=61\nnet br1 mixed auto slot=1\n")" "br0:0/8 br1:f/1 "
eq "alloc LAN takes all" "$(alloc 60 "net br0 mixed native slot=0 pd=60\nnet br1 mixed auto slot=1\n")" "br0:0/16 br1:-1/1 "
eq "alloc LAN too big" "$(alloc 62 "net br0 mixed native slot=0 pd=60\n")" "br0:-1/16 "
eq "alloc block never on LAN" "$(alloc 60 "${L}net br1 mixed auto slot=1 pd=60\n")" "br0:0/1 br1:-1/16 "
eq "alloc fixed" "$(alloc 56 "${L}net br1 mixed auto slot=1\nnet br2 mixed native slot=2 subnet=ff\n")" "br0:0/1 br2:ff/1 br1:fe/1 "
eq "alloc fixed misaligned" "$(alloc 56 "${L}net br1 mixed native slot=1 pd=60 subnet=18\n")" "br0:0/1 br1:-2/16 "
eq "alloc fixed too high" "$(alloc 60 "${L}net br1 mixed native slot=1 subnet=10\n")" "br0:0/1 br1:-2/1 "
eq "alloc fixed taken" "$(alloc 56 "${L}net br1 mixed native slot=1 subnet=0\n")" "br0:0/1 br1:-3/1 "
eq "alloc npt may share" "$(alloc 56 "${L}net br1 mixed npt slot=1 subnet=0\n")" "br0:0/1 br1:0/1 "
eq "alloc skips masq" "$(alloc 56 "${L}net br1 mixed masq slot=1\n")" "br0:0/1 "

# Things the firmware's BusyBox ash does not have
code=$(grep -v '^[[:space:]]*#' "$HERE/../ip6mgr.sh")
for w in 'command -v' ' seq ' ' od ' ' awk ' '\[\[ ' 'function '; do
	nok "avoids '$w'" "printf '%s' \"\$code\" | grep -q -- '$w'"
done

echo "unit: $pass passed, $fail failed"
[ "$fail" = 0 ]
