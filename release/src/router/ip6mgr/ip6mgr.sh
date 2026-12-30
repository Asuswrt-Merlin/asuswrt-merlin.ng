#!/bin/sh
#
# ip6mgr - IPv6 LAN/VLAN manager for Asuswrt-Merlin
#
#  * Address modes per network: slaac, stateless, stateful, or mixed
#    (SLAAC and DHCPv6 clients working side by side on the same LAN).
#  * Upstream modes per network: native, npt (1:1 prefix translation),
#    masq (NAT66), auto or none - so guest networks and VLANs can have
#    IPv6 even when the ISP only delegates a single /64.
#
# Targets the BusyBox ash shipped with the firmware. No Entware needed.
#
# shellcheck shell=dash disable=SC3043

VERSION="0.1.0"
NAME="ip6mgr"

# Overridable so that the test suite can run the real script in a sandbox.
BASE_DIR="${IP6MGR_BASE:-/jffs/addons/$NAME}"
SCRIPTS_DIR="${IP6MGR_SCRIPTS:-/jffs/scripts}"
RUN_DIR="${IP6MGR_RUN:-/tmp/$NAME}"
CONF="$BASE_DIR/$NAME.conf"
SELF="$BASE_DIR/$NAME.sh"
CMD="$SELF"
LOCK="$RUN_DIR/lock"
PDD="$BASE_DIR/$NAME-pdd"

# Web UI (Asuswrt-Merlin addons API)
WWW="${IP6MGR_WWW:-/www}"
MENU_TMP="${IP6MGR_MENU:-/tmp/menuTree.js}"
HELPER="${IP6MGR_HELPER:-/usr/sbin/helper.sh}"
SETTINGS="${IP6MGR_SETTINGS:-/jffs/addons/custom_settings.txt}"
WEB_DIR="$WWW/user/$NAME"

# Firmware that ships ip6mgr has the script in the PATH, its page in the menu
# and starts "ip6mgr web" for it. Only the configuration is kept in /jffs then.
ROM_BIN="${IP6MGR_ROM_BIN:-/usr/sbin/$NAME}"
ROM_SHARE="${IP6MGR_ROM_SHARE:-/usr/share/$NAME}"
BUILTIN=0
if [ -x "$ROM_BIN" ] && [ -f "$WWW/Advanced_IPv6Manager.asp" ]; then
	BUILTIN=1
	SELF="$ROM_BIN"
	CMD="$NAME"
	PDD="$ROM_SHARE/$NAME-pdd"
fi

HOOKS="firewall-start nat-start services-start wan-event service-event dnsmasq.postconf dnsmasq-sdn.postconf"

# Settings defaults (see README.md)
ENABLED=1
INTERNAL_PREFIX=auto
RA_INTERVAL=10
RA_LIFETIME=600
LEASE_TIME=3600
DHCP6_START=1000
DHCP6_END=1fff
SKIP_ACCEL=0

# ---------------------------------------------------------------- helpers --

log() { logger -t "$NAME" "$*"; [ -t 1 ] && echo "$NAME: $*"; return 0; }
die() { logger -t "$NAME" "ERROR: $*"; echo "$NAME: error: $*" >&2; exit 1; }

# The firmware's ash is built without "command"
have() { which "$1" >/dev/null 2>&1; }

is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; return 0; }

is_hex16() {
	case "$1" in ''|*[!0-9a-fA-F]*|?????*) return 1 ;; esac
	return 0
}

is_iface() {
	case "$1" in ''|-*|.|..|*[!A-Za-z0-9_.-]*|????????????????*) return 1 ;; esac
	return 0
}

lock_take() {
	local n=0 owner
	mkdir -p "$RUN_DIR"
	until mkdir "$LOCK" 2>/dev/null; do
		owner=$(cat "$LOCK/pid" 2>/dev/null)
		if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then
			rm -rf "$LOCK"
			continue
		fi
		n=$((n + 1))
		# A postconf hook blocks the firmware, so never wait for long.
		[ "$n" -ge 20 ] && { log "lock is busy, giving up"; return 1; }
		sleep 1
	done
	echo "$$" > "$LOCK/pid"
	trap 'rm -rf "$LOCK"' EXIT
	trap 'exit 1' INT TERM HUP
}

lock_drop() { rm -rf "$LOCK"; trap - EXIT INT TERM HUP; }

# ----------------------------------------------------- IPv6 address maths --

# ip6_groups ADDR[/LEN] -> eight lower-case hex groups without leading zeros
ip6_groups() {
	local addr="${1%%/*}" head tail nh nt g out="" IFS
	case "$addr" in
		''|*[!0-9a-fA-F:]*|*:::*|*::*::*) return 1 ;;
		*::*) head="${addr%%::*}"; tail="${addr#*::}" ;;
		*) head="$addr"; tail="" ;;
	esac
	IFS=:
	# shellcheck disable=SC2086
	set -- $head; nh=$#
	# shellcheck disable=SC2086
	set -- $tail; nt=$#
	case "$addr" in
		*::*) [ $((nh + nt)) -le 7 ] || return 1 ;;
		*) [ "$nh" -eq 8 ] || return 1 ;;
	esac
	# shellcheck disable=SC2086
	set -- $head
	for g in "$@"; do is_hex16 "$g" || return 1; out="$out $g"; done
	while [ $((nh + nt)) -lt 8 ]; do out="$out 0"; nh=$((nh + 1)); done
	# shellcheck disable=SC2086
	set -- $tail
	for g in "$@"; do is_hex16 "$g" || return 1; out="$out $g"; done
	IFS=' '
	# shellcheck disable=SC2086
	set -- $out
	printf '%x %x %x %x %x %x %x %x\n' "0x$1" "0x$2" "0x$3" "0x$4" "0x$5" "0x$6" "0x$7" "0x$8"
}

# ip6_net64 PREFIX LEN INDEX -> "a:b:c:d::", subnet INDEX of PREFIX/LEN
ip6_net64() {
	local len="$2" idx="$3" g keep mask i=0 out="" groups
	groups=$(ip6_groups "$1") || return 1
	# shellcheck disable=SC2086
	set -- $groups
	for g in "$1" "$2" "$3" "$4"; do
		keep=$((len - 16 * i))
		[ "$keep" -lt 0 ] && keep=0
		[ "$keep" -gt 16 ] && keep=16
		mask=$(((0xffff << (16 - keep)) & 0xffff))
		g=$((0x$g & mask))
		[ "$i" -eq 3 ] && g=$((g | (idx & ~mask & 0xffff)))
		out="$out$(printf '%x' "$g"):"
		i=$((i + 1))
	done
	echo "$out:"
}

# Highest usable subnet index in a prefix of length LEN (capped to 16 bits)
subnet_max() {
	local bits=$((64 - $1))
	[ "$bits" -gt 16 ] && bits=16
	echo $(((1 << bits) - 1))
}

# The /64 an address belongs to, in the same spelling as ip6_net64
net_of() { ip6_net64 "$1" 64 0; }

# ---------------------------------------------------------- configuration --

# Sets: NETS, and for each network the line can be read with net_get.
conf_load() {
	local line key val n=0
	NETS="" SLOTS=" " NETDB=""
	if [ ! -f "$CONF" ]; then
		[ "$BUILTIN" = 1 ] || die "$CONF not found, run: $CMD install"
		# Never switched on: show what switching it on would do
		ENABLED=0
		conf_net 0 "net $(lan_if) mixed native slot=0"
		return 0
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		line=$(printf '%s\n' "${line%%#*}" | tr -d '\r' | tr '\t' ' ' | sed 's/^ *//')
		case "$line" in
			*[!\ ]*) ;;
			*) continue ;;
		esac
		case "$line" in
			net\ *) conf_net "$n" "$line" ;;
			*=*)
				key="${line%%=*}"; val="${line#*=}"; val="${val%% *}"
				conf_set "$n" "$key" "$val" ;;
			*) die "$CONF line $n: not understood: $line" ;;
		esac
	done < "$CONF"
}

# Before anything edits the file
conf_ensure() {
	[ -f "$CONF" ] && return 0
	mkdir -p "$BASE_DIR"
	conf_load
	conf_write "net $(lan_if) mixed native slot=0"
}

conf_set() {
	local n="$1" key="$2" val="$3"
	case "$key" in
		ENABLED|SKIP_ACCEL)
			case "$val" in 0|1) ;; *) die "$CONF line $n: $key must be 0 or 1" ;; esac ;;
		RA_INTERVAL|RA_LIFETIME|LEASE_TIME)
			is_uint "$val" || die "$CONF line $n: $key must be a number of seconds" ;;
		DHCP6_START|DHCP6_END)
			is_hex16 "$val" || die "$CONF line $n: $key must be 1-4 hex digits" ;;
		INTERNAL_PREFIX)
			[ "$val" = auto ] || { [ "${val##*/}" = 48 ] && ip6_groups "$val" >/dev/null; } ||
				die "$CONF line $n: INTERNAL_PREFIX must be 'auto' or a /48" ;;
		*) die "$CONF line $n: unknown setting $key" ;;
	esac
	eval "$key=\$val"
}

