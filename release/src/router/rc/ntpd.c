/*
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License as
 * published by the Free Software Foundation; either version 2 of
 * the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 59 Temple Place, Suite 330, Boston,
 * MA 02111-1307 USA
 *
 *
 * Copyright 2019 Eric Sauvageau.
 *
 */

#include <string.h>
#include <rc.h>
#include <bcmnvram.h>
#include <shutils.h>
#ifdef RTCONFIG_CHRONY
#include <sys/stat.h>
#include <pwd.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <poll.h>
#include <stdarg.h>
#include <syslog.h>
#endif

#define NTPD_PIDFILE "/var/run/ntpd.pid"

static time_t bf_time = 0;

#ifdef RTCONFIG_CHRONY
/*
 * chrony with NTS (RFC 8915) as the time client.
 *
 * chronyd replaces only the BusyBox ntpd process. The first-sync work stays in
 * ntpd_synced_main(): chrony_sync waits for chronyd to synchronise to an
 * NTS-authenticated source, then runs /sbin/ntpd_synced step exactly as
 * BusyBox ntpd's -S hook does today, so every ntp_ready consumer is unchanged.
 *
 * nvram:
 *   ntp_nts           1 = use chrony with NTS (default), 0 = BusyBox ntpd as before
 *   ntp_nts_servers   space-separated NTS servers (empty = built-in list)
 *   ntp_nts_fallback  seconds of WAN uptime to wait for NTS before the clock is set from
 *                     plain NTP (ntp_server0/1, Cloudflare anycast by default) and kept so
 *                     while NTS is unavailable (0 = never: NTS only)
 *
 * If chronyd does not start, BusyBox ntpd sets the clock from plain NTP but never serves
 * the LAN; with ntp_nts_fallback=0 nothing is started.
 *
 * NTS servers are given by host name: NTS-KE checks the name in the server's certificate,
 * and public NTS servers' certificates name a host, not an address.
 */
#define CHRONYD			"/usr/sbin/chronyd"
#define CHRONYC			"/usr/bin/chronyc"
#define CHRONY_CONF		"/etc/chrony.conf"
#define CHRONY_PIDFILE		"/var/run/chronyd.pid"
#define CHRONY_RUNDIR		"/var/run/chrony"	/* chronyc socket (--chronyrundir) */
#define CHRONY_JFFSDIR		"/jffs/.sys/chrony"	/* drift and NTS cookies */
#define CHRONY_TMPDIR		"/var/lib/chrony"	/* when JFFS is not available */
#define CHRONY_SYNC		"/sbin/chrony_sync"

/* three anycast networks; plain NTP when ntp_server0/1 are empty, and on an IPv6-only WAN */
#define CHRONY_DEF_SERVERS	"time.cloudflare.com any.time.nl nts.meta.com"
#define CHRONY_BOOT_NTP		"162.159.200.1 162.159.200.123"
#define CHRONY_BOOT_NTP6	"2606:4700:f1::1 2606:4700:f1::123"

/* seconds: checks every TICK until the first sync (every TICK_SLOW after TICK_FOR), every
   WATCH afterwards; plain NTP after LOST_AFTER without NTS once synced, then every
   PLAIN_EVERY (PLAIN_RETRY after a failure); cookies saved every DUMP_PERIOD */
#define CHRONY_TICK		2
#define CHRONY_TICK_SLOW	10
#define CHRONY_TICK_FOR		300
#define CHRONY_WATCH		60
#define CHRONY_LOST_AFTER	3600
#define CHRONY_PLAIN_EVERY	3600
#define CHRONY_PLAIN_RETRY	600
#define CHRONY_DUMP_PERIOD	86400

/* state in /var/run (cleared at boot) */
#define CHRONY_WINDOW		"/var/run/chrony_window"	/* NTS window left, per WAN kind */
#define CHRONY_PLAIN		"/var/run/chrony_plain"		/* plain NTP set the clock: when */
#define CHRONY_DENIED		"/var/run/chrony_denied"	/* LAN refused: rules owed */
#define CHRONY_RESET		"/var/run/chrony_reset"		/* reset sources still owed */
#define CHRONY_SOURCES		"/var/run/chrony_sources"	/* chronyc output, read at once */
#define CHRONY_SYNC_LOCK	"/var/run/chrony_sync.lock"	/* one chrony_sync at a time */
#define CHRONY_RESTARTED	"/var/run/chrony_restarted"	/* last restart asked for */

static int chrony_mkdir(const char *path)
{
	eval("mkdir", "-p", (char *)path);
	/* chronyd disables its command socket in a directory with any access bits for others */
	chmod(path, 0750);
	return d_exists(path);
}

static int chrony_enabled(void)
{
	return nvram_get_int("ntp_nts");
}

/* The running chronyd started by the firmware, from its pidfile: 0 if none. The process
   name is checked, so a stale pidfile never leads to another process (or an Entware or
   add-on chronyd, which uses its own pidfile) being signalled. */
static pid_t chrony_pid(void)
{
	char buf[32], comm[32];
	FILE *fp;
	pid_t pid = 0;

	if ((fp = fopen(CHRONY_PIDFILE, "r")) != NULL) {
		if (fgets(buf, sizeof(buf), fp) != NULL)
			pid = strtoul(buf, NULL, 10);
		fclose(fp);
	}
	if (pid <= 1)
		return 0;
	snprintf(buf, sizeof(buf), "/proc/%d/comm", pid);
	if (f_read_string(buf, comm, sizeof(comm)) <= 0 || strncmp(comm, "chronyd", 7) != 0)
		return 0;
	return pid;
}

/* For the watchdog: the firmware's chronyd is running (its daily restart_ntpd is only for
   BusyBox ntpd, including the fallback when chronyd could not start) */
int chrony_running(void)
{
	return chrony_pid() != 0;
}

