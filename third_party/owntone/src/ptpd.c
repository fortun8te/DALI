/*
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA
 */

#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>
#include <unistd.h>

#include "libairptp/airptp.h"
#include "misc.h"
#include "logger.h"
#include "conffile.h"

#ifdef __APPLE__
#include <arpa/inet.h>
#include <dlfcn.h>
#include <ifaddrs.h>
#include <mach/mach_time.h>
#include <net/if.h>
#include <pthread.h>
#include <time.h>
#endif

static struct airptp_handle *ptpd_hdl;
static bool airptp_create_own_service = false;

static void
logmsg(const char *fmt, ...)
{
  char fmt_newline[1024];
  va_list ap;

  snprintf(fmt_newline, sizeof(fmt_newline), "%s\n", fmt);

  va_start(ap, fmt);
  DVPRINTF(E_DBG, L_AIRPLAY, fmt_newline, ap);
  va_end(ap);
}

static void
hexdump(const char *msg, uint8_t *mem, size_t len)
{
  DHEXDUMP(E_DBG, L_AIRPLAY, mem, len, msg);
}

#ifdef __APPLE__
/* ------------------------ DALI patch: Apple's PTP clock ------------------- */
// TimeSync is a private framework, so everything is looked up at run time and a
// missing symbol just means the engine falls back to its own clock.

#define APPLE_PEERS_MAX 16
#define APPLE_CFSTRING_UTF8 0x08000100

struct apple_peer
{
  uint32_t addr; // Host byte order, 0 = free slot
  char ifname[IF_NAMESIZE];
};

static struct
{
  void *clock;
  uint64_t clock_id;
  int (*port_add)(void *clock, const void *ifname, uint32_t addr, uint64_t *id, uint16_t *port);
  int (*port_remove)(void *clock, const void *ifname, uint32_t addr);
  uint64_t (*time_get)(void *clock, uint64_t host_time, uint64_t *grandmaster);
  const void *(*cfstr_make)(const void *alloc, const char *str, uint32_t encoding);
  void (*cf_release)(const void *obj);
  pthread_mutex_t lock;
  struct apple_peer peers[APPLE_PEERS_MAX];
} apple = { .lock = PTHREAD_MUTEX_INITIALIZER };

static bool
apple_clock_open(void)
{
  const char *enabled = getenv("DALI_APPLE_CLOCK");
  uint64_t (*id_get)(void);
  void *(*clock_make)(uint64_t id);
  void *ts;
  void *cf;

  if (!enabled || strcmp(enabled, "1") != 0)
    return false;

  ts = dlopen("/System/Library/PrivateFrameworks/TimeSync.framework/TimeSync", RTLD_NOW);
  cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_NOW);
  if (!ts || !cf)
    return false;

  id_get = dlsym(ts, "TimeSyncSystemDomainClockIdentifier");
  clock_make = dlsym(ts, "TimeSyncClockCreateWithClockIdentifier");
  apple.port_add = dlsym(ts, "TimeSyncClockAddUDPv4EndToEndPortAndGetIdentity");
  apple.port_remove = dlsym(ts, "TimeSyncClockRemoveUDPv4EndToEndPort");
  apple.time_get = dlsym(ts, "TimeSyncClockGetClockTimeAndGrandmasterIdentityForHostTime");
  apple.cfstr_make = dlsym(cf, "CFStringCreateWithCString");
  apple.cf_release = dlsym(cf, "CFRelease");
  if (!id_get || !clock_make || !apple.port_add || !apple.port_remove || !apple.time_get
      || !apple.cfstr_make || !apple.cf_release)
    return false;

  apple.clock_id = id_get();
  if (apple.clock_id == 0 || apple.clock_id == UINT64_MAX)
    return false;

  apple.clock = clock_make(apple.clock_id);
  return (apple.clock != NULL);
}