conf_net() {
	local n="$1" iface mode up opt slot="" isolate="" inbound=0 pd=0 subnet=-
	# shellcheck disable=SC2086
	set -- $2
	iface="$2"; mode="$3"; up="$4"
	is_iface "$iface" || die "$CONF line $n: bad interface name"
	case " $NETS " in *" $iface "*) die "$CONF line $n: $iface is listed twice" ;; esac
	case "$mode" in
		slaac|stateless|stateful|mixed|off) ;;
		*) die "$CONF line $n: mode must be slaac, stateless, stateful, mixed or off" ;;
	esac
	case "$up" in
		native|npt|masq|auto|none) ;;
		*) die "$CONF line $n: upstream must be native, npt, masq, auto or none" ;;
	esac
	shift 4
	for opt in "$@"; do
		case "$opt" in
			slot=*) slot="${opt#*=}" ;;
			isolate=0|isolate=1) isolate="${opt#*=}" ;;
			inbound=0|inbound=1) inbound="${opt#*=}" ;;
			pd=0|pd=5[6-9]|pd=6[0-3]) pd="${opt#*=}" ;;
			subnet=*)
				is_hex16 "${opt#*=}" || die "$CONF line $n: subnet must be 1-4 hex digits"
				subnet=$((0x${opt#*=})) ;;
			*) die "$CONF line $n: unknown option $opt" ;;
		esac
	done
	if ! is_uint "$slot" || [ "${#slot}" -gt 4 ] || [ "$slot" -gt 4000 ]; then
		die "$CONF line $n: slot=0..4000 is required"
	fi
	if [ "$pd" != 0 ]; then
		[ "$mode" != slaac ] || die "$CONF line $n: pd needs DHCPv6, use mixed, stateless or stateful"
		[ "$slot" -le 200 ] || die "$CONF line $n: slot must be 200 or less with pd"
	fi
	case "$SLOTS" in *" $slot "*) die "$CONF line $n: slot $slot is used twice" ;; esac
	[ -n "$isolate" ] || { [ "$iface" = "$(lan_if)" ] && isolate=0 || isolate=1; }
	NETS="${NETS:+$NETS }$iface"
	SLOTS="$SLOTS$slot "
	NETDB="$NETDB$iface $mode $up $slot $isolate $inbound $pd $subnet
"
}

# net_get IFACE -> N_MODE N_UP N_SLOT N_ISO N_IN N_PD N_SUB
net_get() {
	local want="$1" i
	while read -r i N_MODE N_UP N_SLOT N_ISO N_IN N_PD N_SUB; do
		[ "$i" = "$want" ] && return 0
	done <<-EOF
	$NETDB
	EOF
	return 1
}

lan_if() {
	[ -n "$LAN_IF" ] || LAN_IF=$(nvram get lan_ifname)
	echo "${LAN_IF:-br0}"
}

# ------------------------------------------------------------- WAN context --

# Sets: SERVICE WAN6 PD PDLEN
wan_detect() {
	local u pre="ipv6_" p
	for u in 1 2 3; do
		[ "$(nvram get "wan${u}_primary")" = 1 ] && [ -n "$(nvram get "ipv6${u}_service")" ] &&
			pre="ipv6${u}_"
	done
	SERVICE=$(nvram get "${pre}service")
	WAN6=$(ip -6 route show default 2>/dev/null | sed -n 's/^default .*dev \([^ ]*\).*/\1/p' | sed -n 1p)
	PD=$(nvram get "${pre}prefix"); PD="${PD%%/*}"
	PDLEN=$(nvram get "${pre}prefix_length")
	is_uint "$PDLEN" || PDLEN=64
	case "$SERVICE" in
		ipv6pt|flets) PD="" ;;	# passthrough: nothing is routed to us
	esac
	if [ -n "$PD" ] && ! ip6_groups "$PD" >/dev/null; then PD=""; fi
	# Longer than /64 cannot carry SLAAC and cannot be mapped 1:1.
	[ "$PDLEN" -gt 64 ] && PD=""
	# A tunnel or static setup may only show up on the LAN bridge.
	if [ -z "$PD" ] && [ "$PDLEN" -le 64 ]; then
		case "$SERVICE" in ipv6pt|flets) return 0 ;; esac
		for p in $(if_addrs "$(lan_if)"); do
			case "$p" in f[cd]*) continue ;; esac
			[ "${p#*/}" = 64 ] && { PD="$(net_of "$p")"; PDLEN=64; break; }
		done
	fi
	return 0
}

service_ok() {
	case "$SERVICE" in ''|disabled) return 1 ;; esac
	return 0
}

if_addrs() {
	ip -6 addr show dev "$1" scope global 2>/dev/null |
		sed -n 's/^ *inet6 \([^ ]*\) .*/\1/p'
}

internal_prefix() {
	local p
	if [ "$INTERNAL_PREFIX" != auto ]; then echo "${INTERNAL_PREFIX%/*}"; return; fi
	# Newer firmware already owns a random ULA /48. Share it.
	p=$(nvram get ipv6_ula_random); p="${p%%/*}"
	case "$p" in f[cd]*) ip6_groups "$p" >/dev/null && { echo "$p"; return; } ;; esac
	if [ ! -s "$BASE_DIR/ula" ]; then
		mkdir -p "$BASE_DIR"
		tr -dc 'a-f0-9' < /dev/urandom | head -c 10 |
			sed 's/^\(..\)\(....\)\(....\)$/fd\1:\2:\3::/' > "$BASE_DIR/ula"
	fi
	cat "$BASE_DIR/ula"
}

# ------------------------------------------------------------ capabilities --

IP6T=ip6tables
caps_probe() {
	[ -n "$CAP_DONE" ] && return
	CAP_PDD=0
	if [ -x "$PDD" ]; then
		[ -f "$RUN_DIR/pdd.ok" ] || { "$PDD" -version >/dev/null 2>&1 && : > "$RUN_DIR/pdd.ok"; }
		[ -f "$RUN_DIR/pdd.ok" ] && CAP_PDD=1
	fi
	CAP_DONE=1 CAP_NAT=0 CAP_NETMAP=0 CAP_MASQ=0 CAP_SKIPLOG=0
	ip6tables -w -t filter -S INPUT >/dev/null 2>&1 && IP6T="ip6tables -w"
	modprobe ip6table_nat 2>/dev/null
	$IP6T -t nat -S >/dev/null 2>&1 && CAP_NAT=1
	if [ "$CAP_NAT" = 1 ]; then
		$IP6T -t nat -F IP6MGR_PROBE 2>/dev/null
		$IP6T -t nat -X IP6MGR_PROBE 2>/dev/null
		$IP6T -t nat -N IP6MGR_PROBE 2>/dev/null
		$IP6T -t nat -A IP6MGR_PROBE -s fd00::/64 -j NETMAP --to fd01::/64 2>/dev/null && CAP_NETMAP=1
		$IP6T -t nat -A IP6MGR_PROBE -s fd00::/64 -j MASQUERADE 2>/dev/null && CAP_MASQ=1
		$IP6T -t nat -F IP6MGR_PROBE 2>/dev/null
		$IP6T -t nat -X IP6MGR_PROBE 2>/dev/null
	fi
	if [ "$SKIP_ACCEL" = 1 ]; then
		$IP6T -t mangle -N IP6MGR_PROBE 2>/dev/null
		$IP6T -t mangle -A IP6MGR_PROBE -j SKIPLOG 2>/dev/null && CAP_SKIPLOG=1
		$IP6T -t mangle -F IP6MGR_PROBE 2>/dev/null
		$IP6T -t mangle -X IP6MGR_PROBE 2>/dev/null
	fi
}

# ------------------------------------------------------- per-network state --

# subnet_alloc: give every network its place in the delegated prefix.
# Sets IDXDB, one "IFACE INDEX SIZE" per line, counted in /64s. A negative
# index means: -1 no room, -2 misaligned or out of range, -3 already taken.
subnet_alloc() {
	local pass iface max idx size
	IDXDB=""
	[ -n "$PD" ] || return 0
	max=$(subnet_max "$PDLEN")
	# Fixed places first, then single /64s, then blocks for delegation
	for pass in fixed single block; do
		for iface in $NETS; do
			net_get "$iface"
			[ "$N_MODE" != off ] || continue
			case "$N_UP" in masq|none) continue ;; esac
			size=1
			[ "$N_PD" = 0 ] || size=$((1 << (64 - N_PD)))
			if [ "$iface" = "$(lan_if)" ]; then
				[ "$pass" = fixed ] || continue
				idx=0
				[ "$size" -le $((max + 1)) ] || idx=-1
			elif [ "$N_SUB" != - ]; then
				[ "$pass" = fixed ] || continue
				idx="$N_SUB"
				if [ $((idx + size - 1)) -gt "$max" ] || [ $((idx % size)) != 0 ]; then idx=-2
				# Translation can share a /64, nothing else can
				elif [ "$N_UP/$size" != npt/1 ] && idx_taken "$idx" "$size"; then idx=-3
				fi
			elif [ "$size" = 1 ]; then
				[ "$pass" = single ] || continue
				# Counted down from the top: the firmware hands out
				# subnets from 0 up.
				idx=$((max + 1 - N_SLOT))
				while [ "$idx" -gt 0 ] && idx_taken "$idx" 1; do idx=$((idx - 1)); done
				[ "$idx" -gt 0 ] || idx=-1
			else
				[ "$pass" = block ] || continue
				idx=$((((max + 1) / size - 1) * size))
				while [ "$idx" -gt 0 ] && idx_taken "$idx" "$size"; do idx=$((idx - size)); done
				[ "$idx" -gt 0 ] || idx=-1
			fi
			IDXDB="$IDXDB$iface $idx $size