static void write_chrony_conf(void)
{
	FILE *fp;
	struct passwd *pw;
	char word[256], *next, *servers;
	char lan_class[32];
	const char *datadir;
	int count = 0;

	chrony_mkdir(CHRONY_RUNDIR);
	if (chrony_mkdir(CHRONY_JFFSDIR))
		datadir = CHRONY_JFFSDIR;
	else {
		datadir = CHRONY_TMPDIR;
		chrony_mkdir(CHRONY_TMPDIR);
	}

	if ((fp = fopen(CHRONY_CONF, "w")) == NULL)
		return;

	servers = nvram_safe_get("ntp_nts_servers");
	if (!*servers)
		servers = CHRONY_DEF_SERVERS;

	/* maxunreach (chrony 4.8+): drop a source about 9 polls after its last reply, so a
	   server that stops answering cannot hold the clock without updates.
	   maxntsretry 10: after failed key exchanges chrony retries at doubling intervals; the
	   default cap is 2^19 s (6 days). 2^10 s (17 min) brings NTS back soon after an outage
	   ends, without a restart. */
	foreach(word, servers, next) {
		fprintf(fp, "server %s iburst nts minpoll 6 maxpoll 8 maxunreach 1 "
			    "maxntsretry 10\n", word);
		count++;
	}

	fprintf(fp,
		/* only NTS-authenticated sources may set the clock */
		"authselectmode require\n"
		"minsources %d\n"
		"ntstrustedcerts /etc/ssl/certs/ca-certificates.crt\n"
		"nosystemcert\n"		/* trust only the firmware's CA bundle */
		/* no RTC: the clock reads 2024-01-01 + uptime until the first sync */
		"nocerttimecheck 1\n"
		/* saved cookies let most reboots skip NTS-KE and its certificate check */
		"ntsdumpdir %s\n"
		"driftfile %s/drift interval 86400\n"
		"makestep 1.0 3\n"
		"ntsrefresh 86400\n"
		"maxupdateskew 100\n"
		"maxdrift 100\n"
		"logchange 0.5\n"		/* clock changes over 0.5 s go to syslog */
		/* no local reference before the first NTS sync */
		"local stratum 5 activate 0.5\n"
		"cmdport 0\n"			/* chronyc over the local socket only */
		"pidfile " CHRONY_PIDFILE "\n",
		count >= 3 ? 2 : 1, datadir, datadir);

	/* chronyd looks up its user by name even when it stays root, and create_passwd()
	   names uid 0 after http_username: there is no "root" entry in /etc/passwd */
	if ((pw = getpwuid(0)) != NULL)
		fprintf(fp, "user %s\n", pw->pw_name);

	if (nvram_get_int("ntpd_enable")) {
		/* NTP server on the LAN interface, for the LAN subnet (IPv4: chronyd runs -4) */
		ip2class(nvram_safe_get("lan_ipaddr"), nvram_safe_get("lan_netmask"), lan_class);
		fprintf(fp, "allow %s\n", lan_class);
		fprintf(fp, "binddevice %s\n", nvram_safe_get("lan_ifname"));
		fprintf(fp, "ratelimit interval 2 burst 16 leak 1\n"
			    "clientloglimit 524288\n");
	}

	append_custom_config("chrony.conf", fp);
	fclose(fp);
	use_custom_config("chrony.conf", CHRONY_CONF);
	run_postconf("chrony", CHRONY_CONF);
}

/* rc and init hold the vendor nvram library's netlink sockets, and _eval() passes every
   open descriptor on. A process that runs for the whole uptime must not keep inherited
   copies: on these routers they trap the sockets' labels and other programs' nvram calls
   then hang (seen with the closed Broadcom/ASUS nvram library on long-running add-ons).
   So chrony_sync starts with nothing open but /dev/null on stdin, stdout and stderr
   (a library rc loads opens one socket before main(): chrony_drop_inherited ends it).
   As in _eval(), signal handlers are reset and init's blocked signals unblocked, so
   stop_ntpd's SIGTERM ends it. chronyd needs nothing of this: it closes every inherited
   descriptor when it daemonizes. */
static void chrony_spawn_sync(void)
{
	sigset_t set;
	pid_t pid;
	int fd, sig;

	if ((pid = fork()) != 0) {
		if (pid < 0)
			logmessage("ntpd", "chrony_sync not started: ntp_ready will not be set");
		return;
	}
	setsid();
	for (sig = 1; sig < _NSIG; sig++)
		signal(sig, SIG_DFL);
	sigemptyset(&set);
	sigprocmask(SIG_SETMASK, &set, NULL);
	for (fd = 3; fd < 1024; fd++)
		close(fd);
	if ((fd = open("/dev/null", O_RDWR)) >= 0) {
		dup2(fd, STDIN_FILENO);
		dup2(fd, STDOUT_FILENO);
		dup2(fd, STDERR_FILENO);
		if (fd > STDERR_FILENO)
			close(fd);
	}
	execl(CHRONY_SYNC, "chrony_sync", NULL);
	logmessage("ntpd", "chrony_sync not started: ntp_ready will not be set");
	_exit(127);
}

static int start_chrony(void)
{
	/* IPv4 only; an IPv6-only WAN is kept by plain NTP (chrony_sync) */
	char *chronyd_argv[] = { CHRONYD, "-4", "-f", CHRONY_CONF, NULL };
	int ret;

	if (!f_exists(CHRONYD))
		return -1;
	write_chrony_conf();
	/* a new chronyd starts with the rules of chrony.conf and no samples */
	unlink(CHRONY_DENIED);
	unlink(CHRONY_PLAIN);
	unlink(CHRONY_RESET);
	if (!chrony_pid())
		unlink(CHRONY_PIDFILE);		/* its pid may belong to another process now */

	/* returns once chronyd runs in the background (it writes its pidfile before that) */
	ret = _eval(chronyd_argv, NULL, 0, NULL);
	if (ret == 0) {
		logmessage("ntpd", "Started chronyd (NTS)");
		chrony_spawn_sync();
	}

	return ret;
}

/* chrony_sync touches no nvram itself. The closed nvram library keeps a netlink socket
   labelled with the caller's PID; a call can hang (a known firmware bug), and a socket that
   outlives its process makes another program's nvram calls hang once that PID comes round
   again. So every nvram read and notify_rc runs in a short-lived child that is killed after
   5 s (its socket goes with it), chrony_sync works from the last values it got, and it runs
   programs with its own runner instead of _eval() (which reads nvram in the caller). */
