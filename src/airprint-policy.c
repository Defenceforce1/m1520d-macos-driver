#include "airprint-policy.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>

#define MIB (1024UL * 1024UL)
#define JOB_LIMIT (512 * MIB)
#define QUEUE_LIMIT (2048 * MIB)
#define DISK_RESERVE (512 * MIB)

bool m1520d_remote_client(int fd)
{
#ifdef M1520D_POLICY_TEST
    if (getenv("M1520D_TEST_REMOTE")) return true;
#endif
    struct sockaddr_storage peer;
    socklen_t len = sizeof(peer);
    if (getpeername(fd, (struct sockaddr *)&peer, &len)) return true;
    if (peer.ss_family == AF_INET)
        return ntohl(((struct sockaddr_in *)&peer)->sin_addr.s_addr) != INADDR_LOOPBACK;
    return peer.ss_family != AF_INET6 || !IN6_IS_ADDR_LOOPBACK(&((struct sockaddr_in6 *)&peer)->sin6_addr);
}

// Do not turn the new IPv6 wildcard into a routed Internet print service.
// Restrict globally addressed IPv6 peers to an attached LAN prefix.
bool m1520d_allow_client(int fd)
{
    struct sockaddr_storage peer;
    socklen_t len = sizeof(peer);
    if (getpeername(fd, (struct sockaddr *)&peer, &len)) return false;
    if (peer.ss_family == AF_INET) return true;
    if (peer.ss_family != AF_INET6) return false;
    const struct in6_addr *ip = &((struct sockaddr_in6 *)&peer)->sin6_addr;
    if (IN6_IS_ADDR_LOOPBACK(ip) || IN6_IS_ADDR_LINKLOCAL(ip)) return true;
    if (IN6_IS_ADDR_V4MAPPED(ip)) return false;
    struct ifaddrs *interfaces;
    if (getifaddrs(&interfaces)) return false;
    bool allowed = false;
    for (struct ifaddrs *i = interfaces; i && !allowed; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET6 || !i->ifa_netmask ||
            !(i->ifa_flags & IFF_UP) || (i->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT))) continue;
        const struct in6_addr *local = &((struct sockaddr_in6 *)i->ifa_addr)->sin6_addr;
        const struct in6_addr *mask = &((struct sockaddr_in6 *)i->ifa_netmask)->sin6_addr;
        if (IN6_IS_ADDR_UNSPECIFIED(mask)) continue;
        allowed = true;
        for (size_t j = 0; j < 16; ++j)
            if ((local->s6_addr[j] ^ ip->s6_addr[j]) & mask->s6_addr[j]) { allowed = false; break; }
    }
    freeifaddrs(interfaces);
    return allowed;
}

// One printer per process. Reserve a block before writing, including other
// uploads' outstanding blocks. Count existing files again at block boundaries
// so recovery, cancellations and deleted jobs cannot drift out of accounting.
static pthread_mutex_t quota_lock = PTHREAD_MUTEX_INITIALIZER;
static size_t reserved;

static bool has_space(const char *spool, size_t block)
{
    struct statvfs fs;
    if (statvfs(spool, &fs) || !fs.f_frsize ||
        fs.f_bavail < (DISK_RESERVE + reserved + block + fs.f_frsize - 1) / fs.f_frsize)
        return false;
    size_t limit = QUEUE_LIMIT;
#ifdef M1520D_POLICY_TEST
    if (getenv("M1520D_TEST_QUEUE_BYTES")) limit = MIB;
#endif
    if (reserved + block > limit) return false;
    size_t left = limit - reserved - block;
    DIR *dir = opendir(spool);
    if (!dir) return false;
    bool ok = false;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { ok = errno == 0; break; }
        struct stat st;
        if (fstatat(dirfd(dir), entry->d_name, &st, AT_SYMLINK_NOFOLLOW)) {
            if (errno == ENOENT) continue;
            break;
        }
        if (!S_ISREG(st.st_mode)) continue;
        if (st.st_size < 0 || (uint64_t)st.st_size > left) break;
        left -= (size_t)st.st_size;
    }
    closedir(dir);
    return ok;
}

bool m1520d_spool_allow(const char *spool, size_t total, size_t bytes, size_t *reservation)
{
    size_t limit = JOB_LIMIT;
#ifdef M1520D_POLICY_TEST
    if (getenv("M1520D_TEST_JOB_BYTES")) limit = 4096;
#endif
    if (total > limit || bytes > limit - total) return false;
    if (total + bytes <= *reservation) return true;
    pthread_mutex_lock(&quota_lock);
    if (*reservation) reserved -= MIB;
    bool ok = bytes <= MIB && has_space(spool, MIB);
    *reservation = ok ? total + MIB : 0;
    if (ok) reserved += MIB;
    pthread_mutex_unlock(&quota_lock);
    return ok;
}

void m1520d_spool_release(size_t *reservation)
{
    if (!*reservation) return;
    pthread_mutex_lock(&quota_lock);
    reserved -= MIB;
    *reservation = 0;
    pthread_mutex_unlock(&quota_lock);
}