"
		done
	done
}

idx_taken() {
	local i x n
	while read -r i x n; do
		[ -n "$i" ] && [ "$x" -ge 0 ] || continue
		[ "$1" -lt $((x + n)) ] && [ "$x" -lt $(($1 + $2)) ] && return 0
	done <<-EOF
	$IDXDB
	EOF
	return 1
}

idx_get() {
	local i x n
	while read -r i x n; do
		[ "$i" = "$1" ] && { echo "$x"; return; }
	done <<-EOF
	$IDXDB
	EOF
	echo -1
}

# net_resolve IFACE. After net_get, sets:
#  R_UP   effective upstream: native npt masq none pending, or firmware
#         when the main LAN is best left as the firmware set it up
#  R_NET  the /64 advertised to clients ("" for main LAN native / pending)
#  R_EXT  the prefix seen on the internet (npt only)
#  R_LEN  length of the network's block: 64, or shorter with delegation
#  R_BLK  the block itself, equal to R_NET except on a native main LAN
#  R_PD   1 if ip6mgr-pdd serves this network
#  R_WHY  reason, if it differs from what was asked for
net_resolve() {
	local iface="$1" idx int lan=0 dev
	net_get "$iface" || return 1
	R_UP="$N_UP" R_NET="" R_EXT="" R_BLK="" R_WHY="" R_LEN=64 R_PD=0
	[ "$iface" = "$(lan_if)" ] && lan=1
	if [ "$N_MODE" = off ]; then R_UP=pending R_WHY="switched off"; return 0; fi
	idx=$(idx_get "$iface")

	if [ "$N_PD" != 0 ]; then
		if [ "$CAP_PDD" = 1 ]; then R_LEN="$N_PD" R_PD=1
		else R_WHY="$NAME-pdd is missing, nothing is delegated"; fi
	fi

	if [ "$R_UP" = auto ]; then
		if [ "$lan" = 1 ]; then R_UP=native
		elif [ -z "$PD" ]; then
			case "$SERVICE" in
				ipv6pt|flets) R_UP=masq ;;
				*) if [ "$PDLEN" -gt 64 ]; then R_UP=masq
				   else R_UP=pending R_WHY="waiting for a delegated prefix"; fi ;;
			esac
		elif [ "$idx" -ne -1 ]; then R_UP=native
		else R_UP=npt; fi
	fi

	if [ "$R_UP" = native ]; then
		if [ "$lan" = 1 ]; then
			# Passthrough is relayed, and SLAAC needs exactly a /64: in
			# both cases the firmware's own setup is the one that works.
			case "$SERVICE" in ipv6pt|flets) R_UP=firmware R_WHY="passthrough mode" ;; esac
			[ "$PDLEN" -gt 64 ] && R_UP=firmware R_WHY="prefix is longer than /64"
			[ "$R_PD" = 1 ] || return 0
			if [ -z "$PD" ] || [ "$idx" -lt 0 ]; then
				R_PD=0 R_WHY="${PD:+/$PDLEN }prefix has no room to delegate a /$R_LEN"
			else
				R_BLK=$(ip6_net64 "$PD" "$PDLEN" 0)
				dev=$(block_user "$R_BLK" "$R_LEN" "$iface")
				if [ -n "$dev" ]; then R_PD=0 R_WHY="delegated block would overlap $dev"
				elif ! if_has_net "$iface" "$R_BLK"; then
					R_PD=0 R_WHY="the main LAN is not using the first /64"
				fi
			fi
			[ "$R_PD" = 1 ] || R_BLK="" R_LEN=64
			return 0
		fi
		if [ -z "$PD" ]; then
			R_UP=pending R_WHY="waiting for a delegated prefix"
			return 0
		fi
		case "$idx" in
			-1) R_UP=pending R_WHY="/$PDLEN has no spare /$R_LEN for this network, use npt or masq" ;;
			-2) R_UP=pending R_WHY="subnet is outside the /$PDLEN, or not on a /$R_LEN boundary" ;;
			-3) R_UP=pending R_WHY="subnet is used by another network" ;;
			*)
				R_NET=$(ip6_net64 "$PD" "$PDLEN" "$idx")
				dev=$(block_user "$R_NET" "$R_LEN" "$iface")
				if [ -n "$dev" ]; then
					R_UP=pending R_NET="" R_WHY="subnet is used by $dev"
				fi ;;
		esac
		R_BLK="$R_NET"
		return 0
	fi
	[ "$R_UP" = pending ] && return 0

	if [ "$R_LEN" = 64 ]; then int=$((0x1000 + N_SLOT)); else int=$((0x2000 + N_SLOT * 256)); fi
	R_NET=$(ip6_net64 "$(internal_prefix)" 48 "$int")
	R_BLK="$R_NET"
	if [ "$R_UP" = npt ]; then
		if [ "$CAP_NETMAP" != 1 ]; then
			R_UP=masq R_WHY="ip6tables on this model has no NETMAP target"
		elif [ -z "$PD" ]; then
			R_UP=masq R_WHY="no delegated prefix to map to"
		elif [ "$idx" -lt -1 ]; then
			R_UP=masq R_WHY="subnet is taken, or does not fit the /$PDLEN"
		elif [ "$idx" -lt 0 ] && [ "$R_LEN" != 64 ]; then
			R_UP=masq R_WHY="/$PDLEN has no spare /$R_LEN to map to"
		else
			[ "$idx" -lt 0 ] && idx=0	# out of subnets: share the LAN's
			R_EXT=$(ip6_net64 "$PD" "$PDLEN" "$idx")
		fi
	fi
	if [ "$R_UP" = masq ] && [ "$CAP_MASQ" != 1 ]; then
		R_UP=none R_WHY="this firmware has no IPv6 NAT support"
	fi
	return 0
}

# block_user NET LEN [IFACE]: which other interface has an address in it?
block_user() {
	local dev a base
	base=$(ip6_net64 "$1" "$2" 0)
	ip -6 -o addr show scope global 2>/dev/null | sed 's/^[0-9]*: *\([^ ]*\) *inet6 \([^ ]*\) .*/\1 \2/' |
	while read -r dev a; do
		[ "$dev" != "${3:-}" ] || continue
		# Ours, but about to move: not a conflict
		[ "$(cat "$RUN_DIR/addr.$dev" 2>/dev/null)" != "$(net_of "$a")" ] || continue
		[ "$(ip6_net64 "$a" "$2" 0)" = "$base" ] && { echo "$dev"; break; }
	done
}

# net_sync_addr IFACE: put the router address on the bridge. Uses R_NET.
# Sets ADDR_CHANGED=1 if anything moved.
net_sync_addr() {
	local iface="$1" f="$RUN_DIR/addr.$1" old="" a have=0
	[ -d "/sys/class/net/$iface" ] || return 1
	[ -f "$f" ] && old=$(cat "$f")
	if [ -n "$old" ] && [ "$old" != "$R_NET" ]; then
		ip -6 addr del "${old}1/64" dev "$iface" 2>/dev/null
		rm -f "$f"
		ADDR_CHANGED=1
	fi
	[ -n "$R_NET" ] || return 0
	for a in $(if_addrs "$iface"); do
		[ "$(net_of "$a")" = "$R_NET" ] && have=1
	done
	if [ "$have" = 0 ]; then
		if [ "$(cat "/proc/sys/net/ipv6/conf/$iface/disable_ipv6" 2>/dev/null)" = 1 ]; then
			echo 0 > "/proc/sys/net/ipv6/conf/$iface/disable_ipv6"
		fi
		# nodad: dnsmasq binds to it straight away
		ip -6 addr add "${R_NET}1/64" dev "$iface" nodad || return 1
		echo "$R_NET" > "$f"
		ADDR_CHANGED=1
	fi
	return 0
}

# --------------------------------------------------------- dnsmasq configs --

# Networks created by Guest Network Pro have their own dnsmasq instance.
is_sdn_if() {
	[ "$1" = "$(lan_if)" ] && return 1
	nvram get subnet_rl | tr '<' '\n' | grep -q "^[0-9]*>$1>"
}