struct chrony_nv {
	int ntp_ready, fallback, wan4, wan6only, loglevel;
	char s0[256], s1[256], tz[64];
};
static struct chrony_nv nvs;
static int nv_valid, nv_hung_logged;
static pid_t synced_pid;	/* ntpd_synced, run in the background */
static int cs_notify_logged, cs_restart_logged;
static long cs_notify_tried = -100000;
static void chrony_log(const char *fmt, ...);

/* An IPv6-only WAN: the IPv4 WAN never connects, but IPv6 reaches the internet: a global
   address on the WAN interface, or a route to the IPv6 internet (a WAN with only a
   link-local address, as with prefix delegation alone). chronyd runs IPv4 only (-4), so
   there the plain path uses Cloudflare's IPv6 anycast. Dual-stack WANs keep chronyd and
   IPv4. In the nvram child only. */
static int chrony_wan6_only_nv(void)
{
#ifdef RTCONFIG_IPV6
	return is_routing_enabled() && !is_wan_connect(wan_primary_ifunit()) && ipv6_enabled() &&
	       (getifaddr(get_wan6face(), AF_INET6, 0) != NULL || ipv6_gateway_address() != NULL);
#else
	return 0;
#endif
}

/* Router test (RT-BE86U): a library rc loads opens the nvram netlink socket before main()
   runs, labelled with this PID, so chrony_sync held it for its whole uptime. Every
   descriptor it was born with above stderr becomes /dev/null: the socket is gone, and its
   number stays taken, so no descriptor of ours lands where the library thinks its socket is.
   The nvram children close them all before their nvram work, as before. */
static void chrony_drop_inherited(void)
{
	int fd, nul = open("/dev/null", O_RDWR);

	for (fd = 3; fd < 1024; fd++) {
		if (fd == nul || fcntl(fd, F_GETFD) == -1)
			continue;
		if (nul < 0 || dup2(nul, fd) != fd)
			close(fd);
		else
			fcntl(fd, F_SETFD, FD_CLOEXEC);
	}
	if (nul >= 0)
		close(nul);
}

/* A child for nvram work: dies with chrony_sync, holds none of its descriptors */
static void chrony_child_init(int keep)
{
	int fd;

	prctl(PR_SET_PDEATHSIG, SIGKILL);
	if (getppid() == 1)		/* chrony_sync already ended */
		_exit(1);
	for (fd = 3; fd < 1024; fd++)
		if (fd != keep)
			close(fd);
}

/* Waits up to secs for pid; kills it after that. Exit status, or -1 if it was killed. */
static int chrony_wait(pid_t pid, int secs)
{
	int st, t;

	for (t = 0; t < secs * 100; t++) {
		if (waitpid(pid, &st, WNOHANG) == pid)
			return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
		usleep(10000);
	}
	kill(pid, SIGKILL);
	waitpid(pid, &st, 0);
	return -1;
}

/* Reads everything chrony_sync needs from nvram in a child. 0 when nvs is fresh; otherwise
   nvs keeps the last values (logged once per hang). */
static int chrony_nv_refresh(void)
{
	struct chrony_nv v;
	int p[2], n = -1, st, ws;
	pid_t pid;

	if (pipe(p) != 0)
		return -1;
	if ((pid = fork()) == 0) {
		chrony_child_init(p[1]);
		memset(&v, 0, sizeof(v));
		v.ntp_ready = nvram_match("ntp_ready", "1");
		v.fallback = nvram_get_int("ntp_nts_fallback");
		v.wan4 = !is_routing_enabled() || is_wan_connect(wan_primary_ifunit());
		v.wan6only = chrony_wan6_only_nv();
		v.loglevel = nvram_get_int("message_loglevel");
		strlcpy(v.s0, nvram_safe_get("ntp_server0"), sizeof(v.s0));
		strlcpy(v.s1, nvram_safe_get("ntp_server1"), sizeof(v.s1));
		strlcpy(v.tz, nvram_safe_get("time_zone_x"), sizeof(v.tz));
		_exit(write(p[1], &v, sizeof(v)) == (ssize_t)sizeof(v) ? 0 : 1);
	}
	close(p[1]);
	if (pid > 0) {
		struct pollfd pf = { .fd = p[0], .events = POLLIN };

		if (poll(&pf, 1, 5000) == 1)
			n = read(p[0], &v, sizeof(v));
		if (n == (int)sizeof(v)) {	/* its nvram work is done: it is exiting */
			if (waitpid(pid, &ws, 0) != pid || !WIFEXITED(ws))
				st = -1;
			else
				st = WEXITSTATUS(ws);
		} else
			st = chrony_wait(pid, 0);	/* killed: its socket goes with it */
		if (n == (int)sizeof(v) && st == 0) {
			if (strcmp(v.tz, nvs.tz) && *v.tz) {
				setenv("TZ", v.tz, 1);
				tzset();
			}
			nvs = v;
			nv_valid = 1;
			if (nv_hung_logged) {
				nv_hung_logged = 0;
				chrony_log("nvram answers again");
			}
		}
	}
	close(p[0]);
	if (nv_valid && pid > 0 && n != (int)sizeof(v) && !nv_hung_logged++)
		chrony_log("nvram is not answering (a known firmware bug): working from the last "
			   "values read");
	return n == (int)sizeof(v) ? 0 : -1;
}

/* notify_rc goes through nvram too: in a child. notify_rc itself waits up to 15 s for rc
   to take the event, so the child gets 20 s. 0 when the event was posted. */
static int chrony_notify(const char *event)
{
	pid_t pid;

	if ((pid = fork()) == 0) {
		chrony_child_init(-1);
		_exit(notify_rc(event) == 0 ? 0 : 1);	/* 1: rc was busy, the event was skipped */
	}
	return pid > 0 ? chrony_wait(pid, 20) : -1;
}

/* syslog as logmessage() does it, without its nvram read (level from the last snapshot) */
static void chrony_log(const char *fmt, ...)
{
	va_list ap;
	char buf[512];
	int level = !nv_valid ? LOG_NOTICE : nvs.loglevel > 7 ? 7 : nvs.loglevel;

	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	openlog("ntpd", 0, 0);
	syslog(level, "%s", buf);
	closelog();
}

