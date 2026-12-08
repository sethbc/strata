// LD_PRELOAD shim (#1391, #1866): every UDP socket gets norns' receive
// buffer, STRATA_RCVBUF bytes as the kernel reports it (default 180224,
// norns' rmem_default), whether its program asks for one or not.
// SuperCollider 3.13 (norns') never sets SO_RCVBUF, so on the device each
// socket of sclang and scsynth keeps rmem_default; 3.14 asks for 4 MB. So
// the shim sets the size at bind, and turns every SO_RCVBUF request on a
// UDP socket into the same size. Linux doubles what is set: the shim asks
// for half. scsynth inherits LD_PRELOAD from sclang and gets it too.
// Both hooks take one test of a UDP socket (is_udp: AF_INET or AF_INET6,
// SOCK_DGRAM, protocol UDP), so no other socket changes size.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <sys/socket.h>

#define NORNS_RMEM_DEFAULT 180224

static int (*real_setsockopt)(int, int, int, const void *, socklen_t);
static int (*real_bind)(int, const struct sockaddr *, socklen_t);

// What to set for the kernel to report STRATA_RCVBUF: half of it
static int requested(void) {
    const char *text = getenv("STRATA_RCVBUF");
    int size = text ? atoi(text) : NORNS_RMEM_DEFAULT;
    if (size <= 0) size = NORNS_RMEM_DEFAULT;
    return size / 2;
}

// An AF_INET or AF_INET6 datagram socket of protocol UDP, bound or not
// (#2048: a Unix or netlink datagram socket keeps what its program asks)
static int is_udp(int fd) {
    int domain = 0, type = 0, protocol = 0;
    socklen_t len = sizeof domain;
    if (getsockopt(fd, SOL_SOCKET, SO_DOMAIN, &domain, &len) != 0) return 0;
    len = sizeof type;
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) != 0) return 0;
    len = sizeof protocol;
    if (getsockopt(fd, SOL_SOCKET, SO_PROTOCOL, &protocol, &len) != 0) return 0;
    return (domain == AF_INET || domain == AF_INET6) && type == SOCK_DGRAM && protocol == IPPROTO_UDP;
}

static void load(void) {
    if (!real_setsockopt) real_setsockopt = dlsym(RTLD_NEXT, "setsockopt");
    if (!real_bind) real_bind = dlsym(RTLD_NEXT, "bind");
}

int setsockopt(int fd, int level, int name, const void *value, socklen_t len) {
    load();
    if (level == SOL_SOCKET && name == SO_RCVBUF && len == sizeof(int) && is_udp(fd)) {
        int given = requested();
        return real_setsockopt(fd, level, name, &given, len);
    }
    return real_setsockopt(fd, level, name, value, len);
}

int bind(int fd, const struct sockaddr *address, socklen_t len) {
    load();
    if (address && (address->sa_family == AF_INET || address->sa_family == AF_INET6) && is_udp(fd)) {
        int given = requested();
        real_setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &given, sizeof given);
    }
    return real_bind(fd, address, len);
}