# postconf_net IFACE FILE
postconf_net() {
	local iface="$1" conf="$2" tag range lifetime="$RA_LIFETIME"
	local re; re=$(printf '%s' "$iface" | sed 's/[.]/\\./g')
	tag="$iface"; [ "$iface" = "$(lan_if)" ] && tag=lan
	local tre; tre=$(printf '%s' "$tag" | sed 's/[.]/\\./g')

	# Drop the firmware's RA/DHCPv6 setup for this network. Only IPv6
	# ranges contain a colon, so IPv4 DHCP is left alone.
	sed -i -e "/^ra-param=$re,/d" -e "/^dhcp-range=$tre,.*:/d" "$conf"

	[ "$R_UP" = pending ] && return 0

	sed -i "/^no-dhcp-interface=$re\$/d" "$conf"
	if ! grep -q "^interface=$re\$" "$conf"; then
		echo "interface=$iface" >> "$conf"
		if [ "$iface" != "$(lan_if)" ] && is_sdn_if "$iface"; then
			# "interface=" also opens loopback, which the main instance owns
			grep -q '^except-interface=lo$' "$conf" || echo "except-interface=lo" >> "$conf"
		fi
	fi
	# On a delegating network dnsmasq only answers DNS (and DHCP for IPv4)
	[ "$R_PD" = 1 ] && return 0

	if [ "$R_UP" = native ]; then
		# Follow whatever prefix the interface has, so that a prefix
		# change is picked up (and the old one deprecated) without a restart.
		case "$N_MODE" in
			slaac)     range="::,constructor:$iface,ra-only" ;;
			stateless) range="::,constructor:$iface,ra-stateless" ;;
			stateful)  range="::$DHCP6_START,::$DHCP6_END,constructor:$iface" ;;
			mixed)     range="::$DHCP6_START,::$DHCP6_END,constructor:$iface,slaac" ;;
		esac
	else
		# Translated networks advertise the internal prefix and nothing else.
		case "$N_MODE" in
			slaac)     range="$R_NET,ra-only" ;;
			stateless) range="$R_NET,ra-stateless" ;;
			stateful)  range="$R_NET$DHCP6_START,$R_NET$DHCP6_END" ;;
			mixed)     range="$R_NET$DHCP6_START,$R_NET$DHCP6_END,slaac" ;;
		esac
	fi
	# Not a default router if there is no way out
	[ "$R_UP" = none ] && lifetime=0

	grep -q '^enable-ra$' "$conf" || echo "enable-ra" >> "$conf"
	grep -q '^quiet-ra$' "$conf" || echo "quiet-ra" >> "$conf"
	echo "ra-param=$iface,$RA_INTERVAL,$lifetime" >> "$conf"
	echo "dhcp-range=$tag,$range,64,$LEASE_TIME" >> "$conf"
	grep -q "^dhcp-option=$tre,option6:23," "$conf" ||
		echo "dhcp-option=$tag,option6:23,[::]" >> "$conf"
}

# do_postconf main|sdn FILE
do_postconf() {
	local kind="$1" conf="$2" iface
	[ -f "$conf" ] || return 0
	[ "$ENABLED" = 1 ] || return 0
	wan_detect
	service_ok || return 0
	lock_take || return 0
	caps_probe
	subnet_alloc
	for iface in $NETS; do
		if is_sdn_if "$iface"; then
			[ "$kind" = sdn ] || continue
			grep -q "=$iface\(,.*\)\{0,1\}\$" "$conf" || continue
		else
			[ "$kind" = main ] || continue
		fi
		[ -d "/sys/class/net/$iface" ] || continue
		net_resolve "$iface" || continue
		[ "$R_UP" = firmware ] && continue
		# The address has to exist before dnsmasq starts
		net_sync_addr "$iface"
		postconf_net "$iface" "$conf"
		echo "$R_UP $R_NET $N_MODE $R_PD" > "$RUN_DIR/dns.$iface"
	done
	lock_drop
}

# ------------------------------------------------------ prefix delegation --

pdd_running() {
	local pid
	pid=$(cat "$RUN_DIR/pddpid.$1" 2>/dev/null)
	[ -n "$pid" ] && tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$NAME-pdd "
}

pdd_stop() {
	local n=0
	if pdd_running "$1"; then
		kill "$(cat "$RUN_DIR/pddpid.$1")" 2>/dev/null
		while pdd_running "$1" && [ "$n" -lt 5 ]; do sleep 1; n=$((n + 1)); done
	fi
	rm -f "$RUN_DIR/pddpid.$1" "$RUN_DIR/pddargs.$1"
}

# pdd_args IFACE: the command line this network needs. Uses R_*.
pdd_args() {
	local a dns="" life="$RA_LIFETIME"
	for a in $(if_addrs "$1"); do
		[ "$(net_of "$a")" = "$R_BLK" ] && { dns="${a%/*}"; break; }
	done
	[ "$R_UP" = none ] && life=0
	echo "-i $1 -p $R_BLK/$R_LEN -dns ${dns:-${R_BLK}1} -m $N_MODE -lease $LEASE_TIME" \
		"-ra $RA_INTERVAL -life $life -pool $DHCP6_START-$DHCP6_END -state $RUN_DIR/leases.$1"
}

# pdd_sync IFACE: start, restart or stop the daemon as needed
pdd_sync() {
	local args
	if [ "$R_PD" != 1 ] || [ "$R_UP" = pending ]; then
		[ ! -f "$RUN_DIR/pddpid.$1" ] || pdd_stop "$1"
		return 0
	fi
	args=$(pdd_args "$1")
	pdd_running "$1" && [ "$args" = "$(cat "$RUN_DIR/pddargs.$1" 2>/dev/null)" ] && return 0
	pdd_stop "$1"
	# shellcheck disable=SC2086
	"$PDD" $args </dev/null >/dev/null 2>"$RUN_DIR/pddlog.$1" &
	echo "$!" > "$RUN_DIR/pddpid.$1"
	echo "$args" > "$RUN_DIR/pddargs.$1"
	sleep 1
	pdd_running "$1" || log "$1: $(sed -n 1p "$RUN_DIR/pddlog.$1")"
}

# ---------------------------------------------------------------- firewall --

# restore6 FILE: load rules, retrying while the firmware holds the lock
restore6() {
	local i
	for i in 1 2 3; do
		ip6tables-restore --noflush < "$1" 2>"$RUN_DIR/restore.err" && return 0
		sleep "$i"
	done
	log "ip6tables-restore failed: $(sed -n 1p "$RUN_DIR/restore.err")"
	return 1
}

# ensure_top TABLE CHAIN OURS: jump to OURS must be the first rule of CHAIN
ensure_top() {
	local first
	first=$($IP6T -t "$1" -S "$2" 2>/dev/null | sed -n "/^-A $2 /{p;q;}")
	[ "$first" = "-A $2 -j $3" ] && return 0
	while $IP6T -t "$1" -D "$2" -j "$3" 2>/dev/null; do :; done
	$IP6T -t "$1" -I "$2" 1 -j "$3"
}

ensure_end() {
	$IP6T -t "$1" -C "$2" -j "$3" 2>/dev/null || $IP6T -t "$1" -A "$2" -j "$3"
}

chain_gone() {
	while $IP6T -t "$1" -D "$2" -j "$3" 2>/dev/null; do :; done
	$IP6T -t "$1" -F "$3" 2>/dev/null
	$IP6T -t "$1" -X "$3" 2>/dev/null
	return 0
}

fw_remove() {
	chain_gone nat PREROUTING IP6MGR_PRE
	chain_gone nat POSTROUTING IP6MGR_POST
	chain_gone filter INPUT IP6MGR_IN
	chain_gone filter FORWARD IP6MGR_GUARD
	chain_gone filter FORWARD IP6MGR_ALLOW
	chain_gone mangle FORWARD IP6MGR_ACCEL
}

routes_remove() {
	local p
	[ -f "$RUN_DIR/routes" ] || return 0
	while read -r p; do
		ip -6 route del unreachable "$p" metric 4096 2>/dev/null
	done < "$RUN_DIR/routes"
	rm -f "$RUN_DIR/routes"
}