/* Runs a program: stdin /dev/null, stdout to out (or /dev/null), stderr /dev/null, nothing
   else inherited, default signals. Waits up to secs (then kills it) and returns its exit
   status, -1 if killed or not started. With bg, does not wait: the pid is stored in *bg. */
static int chrony_run(char *const argv[], const char *out, int secs, pid_t *bg)
{
	sigset_t set;
	pid_t pid;
	int fd, sig;

	if ((pid = fork()) == 0) {
		for (sig = 1; sig < _NSIG; sig++)
			signal(sig, SIG_DFL);
		sigemptyset(&set);
		sigprocmask(SIG_SETMASK, &set, NULL);
		for (fd = 3; fd < 1024; fd++)
			close(fd);
		if ((fd = open("/dev/null", O_RDWR)) >= 0) {
			dup2(fd, 0);
			dup2(fd, 2);
			if (!out)
				dup2(fd, 1);
			if (fd > 2)
				close(fd);
		}
		if (out && (fd = open(out, O_WRONLY | O_CREAT | O_TRUNC, 0600)) >= 0) {
			dup2(fd, 1);
			if (fd > 2)
				close(fd);
		}
		execvp(argv[0], argv);
		_exit(127);
	}
	if (pid < 0)
		return -1;
	if (bg) {
		*bg = pid;
		return 0;
	}
	return chrony_wait(pid, secs);
}

static int chrony_wan4_up(void)
{
	return nvs.wan4;
}

static int chrony_wan6_only(void)
{
	return nvs.wan6only;
}

/* One plain NTP step from ntp_server0/1 (Cloudflare anycast by default, by address: the
   nearest site answers and no DNS is needed), or from Cloudflare's IPv6 anycast on an
   IPv6-only WAN (ntp_server0/1 are not used there). Used only while NTS is unavailable.
   BusyBox ends it with its own alarm: 10 s without an answer, about 60 s at most. It
   exits 0 also when the clock was within 1 s and needed no step. */
static int plain_ntp_step(void)
{
	char *ntp_argv[] = { "/usr/sbin/ntp", "-n", "-q", NULL, NULL, NULL, NULL, NULL };
	char s0[256], s1[256];
	int i = 3;

	strlcpy(s0, nvs.s0, sizeof(s0));
	strlcpy(s1, nvs.s1, sizeof(s1));
	if (chrony_wan6_only())
		sscanf(CHRONY_BOOT_NTP6, "%255s %255s", s0, s1);
	else if (!*s0 && !*s1)
		sscanf(CHRONY_BOOT_NTP, "%255s %255s", s0, s1);
	if (*s0) {
		ntp_argv[i++] = "-p";
		ntp_argv[i++] = s0;
	}
	if (*s1) {
		ntp_argv[i++] = "-p";
		ntp_argv[i++] = s1;
	}

	return chrony_run(ntp_argv, NULL, 15, NULL);
}

/* chronyd has a selected source now (authselectmode require: only NTS sources can be
   selected). Not "chronyc waitsync": once synchronised, chronyd keeps its last reference
   and reports synchronised until the root distance passes the local distance (days),
   even with every source unreachable. The selection mark goes when the selected source
   stops answering (maxunreach 1: about 9 polls after its last reply). */
static long plain_mem, sync_started;	/* last plain step (in memory), chrony_sync start */

static void chrony_plain_mark(long t)
{
	char buf[32];

	plain_mem = t;
	snprintf(buf, sizeof(buf), "%ld", t);
	f_write_string(CHRONY_PLAIN, buf, 0, 0);
}

static long nts_lastrx = -1;	/* seconds since the selected source's last sample */

static int nts_synced(void)
{
	char *src_argv[] = { CHRONYC, "-c", "-n", "sources", NULL };
	char line[256], *p;
	FILE *fp;
	int sel = 0, i;

	nts_lastrx = -1;
	if (chrony_run(src_argv, CHRONY_SOURCES, 10, NULL) == 0 &&
	    (fp = fopen(CHRONY_SOURCES, "r")) != NULL) {
		while (!sel && fgets(line, sizeof(line), fp) != NULL)
			sel = strncmp(line, "^,*,", 4) == 0;
		fclose(fp);
		/* fields: mode,state,address,stratum,poll,reach,LastRx (seconds, in -c mode),.. */
		for (p = line, i = 0; sel && p && i < 6; i++)
			if ((p = strchr(p, ',')) != NULL)
				p++;
		if (sel && p && *p >= '0' && *p <= '9')
			nts_lastrx = strtol(p, NULL, 10);
	}
	unlink(CHRONY_SOURCES);
	return sel;
}

/* When plain NTP last set the clock (uptime), from the flag file; it survives a respawn of
   chrony_sync. If the file cannot be read: the time kept in memory, or this chrony_sync's
   start (the step was before it). Never "now", which would never be passed. */
static long chrony_plain_end(long now)
{
	char buf[32];
	long t = 0;

	if (f_read_string(CHRONY_PLAIN, buf, sizeof(buf)) > 0)
		t = atol(buf);
	if (t <= 0 || t > now)
		t = plain_mem > 0 ? plain_mem : sync_started;
	return t;
}

/* The IPv4 WAN came back while NTS is lost: have chronyd look up its server names again
   (online: the names that failed to resolve during the outage; refresh: all of them, for
   an anycast address that changed). It does not shorten a key-exchange retry already
   scheduled; maxntsretry 10 bounds that at about 17 minutes. */
static void chrony_nudge(void)
{
	char *online_argv[] = { CHRONYC, "online", NULL };
	char *refresh_argv[] = { CHRONYC, "refresh", NULL };

	chrony_run(online_argv, NULL, 10, NULL);
	chrony_run(refresh_argv, NULL, 10, NULL);
}

/* Only NTS-backed time is served to the LAN. Until chronyd first synchronises to NTS it
   answers "not synchronised" (activate 0.5 keeps its local reference off). Before plain
   NTP touches the clock the LAN is refused (deny all), and once chronyd is synchronised to
   NTS again the access lines of chrony.conf (with chrony.conf.add and postconf) are applied
   again in their order, so the server is back exactly as configured. An access rule works
   whatever reference chronyd holds; "local off" does not stop it serving a stale one.
   Lines in files pulled in by include or confdir are not applied again (fails closed).
   Done whether or not ntpd_enable is on: chrony.conf.add may allow clients too.
   Returns 0 when done. */
