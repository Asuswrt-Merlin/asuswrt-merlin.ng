# ip6mgr is inactive until "ip6mgr install" is run on the router, which copies
# it to /jffs/addons/ip6mgr. See README.md, also for rebuilding bin/ip6mgr-pdd.

all:

install:
	install -d $(INSTALLDIR)/usr/sbin
	install -d $(INSTALLDIR)/usr/share/ip6mgr
	install -m 0755 ip6mgr.sh $(INSTALLDIR)/usr/share/ip6mgr/ip6mgr.sh
	install -m 0644 ip6mgr.asp $(INSTALLDIR)/usr/share/ip6mgr/ip6mgr.asp
	install -m 0755 bin/ip6mgr-pdd $(INSTALLDIR)/usr/share/ip6mgr/ip6mgr-pdd
	ln -sf ../share/ip6mgr/ip6mgr.sh $(INSTALLDIR)/usr/sbin/ip6mgr

clean:

.PHONY: all install clean