fw_rules() {
	local iface nat="$RUN_DIR/nat.rules" fil="$RUN_DIR/filter.rules" man="$RUN_DIR/mangle.rules" t
	local est="-m state --state RELATED,ESTABLISHED"

	printf '*nat\n:IP6MGR_PRE - [0:0]\n:IP6MGR_POST - [0:0]\n' > "$nat"
	printf '*filter\n:IP6MGR_IN - [0:0]\n:IP6MGR_GUARD - [0:0]\n:IP6MGR_ALLOW - [0:0]\n' > "$fil"
	printf '*mangle\n:IP6MGR_ACCEL - [0:0]\n' > "$man"
	: > "$RUN_DIR/routes.new"

	for iface in $NETS; do
		[ -d "/sys/class/net/$iface" ] || continue
		net_resolve "$iface" || continue
		[ "$R_UP" = pending ] && continue

		# What is not delegated yet must not be bounced back to the ISP
		[ "$R_PD" = 1 ] && echo "$R_BLK/$R_LEN" >> "$RUN_DIR/routes.new"

		if [ -n "$WAN6" ]; then
			case "$R_UP" in
				npt)
					echo "-A IP6MGR_POST -s $R_BLK/$R_LEN -o $WAN6 -j NETMAP --to $R_EXT/$R_LEN" >> "$nat"
					if [ -z "$(block_user "$R_EXT" "$R_LEN")" ]; then
						# Same for unused addresses here
						echo "$R_EXT/$R_LEN" >> "$RUN_DIR/routes.new"
						[ "$N_IN" = 1 ] &&
							echo "-A IP6MGR_PRE -d $R_EXT/$R_LEN -i $WAN6 -j NETMAP --to $R_BLK/$R_LEN" >> "$nat"
					fi ;;
				masq)
					echo "-A IP6MGR_POST -s $R_BLK/$R_LEN -o $WAN6 -j MASQUERADE" >> "$nat" ;;
			esac
			case "$R_UP" in
				npt|masq)
					[ "$CAP_SKIPLOG" = 1 ] &&
						echo "-A IP6MGR_ACCEL -s $R_BLK/$R_LEN -o $WAN6 -j SKIPLOG" >> "$man" ;;
			esac
		fi

		# The firmware's own rules already cover the main LAN
		[ "$iface" = "$(lan_if)" ] && continue

		echo "-A IP6MGR_IN -i $iface -p udp -m udp --dport 547 -j ACCEPT" >> "$fil"
		echo "-A IP6MGR_IN -i $iface -p udp -m udp --dport 53 -j ACCEPT" >> "$fil"
		echo "-A IP6MGR_IN -i $iface -p tcp -m tcp --dport 53 -j ACCEPT" >> "$fil"
		for t in 128 133 135 136; do
			echo "-A IP6MGR_IN -i $iface -p ipv6-icmp -m icmp6 --icmpv6-type $t -j ACCEPT" >> "$fil"
		done
		if [ "$N_ISO" = 1 ]; then
			echo "-A IP6MGR_IN -i $iface -p ipv6-icmp -j RETURN" >> "$fil"
			echo "-A IP6MGR_IN -i $iface $est -j RETURN" >> "$fil"
			echo "-A IP6MGR_IN -i $iface -j DROP" >> "$fil"
			echo "-A IP6MGR_GUARD -i $iface $est -j RETURN" >> "$fil"
			echo "-A IP6MGR_GUARD -i $iface -o $iface -j RETURN" >> "$fil"
			if [ -n "$WAN6" ]; then
				echo "-A IP6MGR_GUARD -i $iface ! -o $WAN6 -j DROP" >> "$fil"
			else
				echo "-A IP6MGR_GUARD -i $iface -j DROP" >> "$fil"
			fi
		fi
		if [ -n "$WAN6" ]; then
			[ "$N_IN" = 1 ] ||
				echo "-A IP6MGR_GUARD -i $WAN6 -o $iface -m state --state NEW -j DROP" >> "$fil"
			[ "$R_UP" = none ] || {
				echo "-A IP6MGR_ALLOW -i $iface -o $WAN6 -j ACCEPT" >> "$fil"
				echo "-A IP6MGR_ALLOW -i $WAN6 -o $iface $est -j ACCEPT" >> "$fil"
			}
		fi
	done
	echo COMMIT >> "$nat"; echo COMMIT >> "$fil"; echo COMMIT >> "$man"
}

fw_apply() {
	local p old
	fw_rules
	# --noflush replaces only our own chains, and does so atomically
	restore6 "$RUN_DIR/filter.rules" || return 1
	ensure_top filter INPUT IP6MGR_IN
	ensure_top filter FORWARD IP6MGR_GUARD
	ensure_end filter FORWARD IP6MGR_ALLOW
	if [ "$CAP_NAT" = 1 ]; then
		restore6 "$RUN_DIR/nat.rules" || return 1
		ensure_top nat PREROUTING IP6MGR_PRE
		ensure_top nat POSTROUTING IP6MGR_POST
	fi
	if [ "$CAP_SKIPLOG" = 1 ]; then
		restore6 "$RUN_DIR/mangle.rules" && ensure_top mangle FORWARD IP6MGR_ACCEL
	else
		chain_gone mangle FORWARD IP6MGR_ACCEL
	fi
	if ! cmp -s "$RUN_DIR/routes.new" "$RUN_DIR/routes" 2>/dev/null; then
		routes_remove
		while read -r p; do
			ip -6 route add unreachable "$p" metric 4096 2>/dev/null
		done < "$RUN_DIR/routes.new"
	fi
	mv "$RUN_DIR/routes.new" "$RUN_DIR/routes"
	# Flows keep the translation they started with, so drop them if it changed
	old=$(cat "$RUN_DIR/nat.last" 2>/dev/null)
	if [ -n "$old" ] && [ "$old" != "$(cat "$RUN_DIR/nat.rules")" ]; then
		have conntrack && conntrack -f ipv6 -D >/dev/null 2>&1
	fi
	cp "$RUN_DIR/nat.rules" "$RUN_DIR/nat.last"
	return 0
}

# ----------------------------------------------------------------- actions --

# do_apply [restart]: bring everything in line with the configuration.
# dnsmasq is only restarted if it is out of date, or when asked to.
do_apply() {
	local iface restart="${1:-}" why
	[ "$ENABLED" = 1 ] || return 0
	wan_detect
	if ! service_ok; then
		log "IPv6 is disabled in the firmware (IPv6 page), nothing to do"
		return 0
	fi
	lock_take || return 1
	caps_probe
	subnet_alloc
	ADDR_CHANGED=0
	for iface in $NETS; do
		if [ ! -d "/sys/class/net/$iface" ]; then
			[ -f "$RUN_DIR/missing.$iface" ] || log "$iface does not exist (yet), skipped"
			: > "$RUN_DIR/missing.$iface"
			continue
		fi
		rm -f "$RUN_DIR/missing.$iface"
		net_resolve "$iface" || continue
		why=$(cat "$RUN_DIR/why.$iface" 2>/dev/null)
		if [ "$why" != "$R_UP $R_WHY" ]; then
			echo "$R_UP $R_WHY" > "$RUN_DIR/why.$iface"
			log "$iface: $N_MODE, upstream $R_UP${R_WHY:+ ($R_WHY)}"
		fi
		net_sync_addr "$iface" || log "$iface: could not set ${R_NET}1/64"
		if [ "$(cat "$RUN_DIR/dns.$iface" 2>/dev/null)" != "$R_UP $R_NET $N_MODE $R_PD" ]; then
			# Recorded here as well: a network without a dnsmasq instance
			# must not cause a restart every time.
			echo "$R_UP $R_NET $N_MODE $R_PD" > "$RUN_DIR/dns.$iface"
			restart=restart
		fi
	done
	# Networks that are no longer configured
	for why in "$RUN_DIR"/addr.* "$RUN_DIR"/pddpid.*; do
		[ -f "$why" ] || continue
		iface="${why##*/addr.}"; iface="${iface##*/pddpid.}"
		case " $NETS " in *" $iface "*) continue ;; esac
		net_forget "$iface"
		restart=restart
	done
	fw_apply
	for iface in $NETS; do
		[ -d "/sys/class/net/$iface" ] || continue
		net_resolve "$iface" && pdd_sync "$iface"
	done
	date +%s > "$RUN_DIR/applied"
	lock_drop
	if [ "$ADDR_CHANGED" = 1 ] || [ "$restart" = restart ]; then
		service restart_dnsmasq >/dev/null 2>&1
	fi
	return 0
}