static int chrony_lan(int on)
{
	char *deny_argv[] = { CHRONYC, "deny", "all", NULL };
	char *argv[8], line[2048 + 1], *p;	/* chronyd's longest line */
	FILE *fp;
	int n, ret, whole = 1, len;

	/* refused first in both cases: replayed on top of "deny all", the rules give exactly
	   what chronyd made of chrony.conf at start */
	if ((ret = chrony_run(deny_argv, NULL, 10, NULL)) != 0 || !on)
		return ret;
	if ((fp = fopen(CHRONY_CONF, "r")) == NULL)
		return -1;
	while (fgets(line, sizeof(line), fp) != NULL) {
		len = strlen(line);
		n = whole;
		whole = (len > 0 && line[len - 1] == '\n') || feof(fp);
		if (!n || !whole) {	/* a line longer than the buffer: none of it is replayed */
			ret = -1;
			continue;
		}
		/* as chronyd reads it: leading blanks skipped, directive in any case */
		for (n = 1, p = strtok(line, " \t\r\n\v\f"); p && n < 7; p = strtok(NULL, " \t\r\n\v\f"))
			argv[n++] = p;
		argv[n] = NULL;
		if (n < 2)
			continue;
		if (!strcasecmp(argv[1], "allow"))
			argv[1] = "allow";
		else if (!strcasecmp(argv[1], "deny"))
			argv[1] = "deny";
		else
			continue;
		argv[0] = CHRONYC;
		ret |= chrony_run(argv, NULL, 10, NULL);
	}
	fclose(fp);
	/* a replay that failed part way may have let some clients in: refused again */
	if (ret != 0)
		chrony_run(deny_argv, NULL, 10, NULL);
	return ret;
}

/* chronyd steps the clock only on its first updates (makestep 1.0 3) and slews it
   afterwards (about 1 s per 12 s). After plain NTP has stepped the clock under it, a
   wrong answer would take that long to undo once NTS is back: give chronyd its steps again. */
/* After a plain step chronyd's earlier samples are wrong by the step, and it does not
   notice jumps under about 12 s: without them its next samples are taken in full (and
   stepped from 1 s up, makestep being given again). Until then a chronyd that was
   synchronised before answers from its local reference (stratum 5) with the stepped
   clock: the LAN stays refused. If the reset fails it is owed, and done before the LAN
   is served again. */
static int chrony_reset_sources(void)
{
	char *reset_argv[] = { CHRONYC, "reset", "sources", NULL };

	if (chrony_run(reset_argv, NULL, 10, NULL) != 0) {
		f_write_string(CHRONY_RESET, "1", 0, 0);
		return -1;
	}
	unlink(CHRONY_RESET);
	return 0;
}

static void chrony_makestep(void)
{
	char *step_argv[] = { CHRONYC, "makestep", "1.0", "3", NULL };

	chrony_run(step_argv, NULL, 10, NULL);
}

static void chrony_dump(void)
{
	char *dump_argv[] = { CHRONYC, "dump", NULL };

	chrony_run(dump_argv, NULL, 30, NULL);
}

/* A WAN that plain NTP can use: IPv4, or an IPv6-only WAN. Outside router mode there is
   no WAN: the uplink is the LAN. */
static int chrony_wan_up(void)
{
	return chrony_wan4_up() || chrony_wan6_only();
}

/* The NTS window counts only WAN-up time: it pauses while the WAN is down, so neither a
   slow nor a flapping WAN can use it up or keep restarting it. Until the first sync,
   refresh_ntpc() runs stop_ntpd + start_ntpd on every DHCPv6 bind (bound6) and WAN up
   (wan_up), so chrony_sync is restarted too: the seconds left are kept in a file in
   /var/run (cleared at boot) so restarts cannot postpone the fallback. Each kind of WAN
   has its own count (4 = IPv4 up, 6 = IPv6 only): when IPv4 comes up after a time on IPv6
   alone, NTS (IPv4) still has its full window, and a dual-stack WAN whose IPv4 drops now
   and then does not start IPv4's count over.
   *seen is this process's uptime at its last count (0 = none yet). */
static long chrony_window_left(int fallback, int kind, long *seen)
{
	static int seen_kind;
	FILE *fp;
	long left[2] = { -1, -1 }, now = uptime();
	int k = kind == 6;

	if ((fp = fopen(CHRONY_WINDOW, "r")) != NULL) {
		if (fscanf(fp, "%ld %ld", &left[0], &left[1]) != 2)
			left[0] = left[1] = -1;
		fclose(fp);
	}
	if (left[0] < 0 || left[0] > fallback)
		left[0] = fallback;
	if (left[1] < 0 || left[1] > fallback)
		left[1] = fallback;
	if (seen_kind != kind)
		*seen = 0;	/* the other kind's time is not this one's */
	if (*seen > 0 && now > *seen)
		/* a stall longer than one check (a suspended process) counts as one check */
		left[k] -= now - *seen < CHRONY_TICK_SLOW + 15 ? now - *seen
							     : CHRONY_TICK_SLOW + 15;
	if (left[k] < 0)
		left[k] = 0;
	*seen = now;
	seen_kind = kind;
	if ((fp = fopen(CHRONY_WINDOW, "w")) != NULL) {
		fprintf(fp, "%ld %ld\n", left[0], left[1]);
		fclose(fp);
	}
	return left[k];		/* 0 when the window is over */
}

/* chronyd itself is gone (killed, crashed): ask for a restart of the time service, which
   stops this chrony_sync too and starts both again. At most every 10 minutes, so a chronyd
   that keeps dying does not loop. */
