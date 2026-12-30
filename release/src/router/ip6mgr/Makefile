# ip6mgr is off until it is switched on in the web UI (www/Advanced_IPv6Manager.asp)
# or with "ip6mgr enable". See README.md, also for rebuilding bin/ip6mgr-pdd.

all:

install:
	install -d $(INSTALLDIR)/usr/sbin
	install -d $(INSTALLDIR)/usr/share/ip6mgr
	install -m 0755 ip6mgr.sh $(INSTALLDIR)/usr/share/ip6mgr/ip6mgr.sh
	install -m 0755 bin/ip6mgr-pdd $(INSTALLDIR)/usr/share/ip6mgr/ip6mgr-pdd
	ln -sf ../share/ip6mgr/ip6mgr.sh $(INSTALLDIR)/usr/sbin/ip6mgr

clean:

.PHONY: all install clean