net_forget() {
	pdd_stop "$1"
	[ -f "$RUN_DIR/addr.$1" ] && ip -6 addr del "$(cat "$RUN_DIR/addr.$1")1/64" dev "$1" 2>/dev/null
	rm -f "$RUN_DIR"/*."$1"
}

# Cheap once-a-minute check, silent and side-effect free when all is well.
do_check() {
	local iface a ok=1
	[ "$ENABLED" = 1 ] || return 0
	[ -d "$LOCK" ] && return 0
	wan_detect
	service_ok || return 0
	caps_probe
	subnet_alloc
	$IP6T -t filter -C FORWARD -j IP6MGR_GUARD 2>/dev/null || ok=0
	[ "$CAP_NAT" = 0 ] || $IP6T -t nat -C POSTROUTING -j IP6MGR_POST 2>/dev/null || ok=0
	a="$WAN6"
	for iface in $NETS; do
		[ -d "/sys/class/net/$iface" ] || continue
		net_resolve "$iface" || continue
		a="$a $iface/$R_UP/$R_BLK/$R_LEN/$R_EXT"
		if [ "$R_PD" = 1 ] && [ "$R_UP" != pending ]; then
			pdd_running "$iface" && [ "$(pdd_args "$iface")" = "$(cat "$RUN_DIR/pddargs.$iface" 2>/dev/null)" ] || ok=0
		fi
		[ -z "$R_NET" ] || if_has_net "$iface" "$R_NET" || ok=0
	done
	[ "$a" = "$(cat "$RUN_DIR/finger" 2>/dev/null)" ] || ok=0
	[ "$ok" = 1 ] && return 0
	do_apply && echo "$a" > "$RUN_DIR/finger"
}

if_has_net() {
	local a
	for a in $(if_addrs "$1"); do [ "$(net_of "$a")" = "$2" ] && return 0; done
	return 1
}

do_stop() {
	local f iface
	lock_take || return 1
	caps_probe
	fw_remove
	routes_remove
	for f in "$RUN_DIR"/pddpid.*; do
		[ -f "$f" ] && pdd_stop "${f##*/pddpid.}"
	done
	for f in "$RUN_DIR"/addr.*; do
		[ -f "$f" ] || continue
		iface="${f##*/addr.}"
		ip -6 addr del "$(cat "$f")1/64" dev "$iface" 2>/dev/null
	done
	rm -f "$RUN_DIR"/addr.* "$RUN_DIR"/dns.* "$RUN_DIR"/why.* "$RUN_DIR"/missing.* \
		"$RUN_DIR"/finger "$RUN_DIR"/nat.last "$RUN_DIR"/*.rules "$RUN_DIR"/applied
	lock_drop
}

# The switch, for the page and the command line. Expects a loaded config.
do_enable() {
	if [ "$(nvram get jffs2_on)" = 0 ]; then
		echo "the JFFS partition is off, see Administration > System" >&2
		return 1
	fi
	conf_ensure
	conf_flag ENABLED 1; ENABLED=1
	if [ "$(nvram get jffs2_scripts)" != 1 ]; then
		nvram set jffs2_scripts=1
		nvram commit
		log "custom scripts have been enabled (jffs2_scripts=1)"
	fi
	hooks_install
	cru a "$NAME" "* * * * * $SELF check"
	do_apply restart
}

do_disable() {
	[ -f "$CONF" ] && conf_flag ENABLED 0
	ENABLED=0
	cru d "$NAME" 2>/dev/null
	# As an addon, the page still needs its hooks
	[ "$BUILTIN" = 1 ] && hooks_remove
	do_stop
	service restart_dnsmasq >/dev/null 2>&1
	return 0
}

# Off, and back to the configuration of a fresh install
do_reset() {
	do_disable
	rm -f "$CONF"
	ENABLED=0 INTERNAL_PREFIX=auto RA_INTERVAL=10 RA_LIFETIME=600 LEASE_TIME=3600
	DHCP6_START=1000 DHCP6_END=1fff SKIP_ACCEL=0
	conf_write "net $(lan_if) mixed native slot=0"
	conf_load
}

# do_set KEY=VALUE...: change global settings
do_set() {
	local kv bak="$RUN_DIR/conf.bak" key
	[ $# -gt 0 ] || die "usage: set KEY=VALUE ... (see: $CMD settings)"
	conf_ensure
	cp "$CONF" "$bak"
	for kv in "$@"; do
		key="${kv%%=*}"
		case "$kv" in
			ENABLED=*) die "use enable or disable" ;;
			*[!A-Za-z0-9_:/=]*) die "bad value: $kv" ;;
			*=*) ;;
			*) die "usage: set KEY=VALUE ..." ;;
		esac
		case "$key" in ''|*[!A-Z0-9_]*) die "unknown setting $key" ;; esac
		if grep -q "^$key=" "$CONF"; then sed -i "s|^$key=.*|$kv|" "$CONF"
		else echo "$kv" >> "$CONF"; fi
	done
	if ! ( conf_load ); then cat "$bak" > "$CONF"; die "nothing was changed"; fi
	conf_load
	do_apply restart
}

do_settings() {
	local k v
	conf_load
	for k in INTERNAL_PREFIX RA_INTERVAL RA_LIFETIME LEASE_TIME DHCP6_START DHCP6_END SKIP_ACCEL; do
		eval "v=\$$k"
		echo "$k=$v"
	done
}

conf_flag() {
	if grep -q "^$1=" "$CONF"; then sed -i "s/^$1=.*/$1=$2/" "$CONF"
	else echo "$1=$2" >> "$CONF"; fi
}

# ----------------------------------------------------------- install hooks --

hook_line() {
	local bg=" &"
	# postconf hooks have to finish before dnsmasq is started
	case "$1" in *.postconf) bg="" ;; esac
	echo "[ -x $SELF ] && $SELF hook $1 \"\$@\"$bg # $NAME"
}

hooks_remove() {
	local h f
	for h in $HOOKS; do
		f="$SCRIPTS_DIR/$h"
		[ -f "$f" ] || continue
		sed -i "/# $NAME\$/d" "$f"
		# Remove the file only if nothing but the shebang is left
		grep -qv '^#!\|^[[:space:]]*$' "$f" || rm -f "$f"
	done
}

hooks_install() {
	local h f tmp="$RUN_DIR/hook.tmp"
	mkdir -p "$SCRIPTS_DIR" "$RUN_DIR"
	hooks_remove
	for h in $HOOKS; do
		[ "$BUILTIN/$h" = 1/service-event ] && continue	# rc calls us itself
		f="$SCRIPTS_DIR/$h"
		[ -s "$f" ] || echo '#!/bin/sh' > "$f"
		# Goes right below the shebang: existing scripts may end in "exit"
		if sed -n 1p "$f" | grep -q '^#!'; then
			{ sed -n 1p "$f"; hook_line "$h"; sed 1d "$f"; } > "$tmp"
		else
			{ echo '#!/bin/sh'; hook_line "$h"; cat "$f"; } > "$tmp"
		fi
		cat "$tmp" > "$f"
		chmod 755 "$f"
	done
	rm -f "$tmp"
}

# conf_write NETLINES: write the current settings and these networks
conf_write() {
	cat > "$CONF" <<-EOF
	# $NAME configuration. Apply changes with: $SELF restart
	ENABLED=$ENABLED

	# Prefix used inside translated (npt/masq) networks: auto, or your own /48
	INTERNAL_PREFIX=$INTERNAL_PREFIX

	# Router advertisements: seconds between them, and router lifetime
	RA_INTERVAL=$RA_INTERVAL
	RA_LIFETIME=$RA_LIFETIME

	# DHCPv6 lease / SLAAC address lifetime (seconds) and DHCPv6 pool (hex)
	LEASE_TIME=$LEASE_TIME
	DHCP6_START=$DHCP6_START
	DHCP6_END=$DHCP6_END

	# 1 = keep translated flows off the Broadcom flow accelerator
	SKIP_ACCEL=$SKIP_ACCEL

	# net INTERFACE MODE UPSTREAM slot=N [isolate=0|1] [inbound=0|1] [pd=56..63] [subnet=HEX]
	$1
	EOF
}

# ------------------------------------------------------------------ web UI --

web_supported() { nvram get rc_support | grep -q am_addons && [ -f "$HELPER" ]; }

# One addon at a time may edit the menu
web_lock() { have flock && { exec 9>/tmp/addonwebui.lock; flock -x 9; }; return 0; }
web_unlock() { exec 9>&-; }

menu_remount() {
	umount "$WWW/require/modules/menuTree.js" 2>/dev/null
	mount -o bind "$MENU_TMP" "$WWW/require/modules/menuTree.js"
}

web_mount() {
	local page
	[ "$BUILTIN" = 1 ] && { web_status; return 0; }
	web_supported || return 1
	[ -f "$BASE_DIR/$NAME.asp" ] || return 1
	page=$(cat "$RUN_DIR/webpage" 2>/dev/null)
	if [ -n "$page" ] && cmp -s "$BASE_DIR/$NAME.asp" "$WWW/user/$page" &&
		grep -q "\"$page\"" "$WWW/require/modules/menuTree.js"; then
		web_status
		return 0
	fi
	web_lock
	if [ -n "$page" ]; then
		cp "$BASE_DIR/$NAME.asp" "$WWW/user/$page"
		am_webui_page="$page"
	else
		# shellcheck disable=SC1090
		. "$HELPER"
		am_get_webui_page "$BASE_DIR/$NAME.asp"
	fi
	if [ "$am_webui_page" = none ]; then
		web_unlock
		log "no free page in the web UI"
		return 1
	fi
	cp "$BASE_DIR/$NAME.asp" "$WWW/user/$am_webui_page"
	echo "$am_webui_page" > "$RUN_DIR/webpage"
	mkdir -p "$WEB_DIR"
	[ -f "$MENU_TMP" ] || cp "$WWW/require/modules/menuTree.js" "$MENU_TMP"
	sed -i '/tabName: "IPv6 Manager"/d' "$MENU_TMP"
	page='Advanced_IPv6_Content.asp'
	grep -q "url: \"$page\", tabName:" "$MENU_TMP" || page='Tools_OtherSettings.asp'
	sed -i "/url: \"$page\", tabName:/a {url: \"$am_webui_page\", tabName: \"IPv6 Manager\"}," "$MENU_TMP"
	menu_remount
	web_unlock
	web_status
}

web_unmount() {
	local page
	page=$(cat "$RUN_DIR/webpage" 2>/dev/null)
	[ -n "$page" ] || return 0
	web_lock
	rm -f "$WWW/user/$page" "$RUN_DIR/webpage"
	rm -rf "$WEB_DIR"
	if [ -f "$MENU_TMP" ]; then
		sed -i '/tabName: "IPv6 Manager"/d' "$MENU_TMP"
		menu_remount
	fi
	web_unlock
}

# js TEXT: a JSON string. "<" would be run as a template by the web server.
js() { printf '"%s"' "$(printf '%s' "$1" | tr -d '\000-\037' | sed 's/[\\"<>]//g')"; }