static int chrony_gone(void)
{
	char buf[32];
	long now = uptime(), last = 0;

	if (chrony_pid())
		return 0;
	if (f_read_string(CHRONY_RESTARTED, buf, sizeof(buf)) > 0)
		last = atol(buf);
	if (last > 0 && now - last < 600)
		return 0;
	/* stays and asks again (at most once a minute) until rc has taken the restart: once
	   it ends, only the daily restart would bring chronyd back */
	if (now - cs_notify_tried < 60)
		return 0;
	cs_notify_tried = now;
	/* stamped and logged first: restart_ntpd ends this process as soon as rc takes it */
	snprintf(buf, sizeof(buf), "%ld", now);
	f_write_string(CHRONY_RESTARTED, buf, 0, 0);
	if (!cs_restart_logged++)
		chrony_log("chronyd is not running: restarting the time service");
	if (chrony_notify("restart_ntpd") != 0) {
		unlink(CHRONY_RESTARTED);
		if (!cs_notify_logged++)
			chrony_log("the time service could not be restarted yet (rc busy or not "
				   "answering): retrying every minute");
		return 0;
	}
	return 1;
}

static void chrony_first_sync(void)
{
	char *synced_argv[] = { "/sbin/ntpd_synced", "step", NULL };

	unlink(CHRONY_WINDOW);
	chrony_run(synced_argv, NULL, 0, &synced_pid);
}

/* chrony_sync's state: it runs as a process of its own */
static struct {
	int fallback, fb_refused, seen_nts, failed_logged, plain_logged, keep_failed_logged;
	int gate_logged, fb_gate_logged, back_logged, reset_logged;
	long next_plain, next_replay;
} cs;

/* Until the first sync, once the NTS window is over: the clock from plain NTP. WireGuard,
   IPsec, schedules and internet_ready() all wait on ntp_ready. 1 when the clock was set. */
static int chrony_fallback_step(void)
{
	/* chronyd has never synchronised and serves nothing, but it could select NTS while
	   the step runs: refused until NTS (recorded first: a deny that reports failure may
	   still have taken effect). No step while it cannot be refused, unless chronyd is
	   gone and serves nothing. */
	if (!cs.fb_refused) {
		f_write_string(CHRONY_DENIED, "1", 0, 0);
		if (chrony_lan(0) == 0)
			cs.fb_refused = 1;
		else if (chrony_pid()) {
			if (!cs.fb_gate_logged++)
				chrony_log("NTS not synchronised after %d s, but the LAN could "
					   "not be refused: no plain NTP step", cs.fallback);
			return 0;
		}
	}
	if (plain_ntp_step() != 0) {
		if (!cs.failed_logged++)
			chrony_log("NTS not synchronised after %d s and plain NTP failed "
				   "too: retrying", cs.fallback);
		return 0;
	}
	chrony_log("NTS not synchronised after %d s with the WAN up: clock set from "
		   "unauthenticated NTP%s; the LAN gets no time until NTS", cs.fallback,
		   chrony_wan6_only() ? " over IPv6 (no IPv4 WAN)" : "");
	chrony_plain_mark(uptime());
	chrony_reset_sources();
	chrony_makestep();	/* chronyd may have used a step already */
	cs.next_plain = uptime() + CHRONY_PLAIN_EVERY;
	return 1;
}

/* NTS synchronised: after plain NTP kept the clock, the LAN is served again as configured */
static void chrony_nts_back(long now)
{
	if (!f_exists(CHRONY_PLAIN) && !f_exists(CHRONY_DENIED))
		return;
	if (now < cs.next_replay)
		return;
	if (f_exists(CHRONY_RESET)) {	/* samples from before the step may remain */
		if (chrony_reset_sources() == 0) {
			chrony_plain_mark(now);	/* samples from after this reset are needed */
			chrony_makestep();
			cs.reset_logged = 0;
			/* chronyd needs a few minutes to select NTS again: no plain step meanwhile */
			if (cs.next_plain < now + CHRONY_PLAIN_RETRY)
				cs.next_plain = now + CHRONY_PLAIN_RETRY;
		} else {
			cs.next_replay = now + CHRONY_PLAIN_RETRY;
			if (!cs.reset_logged++)
				chrony_log("NTS synchronised, but chronyd's earlier samples could "
					   "not be dropped: retrying; the LAN gets no time meanwhile");
		}
		return;
	}
	/* NTS may have been selected while a plain step ran. chronyd's samples were dropped
	   after the step (reset sources); served again only once the selected source also
	   has a sample from after it (15 s margin: chronyd does not notice jumps under about
	   12 s, so a sample from before could look up to that much newer) */
	if (f_exists(CHRONY_PLAIN) &&
	    (nts_lastrx < 0 || now - nts_lastrx <= chrony_plain_end(now) + 15))
		return;
	if (chrony_lan(1) != 0) {	/* LAN refused again; tried again in 10 minutes */
		cs.next_replay = now + CHRONY_PLAIN_RETRY;
		if (!cs.back_logged++)
			chrony_log("NTS synchronised, but the LAN access rules could not be "
				   "applied again: retrying");
		return;
	}
	cs.next_replay = 0;
	cs.back_logged = 0;
	unlink(CHRONY_PLAIN);
	unlink(CHRONY_DENIED);
	chrony_log("NTS synchronised: the clock is authenticated");
}

/* NTS unavailable: one plain NTP check of the clock. The LAN is refused first and stays
   refused until NTS is back (it gets no time set by plain NTP), and there is no step while
   it cannot be refused, unless chronyd is gone and serves nothing. */
static void chrony_plain_keep(long now)
{
	/* refused before every step, whatever was done before. Recorded first, in a file: a
	   deny that reports failure may still have taken effect, and a respawned chrony_sync
	   must still owe the LAN its rules */
	f_write_string(CHRONY_DENIED, "1", 0, 0);
	if (chrony_lan(0) != 0 && chrony_pid()) {
		cs.next_plain = now + CHRONY_PLAIN_RETRY;
		if (!cs.gate_logged++)
			chrony_log("NTS unavailable, but the LAN could not be refused: "
				   "no plain NTP step");
		return;
	}
	/* a step that fails leaves the LAN refused too, until NTS: no LAN access going on and
	   off every 10 minutes while the internet is unreachable */
	if (plain_ntp_step() != 0) {
		cs.next_plain = now + CHRONY_PLAIN_RETRY;
		if (!cs.keep_failed_logged++)
			chrony_log("NTS unavailable and plain NTP failed: retrying every 10 "
				   "minutes; the LAN gets no time until NTS is back");
		return;
	}
	cs.next_plain = now + CHRONY_PLAIN_EVERY;
	chrony_plain_mark(uptime());
	chrony_reset_sources();
	chrony_makestep();
	if (!cs.plain_logged++)
		chrony_log("NTS unavailable: unauthenticated NTP checks the clock every "
			   "hour until NTS is back; the LAN gets no time meanwhile");
}