// Finds the interface whose subnet holds addr (host byte order)
static int
apple_ifname_get(char ifname[IF_NAMESIZE], uint32_t addr)
{
  struct ifaddrs *list;
  struct ifaddrs *i;
  uint32_t local;
  uint32_t mask;
  int ret = -1;

  if (getifaddrs(&list) < 0)
    return -1;

  for (i = list; i && ret < 0; i = i->ifa_next)
    {
      if (!i->ifa_addr || !i->ifa_netmask || i->ifa_addr->sa_family != AF_INET
          || !(i->ifa_flags & IFF_UP) || (i->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT)))
	continue;

      local = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr);
      mask = ntohl(((struct sockaddr_in *)i->ifa_netmask)->sin_addr.s_addr);
      if ((local & mask) != (addr & mask))
	continue;

      snprintf(ifname, IF_NAMESIZE, "%s", i->ifa_name);
      ret = 0;
    }

  freeifaddrs(list);
  return ret;
}

static int
apple_peer_add(uint32_t *slave_id, const char *straddr)
{
  struct in_addr in;
  struct apple_peer peer = { 0 };
  const void *cfname;
  uint64_t port_id;
  uint16_t port;
  int ret;
  int i;

  if (inet_pton(AF_INET, straddr, &in) != 1)
    return -1;

  peer.addr = ntohl(in.s_addr);
  if (apple_ifname_get(peer.ifname, peer.addr) < 0)
    return -1;

  pthread_mutex_lock(&apple.lock);
  for (i = 0; i < APPLE_PEERS_MAX && apple.peers[i].addr; i++)
    ;
  if (i == APPLE_PEERS_MAX || !(cfname = apple.cfstr_make(NULL, peer.ifname, APPLE_CFSTRING_UTF8)))
    {
      pthread_mutex_unlock(&apple.lock);
      return -1;
    }

  ret = apple.port_add(apple.clock, cfname, peer.addr, &port_id, &port);
  apple.cf_release(cfname);
  if (ret == 0)
    {
      apple.peers[i] = peer;
      *slave_id = i + 1;
    }
  pthread_mutex_unlock(&apple.lock);

  DPRINTF(E_LOG, L_AIRPLAY, "AI event=apple_clock_peer_add addr=%s if=%s result=0x%x\n", straddr, peer.ifname, ret);
  return (ret == 0) ? 0 : -1;
}

static void
apple_peer_remove(uint32_t slave_id)
{
  struct apple_peer *peer;
  const void *cfname;

  if (slave_id == 0 || slave_id > APPLE_PEERS_MAX)
    return;

  pthread_mutex_lock(&apple.lock);
  peer = &apple.peers[slave_id - 1];
  if (peer->addr && (cfname = apple.cfstr_make(NULL, peer->ifname, APPLE_CFSTRING_UTF8)))
    {
      apple.port_remove(apple.clock, cfname, peer->addr);
      apple.cf_release(cfname);
      memset(peer, 0, sizeof(*peer));
    }
  pthread_mutex_unlock(&apple.lock);
}
#endif /* __APPLE__ */

bool
ptpd_apple_time(int64_t *offset_ns, uint64_t *grandmaster)
{
#ifdef __APPLE__
  static int64_t last_offset_ns; // Player thread only
  static uint64_t last_grandmaster;
  uint64_t before, after, host, best_host = 0;
  uint64_t best_gap = UINT64_MAX;
  uint64_t clock_ns;
  struct timespec ts, best_ts = { 0 };
  int i;

  if (!apple.clock)
    return false;

  // Pair the two clocks tightly; a preempted reading would shift the anchor
  for (i = 0; i < 4; i++)
    {
      before = mach_absolute_time();
      clock_gettime(CLOCK_MONOTONIC, &ts);
      after = mach_absolute_time();
      if (after - before >= best_gap)
	continue;
      best_gap = after - before;
      host = before + best_gap / 2;
      best_host = host;
      best_ts = ts;
    }

  *grandmaster = 0;
  clock_ns = apple.time_get(apple.clock, best_host, grandmaster);
  if (clock_ns == 0 || clock_ns == UINT64_MAX)
    {
      // A failed reading must not drop the anchor back to our own time base
      if (!last_grandmaster)
	return false;
      *offset_ns = last_offset_ns;
      *grandmaster = last_grandmaster;
      return true;
    }
  if (*grandmaster == 0 || *grandmaster == UINT64_MAX)
    *grandmaster = apple.clock_id;

  *offset_ns = (int64_t)clock_ns - ((int64_t)best_ts.tv_sec * 1000000000LL + best_ts.tv_nsec);
  last_offset_ns = *offset_ns;
  last_grandmaster = *grandmaster;
  return true;
#else
  return false;
#endif
}