# web_status: write what the page shows
web_status() {
	local iface sep="" d out="$RUN_DIR/status.json"
	if [ "$BUILTIN" = 1 ]; then mkdir -p "$WEB_DIR"; fi
	[ -d "$WEB_DIR" ] || return 0
	wan_detect; caps_probe; subnet_alloc
	{
		printf '{"version":%s,"time":%s,"enabled":%s,"builtin":%s,' "$(js "$VERSION")" "$(date +%s)" "$ENABLED" "$BUILTIN"
		printf '"service":%s,"wan":%s,"pd":%s,"pdlen":%s,' "$(js "$SERVICE")" "$(js "$WAN6")" "$(js "$PD")" "$PDLEN"
		printf '"internal":%s,"lan":%s,"fw":%s,' "$(js "$(internal_prefix)")" "$(js "$(lan_if)")" "$(js "$(nvram get ipv6_fw_enable)")"
		printf '"caps":{"netmap":%s,"masq":%s,"pdd":%s},' "$CAP_NETMAP" "$CAP_MASQ" "$CAP_PDD"
		printf '"result":%s,' "$(cat "$RUN_DIR/result.json" 2>/dev/null || echo null)"
		printf '"settings":{"INTERNAL_PREFIX":%s,"RA_INTERVAL":%s,"RA_LIFETIME":%s,"LEASE_TIME":%s,' \
			"$(js "$INTERNAL_PREFIX")" "$RA_INTERVAL" "$RA_LIFETIME" "$LEASE_TIME"
		printf '"DHCP6_START":%s,"DHCP6_END":%s,"SKIP_ACCEL":%s},' \
			"$(js "$DHCP6_START")" "$(js "$DHCP6_END")" "$SKIP_ACCEL"
		printf '"ifaces":['
		for d in /sys/class/net/*; do
			iface="${d##*/}"
			[ -d "$d/bridge" ] || continue
			printf '%s{"if":%s,"v4":%s,"sdn":%s}' "$sep" "$(js "$iface")" \
				"$(js "$(ip -4 addr show dev "$iface" 2>/dev/null | sed -n 's/^ *inet \([^ ]*\) .*/\1/p' | sed -n 1p)")" \
				"$(is_sdn_if "$iface" && echo 1 || echo 0)"
			sep=,
		done
		printf '],"nets":['
		sep=""
		for iface in $NETS; do
			net_resolve "$iface" || continue
			[ -d "/sys/class/net/$iface" ] || { R_UP=missing R_PD=0 R_BLK="" R_EXT="" R_WHY="interface does not exist"; }
			printf '%s{"if":%s,"mode":"%s","up":"%s","slot":%s,"isolate":%s,"inbound":%s,"pd":%s,"subnet":"%s",' \
				"$sep" "$(js "$iface")" "$N_MODE" "$N_UP" "$N_SLOT" "$N_ISO" "$N_IN" "$N_PD" \
				"$([ "$N_SUB" = - ] || printf '%x' "$N_SUB")"
			d="$R_BLK"
			[ -n "$d" ] || [ "$R_UP" != native ] || [ -z "$PD" ] || d=$(ip6_net64 "$PD" "$PDLEN" 0)
			printf '"r_up":"%s","r_len":%s,"inside":%s,"outside":%s,"why":%s,"pdd":%s,"leases":%s}' \
				"$R_UP" "$R_LEN" "$(js "$d")" "$(js "$R_EXT")" "$(js "$R_WHY")" "$R_PD" \
				"$([ "$R_PD" = 1 ] && cat "$RUN_DIR/leases.$iface" 2>/dev/null || echo null)"
			sep=,
		done
		printf ']}\n'
	} > "$out"
	mv "$out" "$WEB_DIR/status.json"
}

# web_result REQUEST ERROR [FILE]: FILE is a report to show, line by line
web_result() {
	local line sep=""
	{
		printf '{"req":"%s","error":%s,"report":[' "$1" "$(js "$2")"
		[ -n "${3:-}" ] && while IFS= read -r line; do
			printf '%s%s' "$sep" "$(js "$line")"
			sep=,
		done < "$3"
		printf ']}\n'
	} > "$RUN_DIR/result.json"
	web_status
}

# web_apply: take over what the page has stored in custom_settings.txt.
# The value is "REQUEST;KEY=value;...;net,IFACE,MODE,UPSTREAM,slot=N,...", or
# "REQUEST;ACTION=refresh|restart|doctor|reset|uninstall".
# It is checked by the same parser as the file before anything changes.
web_apply() {
	local val req err nets new="$RUN_DIR/web.conf"
	val=$(sed -n "s/^${NAME}_cfg //p" "$SETTINGS" 2>/dev/null | sed -n 1p)
	[ -n "$val" ] || { web_status; return 0; }
	sed -i "/^${NAME}_cfg /d" "$SETTINGS"
	req="${val%%;*}"
	is_uint "$req" || return 0
	case "$val" in
		*[!A-Za-z0-9_.:/=,\;-]*) web_result "$req" "unexpected characters in the request"; return 1 ;;
	esac
	case "${val#*;}" in
		ACTION=refresh) web_result "$req" ""; return 0 ;;
		ACTION=restart)
			if [ "$ENABLED" = 1 ]; then do_apply restart; web_result "$req" ""
			else web_result "$req" "IPv6 Manager is switched off"; fi
			return 0 ;;
		ACTION=doctor)
			# In a subshell: it changes settings to probe for everything
			( do_doctor ) > "$RUN_DIR/report" 2>&1
			web_result "$req" "" "$RUN_DIR/report"
			return 0 ;;
		ACTION=reset) do_reset; web_result "$req" ""; return 0 ;;
		ACTION=uninstall)
			if [ "$BUILTIN" = 1 ]; then web_result "$req" "it is part of the firmware"
			else do_uninstall >/dev/null; fi
			return 0 ;;
		ACTION=*) web_result "$req" "unknown action"; return 1 ;;
	esac
	printf '%s\n' "${val#*;}" | tr ';' '\n' | tr ',' ' ' > "$new"
	if ! err=$( (CONF="$new"; conf_load) 2>&1 >/dev/null); then
		web_result "$req" "$(printf '%s' "$err" | sed 's/.* line [0-9]*: //')"
		return 1
	fi
	nets=$(grep '^net ' "$new")
	err="$CONF"; CONF="$new"; conf_load; CONF="$err"
	rm -f "$new"
	mkdir -p "$BASE_DIR"
	conf_write "$nets"
	CAP_DONE="" err=""
	if [ "$ENABLED" = 1 ]; then
		do_enable 2>"$RUN_DIR/err" || { ENABLED=0; err=$(sed -n 1p "$RUN_DIR/err"); }
	else
		do_disable
	fi
	web_result "$req" "$err"
}

# ----------------------------------------------------- install and commands --

do_install() {
	local src f
	[ "$(nvram get jffs2_on)" = 0 ] && die "enable the JFFS partition first (Administration > System)"
	have ip6tables || die "this firmware has no ip6tables"
	have dnsmasq || die "this firmware has no dnsmasq"
	mkdir -p "$BASE_DIR" "$RUN_DIR"
	if [ "$BUILTIN" = 1 ]; then
		# Left over from the addon version
		rm -f "$BASE_DIR/$NAME.sh" "$BASE_DIR/$NAME.asp" "$BASE_DIR/$NAME-pdd"
		conf_load
		do_enable || exit 1
		web_status
		echo "$NAME $VERSION is on. Web page: Advanced Settings > IPv6 > IPv6 Manager"
		return 0
	fi
	src=$(readlink -f "$0")
	if [ "$src" != "$(readlink -f "$SELF" 2>/dev/null)" ]; then
		cp "$src" "$SELF" || die "could not copy to $SELF"
	fi
	chmod 755 "$SELF"
	for f in "$NAME.asp" "$NAME-pdd" "bin/$NAME-pdd"; do
		f="${src%/*}/$f"
		[ -f "$f" ] && [ "$f" != "$BASE_DIR/${f##*/}" ] || continue
		# A running program cannot be overwritten in place
		cp "$f" "$BASE_DIR/${f##*/}.new" && mv "$BASE_DIR/${f##*/}.new" "$BASE_DIR/${f##*/}"
	done
	[ -f "$PDD" ] && chmod 755 "$PDD"
	rm -f "$RUN_DIR/pdd.ok"
	[ -f "$CONF" ] || conf_write "net $(lan_if) mixed native slot=0"
	conf_load
	do_enable || exit 1
	echo "$NAME $VERSION installed. Configuration: $CONF"
	if web_mount; then echo "Web page: Advanced Settings > IPv6 > IPv6 Manager"
	else echo "This firmware has no addon support in its web UI, use the command line."; fi
	echo "Try: $CMD doctor"
}

do_uninstall() {
	cru d "$NAME" 2>/dev/null
	hooks_remove
	web_unmount
	do_stop
	service restart_dnsmasq >/dev/null 2>&1
	cp "$CONF" "/tmp/$NAME.conf.bak" 2>/dev/null
	rm -rf "$BASE_DIR" "$RUN_DIR"
	echo "$NAME removed. Your configuration was saved to /tmp/$NAME.conf.bak"
}

