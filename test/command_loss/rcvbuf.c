// LD_PRELOAD shim: every SO_RCVBUF request is capped at STRATA_RCVBUF bytes
// (default 180224, norns' rmem_max), as the device's kernel caps it; the
// kernel then doubles it, as on the device
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <sys/socket.h>
int setsockopt(int fd, int level, int name, const void *value, socklen_t len) {
    static int (*real)(int, int, int, const void *, socklen_t);
    if (!real) real = dlsym(RTLD_NEXT, "setsockopt");
    if (level == SOL_SOCKET && name == SO_RCVBUF && len == sizeof(int)) {
        const char *cap_text = getenv("STRATA_RCVBUF");
        int cap = cap_text ? atoi(cap_text) : 180224;
        int asked = *(const int *)value;
        int given = asked > cap ? cap : asked;
        return real(fd, level, name, &given, len);
    }
    return real(fd, level, name, value, len);
}