uint64_t
ptpd_clock_id_get(void)
{
#ifdef __APPLE__
  if (apple.clock)
    return apple.clock_id;
#endif
  uint64_t clock_id;
  int ret;

  ret = airptp_clock_id_get(&clock_id, ptpd_hdl);
  return (ret == 0) ? clock_id : -1;
}

int
ptpd_slave_add(uint32_t *slave_id, const char *addr)
{
#ifdef __APPLE__
  if (apple.clock)
    return apple_peer_add(slave_id, addr);
#endif
  return airptp_peer_add(slave_id, addr, ptpd_hdl);
}

void
ptpd_slave_remove(uint32_t slave_id)
{
#ifdef __APPLE__
  if (apple.clock)
    {
      apple_peer_remove(slave_id);
      return;
    }
#endif
  airptp_peer_remove(slave_id, ptpd_hdl);
}

// Thread: main (root priviliges may be required for binding)
int
ptpd_find_or_bind(void)
{
  struct airptp_callbacks cb = { .logmsg = logmsg, .hexdump = hexdump, .thread_name_set = thread_setname };
  const char *bind_address = cfg_getstr(cfg_getsec(cfg, "general"), "bind_address");

  if (bind_address && strcmp(bind_address, "::") == 0)
    bind_address = NULL;

#ifdef __APPLE__
  if (apple_clock_open())
    {
      DPRINTF(E_LOG, L_AIRPLAY, "AI event=apple_clock_in_use clock_id=%" PRIx64 "\n", apple.clock_id);
      return 0;
    }
#endif

  airptp_callbacks_register(&cb);

  // Check if the host has an instance of airptp running we can use, otherwise
  // try to bind  ourselves
  ptpd_hdl = airptp_daemon_find();
  if (ptpd_hdl)
    {
      DPRINTF(E_INFO, L_AIRPLAY, "Using host's ptp daemon\n");
      return 0;
    }

  DPRINTF(E_INFO, L_AIRPLAY, "Creating own ptp service\n");
  airptp_create_own_service = true;
  ptpd_hdl = airptp_daemon_bind(bind_address);
  if (!ptpd_hdl)
    {
      DPRINTF(E_LOG, L_AIRPLAY, "%s\n", airptp_errmsg_get());
      return -1;
    }

  return 0;
}

// Thread: main (normal priviliges)
int
ptpd_init(uint64_t clock_id_seed)
{
  struct airptp_callbacks cb = { .logmsg = logmsg, .hexdump = hexdump, .thread_name_set = thread_setname };
  int ret;

#ifdef __APPLE__
  if (apple.clock)
    return 0;
#endif

  airptp_callbacks_register(&cb);

  if (!ptpd_hdl)
    {
      // This is for the sake of cliap which never calls ptpd_find_or_bind()
      ptpd_hdl = airptp_daemon_find();
      return ptpd_hdl ? 0 : -1;
    }
  else if (!airptp_create_own_service)
    return 0;

  // DALI patch: start the daemon as *shared* (is_shared = true). With false,
  // daemon.c's run() takes the `else` branch of `if (daemon->is_shared)` and
  // never calls daemon_shm_create(), so the POSIX shm segment AIRPTP_SHM_NAME
  // is never published. A second OwnTone instance then gets NULL back from
  // airptp_daemon_find() in ptpd_find_or_bind() and always tries to bind ports
  // 319/320 itself, which it always loses. Empirically the live log showed 120
  // "Creating own ptp service" and 0 "Using host's ptp daemon". Publishing the
  // segment lets instance #2 attach to instance #1's grandmaster instead of
  // fighting it for the port.
  ret = airptp_daemon_start(ptpd_hdl, clock_id_seed, true);
  if (ret < 0)
    {
      DPRINTF(E_LOG, L_AIRPLAY, "%s\n", airptp_errmsg_get());
    }

  return 0;
}

// Thread: main (normal priviliges)
void
ptpd_deinit(void)
{
#ifdef __APPLE__
  // The kernel keeps a port until it is removed, so never leave one behind
  if (apple.clock)
    {
      for (uint32_t id = 1; id <= APPLE_PEERS_MAX; id++)
	apple_peer_remove(id);
      return;
    }
#endif
  airptp_end(ptpd_hdl);
}