/*
 * chrony_sync: started with chronyd, stopped with it by stop_ntpd.
 *
 * Until the first sync: wait for NTS. If NTS has not synchronised after ntp_nts_fallback
 * seconds of WAN uptime, set the clock from plain NTP (tried again 10 s later until it
 * works or NTS arrives). Either way ntp_ready is set only once the clock was really set.
 *
 * Afterwards, for as long as chronyd runs: when the IPv4 WAN comes back while NTS is
 * lost, nudge chronyd; while NTS stays unavailable (since the plain fallback, for an hour
 * after a sync, or for ntp_nts_fallback seconds when this chrony_sync has not seen it),
 * check the clock with plain NTP every hour, the LAN refused; save the NTS cookies after
 * the first sync, after NTS comes back (at most hourly) and daily. If chronyd is gone,
 * ask for a restart of the time service; nothing else is restarted.
 */
int chrony_sync_main(int argc, char *argv[])
{
	int wan4, was_wan4, kind, nudges = 0, dumped = 0, lock;
	long now, started = sync_started = uptime(), lost_since = 0, last_dump, window_seen = 0, wait;

	(void)argc;
	(void)argv;
	chrony_drop_inherited();
	/* one at a time: a respawn by start_ntpd or the watchdog does not start a second one.
	   Not inherited: a daemon started from here (inadyn by ntpd_synced) would keep it. */
	lock = open(CHRONY_SYNC_LOCK, O_RDWR | O_CREAT, 0600);
	if (lock < 0 || fcntl(lock, F_SETFD, FD_CLOEXEC) != 0 || flock(lock, LOCK_EX | LOCK_NB) != 0)
		return 0;
	/* the settings first: nothing is done before nvram has answered once */
	while (chrony_nv_refresh() != 0) {
		if (chrony_gone())
			return 0;
		sleep(CHRONY_TICK);
	}
	cs.fallback = nvs.fallback;

	while (1) {
		if (chrony_gone())
			return 0;
		chrony_nv_refresh();
		if (nvs.ntp_ready)
			break;
		if (nts_synced()) {
			cs.seen_nts = 1;
			chrony_first_sync();
			break;
		}
		kind = chrony_wan4_up() ? 4 : chrony_wan6_only() ? 6 : 0;
		if (cs.fallback > 0 && !kind)
			window_seen = 0;	/* WAN down: the window pauses */
		else if (cs.fallback > 0 &&
			 chrony_window_left(cs.fallback, kind, &window_seen) <= 0) {
			if (chrony_fallback_step()) {
				chrony_first_sync();
				break;
			}
			sleep(10);
			continue;
		}
		sleep(uptime() - started < CHRONY_TICK_FOR ? CHRONY_TICK : CHRONY_TICK_SLOW);
	}

	last_dump = uptime();
	was_wan4 = chrony_wan4_up();
	while (1) {
		if (chrony_gone())
			return 0;
		chrony_nv_refresh();
		if (synced_pid > 0 && waitpid(synced_pid, NULL, WNOHANG) == synced_pid)
			synced_pid = 0;
		now = uptime();
		wan4 = chrony_wan4_up();
		if (nts_synced()) {
			chrony_nts_back(now);
			/* chronyd deletes its saved cookies when it loads them: save the new ones
			   after the first sync, so a power loss before the daily save still leaves
			   some, and again after NTS comes back (at most hourly) */
			if (!dumped || (lost_since && now - last_dump >= 3600)) {
				chrony_dump();
				dumped = 1;
				last_dump = now;
			}
			cs.seen_nts = 1;
			cs.plain_logged = 0;
			cs.keep_failed_logged = 0;
			cs.gate_logged = 0;
			lost_since = 0;
			nudges = 0;
		} else {
			if (!lost_since)
				lost_since = now;
			if (wan4 && !was_wan4)
				nudges = 6;	/* for some minutes: DNS may need a while */
			if (wan4 && nudges > 0) {
				chrony_nudge();
				nudges--;
			}
			/* plain NTP checks the clock while NTS is unavailable: at once after the
			   plain fallback (flag file), an hour after a sync, or after the NTS window
			   when this chrony_sync has not seen NTS (ntp_ready was already set) */
			wait = cs.seen_nts ? CHRONY_LOST_AFTER : cs.fallback;
			if (cs.fallback > 0 && chrony_wan_up() && now >= cs.next_plain &&
			    (f_exists(CHRONY_PLAIN) || now - lost_since >= wait))
				chrony_plain_keep(now);
		}
		if (now - last_dump >= CHRONY_DUMP_PERIOD) {
			chrony_dump();
			last_dump = now;
		}
		was_wan4 = wan4;
		sleep(CHRONY_WATCH);
	}

	return 0;
}
#endif /* RTCONFIG_CHRONY */