do_add() {
	local iface="$1" mode="${2:-mixed}" up="${3:-auto}" slot=1 bak="$RUN_DIR/conf.bak"
	is_iface "$iface" || die "usage: add INTERFACE [MODE] [UPSTREAM] [option=value ...]"
	[ -d "/sys/class/net/$iface" ] || die "interface $iface does not exist, see: $CMD ifaces"
	shift; [ $# -gt 0 ] && shift; [ $# -gt 0 ] && shift
	mkdir -p "$RUN_DIR"
	conf_ensure
	conf_load
	cp "$CONF" "$bak"
	if [ "$iface" = "$(lan_if)" ]; then slot=0
	else while case "$SLOTS" in *" $slot "*) true ;; *) false ;; esac; do slot=$((slot + 1)); done; fi
	if net_get "$iface"; then
		slot="$N_SLOT"
		grep -v "^[[:space:]]*net[[:space:]][[:space:]]*${iface}[[:space:]]" "$bak" > "$CONF"
	fi
	echo "net $iface $mode $up slot=$slot${*:+ $*}" >> "$CONF"
	# conf_load exits on errors, so validate in a subshell first
	if ! ( conf_load ); then cat "$bak" > "$CONF"; die "not added"; fi
	conf_load
	do_apply restart
}

do_del() {
	local iface="$1"
	is_iface "$iface" || die "usage: del INTERFACE"
	conf_ensure
	conf_load
	net_get "$iface" || die "$iface is not configured"
	grep -v "^[[:space:]]*net[[:space:]][[:space:]]*${iface}[[:space:]]" "$CONF" > "$RUN_DIR/conf.new"
	cat "$RUN_DIR/conf.new" > "$CONF"; rm -f "$RUN_DIR/conf.new"
	net_forget "$iface"
	conf_load
	do_apply restart
}

do_ifaces() {
	local d i kind
	for d in /sys/class/net/*; do
		i="${d##*/}"
		[ -d "$d/bridge" ] || continue
		kind="bridge"
		[ "$i" = "$(lan_if)" ] && kind="main LAN"
		is_sdn_if "$i" && kind="guest network / VLAN"
		printf '%-16s %-22s %s\n' "$i" "$kind" \
			"$(ip -4 addr show dev "$i" 2>/dev/null | sed -n 's/^ *inet \([^ ]*\) .*/\1/p' | tr '\n' ' ')"
	done
}

do_status() {
	local iface
	conf_load; wan_detect; caps_probe; subnet_alloc
	echo "$NAME $VERSION - $([ "$ENABLED" = 1 ] && echo enabled || echo disabled)"
	echo "IPv6 service : ${SERVICE:-unknown}"
	echo "WAN          : ${WAN6:-no IPv6 default route}"
	if [ -n "$PD" ]; then echo "Prefix       : $PD/$PDLEN"; else echo "Prefix       : none"; fi
	echo
	printf '%-10s %-10s %-8s %-28s %s\n' INTERFACE MODE UPSTREAM INSIDE OUTSIDE
	for iface in $NETS; do
		net_resolve "$iface" || continue
		[ -d "/sys/class/net/$iface" ] || { R_UP=missing R_NET="" R_EXT="" R_WHY="interface does not exist"; }
		if [ -n "$R_BLK" ] && [ "$R_LEN" != 64 ]; then R_NET="$R_BLK/$R_LEN"
		elif [ "$iface" = "$(lan_if)" ] && [ "$R_UP" = native ]; then R_NET="(firmware)"; fi
		case "$R_UP" in
			native) R_EXT="same" ;;
			masq) R_EXT="router address" ;;
			npt) R_EXT="$R_EXT/$R_LEN" ;;
			*) R_EXT="-" ;;
		esac
		printf '%-10s %-10s %-8s %-28s %s\n' "$iface" "$N_MODE" "$R_UP" "${R_NET:--}" "$R_EXT"
		[ -n "$R_WHY" ] && echo "           note: $R_WHY"
		[ "$R_PD" = 1 ] && ip -6 route show dev "$iface" 2>/dev/null |
			sed -n 's/^\([^ ]*\) via \([^ ]*\) .*metric 512.*/           delegated: \1 to \2/p'
	done
	return 0
}

do_doctor() {
	local iface bad=0 h
	conf_load; wan_detect; SKIP_ACCEL=1; caps_probe
	yn() { [ "$2" = 1 ] && printf '  [ok] %s\n' "$1" || { printf '  [--] %s\n' "$1"; [ -n "$3" ] && echo "       $3"; }; }
	echo "Model $(nvram get productid), firmware $(nvram get buildno).$(nvram get extendno), kernel $(uname -r)"
	echo "Capabilities:"
	yn "IPv6 NAT table" "$CAP_NAT" "npt and masq are unavailable, use native"
	yn "NETMAP target (npt)" "$CAP_NETMAP" "npt falls back to masq"
	yn "MASQUERADE target (masq)" "$CAP_MASQ"
	yn "SKIPLOG target (SKIP_ACCEL=1)" "$CAP_SKIPLOG"
	yn "Prefix delegation server (pd=)" "$CAP_PDD" "copy $NAME-pdd next to the script and install again"
	web_supported && h=1 || h=0
	yn "Web page support" $h
	echo "Checks:"
	service_ok && h=1 || { h=0; bad=1; }
	yn "IPv6 enabled in the firmware (${SERVICE:-none})" $h "enable it on the IPv6 page"
	[ -n "$WAN6" ] && h=1 || { h=0; bad=1; }
	yn "IPv6 default route" $h "the ISP connection has no IPv6 yet"
	[ -n "$PD" ] && h=1 || h=0
	yn "Prefix for the LAN side" $h "only masq can work without one"
	[ "$(nvram get jffs2_scripts)" = 1 ] && h=1 || { h=0; bad=1; }
	yn "Custom scripts enabled" $h "switching $NAME on does this"
	[ "$ENABLED" = 1 ] || echo "  [--] $NAME is switched off, run: $CMD enable"
	for iface in $HOOKS; do
		[ "$ENABLED" = 1 ] && [ "$BUILTIN/$iface" != 1/service-event ] || continue
		grep -q "# $NAME\$" "$SCRIPTS_DIR/$iface" 2>/dev/null && h=1 || { h=0; bad=1; }
		yn "Hook $iface" $h "run: $CMD enable"
	done
	[ "$(nvram get ipv6_fw_enable)" = 1 ] && h=1 || h=0
	yn "Firmware IPv6 firewall" $h "it is off, so your main LAN accepts connections from the internet"
	return $bad
}

usage() {
	cat <<-EOF
	$NAME $VERSION - IPv6 for every LAN and VLAN on Asuswrt-Merlin

	  enable | disable       the switch, also: start | stop
	  restart                apply everything again
	  reset                  switch off and go back to the default settings
	  settings               show the global settings
	  set KEY=VALUE ...      change them
	  install | uninstall    set up or remove the addon
	  status                 what each network is getting
	  doctor                 what this router supports, and what is wrong
	  ifaces                 list the bridges you can add
	  add IFACE [MODE] [UPSTREAM] [isolate=0|1] [inbound=0|1] [pd=56..63] [subnet=HEX]
	  del IFACE

	MODE      mixed (default) | slaac | stateless | stateful | off
	UPSTREAM  auto (default) | native | npt | masq | none
	pd        delegate prefixes to downstream routers from a block of this size
	subnet    which part of the ISP's prefix to use, instead of a free one
	EOF
}

# -------------------------------------------------------------------- main --

main() {
	local cmd="${1:-help}"
	[ $# -gt 0 ] && shift
	mkdir -p "$RUN_DIR"
	case "$cmd" in
		install) do_install ;;
		uninstall) do_uninstall ;;
		enable|start|restart) conf_load; do_enable || exit 1; web_mount ;;
		disable|stop) conf_load; do_disable; web_status ;;
		reset) conf_load; do_reset; web_status ;;
		set) do_set "$@"; web_status ;;
		settings) do_settings ;;
		web) conf_load; web_apply ;;	# started by rc for the page
		apply) conf_load; do_apply ;;
		check) conf_load; do_check; web_status ;;
		status) do_status ;;
		doctor) do_doctor ;;
		ifaces) do_ifaces ;;
		add) do_add "$@"; web_status ;;
		del) do_del "$@"; web_status ;;
		hook)
			local hook="$1"; shift
			# Every service the firmware restarts ends up here
			[ "$hook" != service-event ] || [ "$2" = "$NAME" ] || exit 0
			conf_load
			case "$hook" in
				dnsmasq.postconf) do_postconf main "$1" ;;
				dnsmasq-sdn.postconf) do_postconf sdn "$1" ;;
				services-start)
					[ "$ENABLED" = 1 ] && cru a "$NAME" "* * * * * $SELF check"
					web_mount
					do_apply; web_status ;;
				service-event) web_apply ;;
				firewall-start|nat-start) do_apply ;;
				wan-event) [ "$2" = connected ] && { sleep 5; do_apply; } ;;
			esac ;;
		version) echo "$VERSION" ;;
		help|-h|--help) usage ;;
		*) usage; exit 1 ;;
	esac
}

# The unit tests load this file for its functions only.
[ "${IP6MGR_LIB:-0}" = 1 ] || main "$@"