int start_ntpd(void)
{
	char *ntpd_argv[] = { "/usr/sbin/ntp",
		"-t",
		"-S", "/sbin/ntpd_synced",
		"-p", "162.159.200.1",	/* only when ntp_server0 is empty */
		NULL, NULL,		/* -p second_server */
		NULL, NULL, NULL,	/* -l, -I, ifname */
		NULL };
	int ret, index = 6;
	pid_t pid;
#ifdef RTCONFIG_CHRONY
	int lan_at;
#endif

	if (getpid() != 1) {
		notify_rc("start_ntpd");
		return 0;
	}

	/* Time comes before names. A host name needs a DNS lookup before the clock can be set,
	   and a resolver that validates DNSSEC checks signature times against that same clock,
	   so a router whose clock is wrong may not resolve the name that would set it; and an
	   answer that is not validated chooses the time server. An address needs neither, at
	   boot and at every later start of the client. pool.ntp.org, the old default, is
	   replaced by the new one: Cloudflare anycast by address (the nearest site answers).
	   Done once, at the first start with this firmware: a server entered afterwards,
	   pool.ntp.org included, is left alone, as are other servers. */
	if (!nvram_get_int("ntp_server_migrated")) {
		if (nvram_match("ntp_server0", "pool.ntp.org") ||
		    nvram_match("ntp_server1", "pool.ntp.org")) {
			if (nvram_match("ntp_server0", "pool.ntp.org"))
				nvram_set("ntp_server0", "162.159.200.1");
			if (nvram_match("ntp_server1", "pool.ntp.org") ||
			    nvram_match("ntp_server1", ""))
				nvram_set("ntp_server1", "162.159.200.123");
			logmessage("ntpd", "NTP server pool.ntp.org replaced by Cloudflare anycast "
				   "by address: setting the clock needs no DNS");
		}
		nvram_set("ntp_server_migrated", "1");
		nvram_commit();
	}

	if (!nvram_match("ntp_server0", ""))
		ntpd_argv[index - 1] = nvram_safe_get("ntp_server0");

	if (!nvram_match("ntp_server1", "")) {
		ntpd_argv[index++] = "-p";
		ntpd_argv[index++] = nvram_safe_get("ntp_server1");
	}

#ifdef RTCONFIG_CHRONY
	lan_at = index;		/* dropped again when chronyd fails: see below */
#endif
	if (nvram_get_int("ntpd_enable")) {
		ntpd_argv[index++] = "-l";
		ntpd_argv[index++] = "-I";
		ntpd_argv[index++] = nvram_safe_get("lan_ifname");
	}

	if(nvram_get_int("ntp_ready") == 0){
		bf_time = time( (time_t*) 0 );
		nvram_set_int("ntp_bf_time", bf_time);
	}

#ifdef RTCONFIG_CHRONY
	/* a second start without a stop (e.g. "service start_ntpd"): whichever client runs keeps
	   running, and the other one is never started beside it */
	if (chrony_pid()) {
		if (!pids("chrony_sync"))
			chrony_spawn_sync();
		return 0;
	}
	if (pids("ntp"))
		return 0;
	if (chrony_enabled()) {
		if (start_chrony() == 0)
			return 0;
		/* NTS was asked for. Plain NTP never serves the LAN: a router whose time can be
		   forged must not pass it on. With ntp_nts_fallback=0 nothing sets the clock;
		   the watchdog's daily restart tries chronyd again. */
		if (!nvram_get_int("ntp_nts_fallback")) {
			logmessage("ntpd", "chronyd did not start and plain NTP is off "
				   "(ntp_nts_fallback=0): the clock is not set");
			return -1;
		}
		ntpd_argv[lan_at] = NULL;
		logmessage("ntpd", "chronyd did not start: using ntpd without NTS; the LAN gets "
			   "no time from it");
	}
#endif

	ret = _eval(ntpd_argv, NULL, 0, &pid);
	if (ret == 0)
		logmessage("ntpd", "Started ntpd");

	return ret;
}

void stop_ntpd(void)
{
#ifdef RTCONFIG_CHRONY
	pid_t pid;
#endif

	if (getpid() != 1) {
		notify_rc("stop_ntpd");
		return;
	}

#ifdef RTCONFIG_CHRONY
	if (pids("chrony_sync"))
		killall_tk("chrony_sync");	/* first: it may be running a plain NTP step */
	pid = chrony_pid();
#endif
	if (pids("ntp")) {
		killall_tk("ntp");
#ifdef RTCONFIG_CHRONY
		if (!pid)	/* with chronyd, ntp is only a plain step of chrony_sync */
#endif
		logmessage("ntpd", "Stopped ntpd");
	}
#ifdef RTCONFIG_CHRONY
	if (pid) {
		kill_pid_tk(pid);	/* SIGTERM: chronyd saves its NTS cookies */
		logmessage("ntpd", "Stopped chronyd");
	}
#endif
}

int ntpd_synced_main(int argc, char *argv[])
{
	time_t now=0;
#if 0
	if (argc == 2 && !strcmp(argv[1], "unsync"))
		logmessage("ntpd", "Unable to reach ntp server so far, keep trying");
#endif

	if (!nvram_match("ntp_ready", "1") && (argc == 2 && !strcmp(argv[1], "step"))) {
		nvram_set("ntp_ready", "1");
		logmessage("ntpd", "Initial clock set");
/* Code from ntpclient */
		now = time( (time_t*) 0 );
		nvram_set_int("ntp_diff_ts", now-bf_time);
		update_ntp_ts(bf_time, now-bf_time);
#ifdef RTCONFIG_CFGSYNC
		if (pidof("cfg_server") >= 0)
			kill_pidfile_s("/var/run/cfg_server.pid", SIGUSR1);
		if (pidof("cfg_client") >= 0)
			kill_pidfile_s("/var/run/cfg_client.pid", SIGUSR1);
#endif

/* Code from ntp */
		setup_timezone();

		nvram_set("reload_svc_radio", "1");
		nvram_set("svc_ready", "1");

#ifndef RTCONFIG_QCA
		timecheck();
#endif

#ifdef RTCONFIG_DNSPRIVACY
		if (nvram_get_int("dnspriv_enable"))
			notify_rc("restart_stubby");
#endif
#ifdef RTCONFIG_DNSSEC
		if (nvram_get_int("dnssec_enable"))
			kill_pidfile_s("/var/run/dnsmasq.pid", SIGINT);
#endif
#ifdef RTCONFIG_DISK_MONITOR
		notify_rc("restart_diskmon");
#endif
#ifdef RTCONFIG_UUPLUGIN
		exec_uu();
#endif

#ifdef RTCONFIG_BCM_AFC
		if (IS_AFC_ENABLED())
			kill_pidfile_s("/var/run/afc_coldreboot_monitor.pid", SIGUSR1);
#endif

		stop_ddns();
		start_ddns(NULL, 0);
#ifdef RTCONFIG_OPENVPN
		start_ovpn_eas();
#endif

	}

	return 0;
}
