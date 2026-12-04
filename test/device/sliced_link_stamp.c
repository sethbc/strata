/* Section 12.2 sample stamps. Only the runtime JACK ABI is needed on norns. */
#define _POSIX_C_SOURCE 200809L
#include <ctype.h>
#include <inttypes.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Public JACK types and signatures from jack/types.h and jack/jack.h. */
#if defined(__has_include)
#if __has_include(<jack/jack.h>)
#include <jack/jack.h>
#define HAVE_JACK_HEADERS 1
#endif
#endif
#ifdef HAVE_JACK_HEADERS
typedef jack_client_t client;
typedef jack_port_t port;
typedef jack_latency_range_t latency;
typedef jack_status_t status_bits;
typedef jack_latency_callback_mode_t latency_mode;
typedef jack_nframes_t frames;
typedef jack_time_t usecs;
#else
typedef int status_bits;
typedef int latency_mode;
typedef uint32_t frames;
typedef uint64_t usecs;
typedef struct _jack_client client;
typedef struct _jack_port port;
typedef struct {
    frames min, max;
} latency;
extern client *jack_client_open(const char *, int, int *, ...);
extern int jack_client_close(client *);
extern port *jack_port_register(client *, const char *, const char *, unsigned long, unsigned long);
extern int jack_set_process_callback(client *, int (*)(frames, void *), void *);
extern int jack_set_latency_callback(client *, void (*)(latency_mode, void *), void *);
extern int jack_set_xrun_callback(client *, int (*)(void *), void *);
extern int jack_set_graph_order_callback(client *, int (*)(void *), void *);
extern int jack_set_port_connect_callback(client *, void (*)(frames, frames, int, void *), void *);
extern void jack_on_shutdown(client *, void (*)(void *), void *);
extern int jack_activate(client *);
extern int jack_connect(client *, const char *, const char *);
extern int jack_disconnect(client *, const char *, const char *);
extern const char *jack_port_name(const port *);
extern int jack_get_client_pid(const char *) __attribute__((weak));
extern char *jack_get_uuid_for_client_name(client *, const char *);
extern uint64_t jack_port_uuid(const port *);
extern int jack_deactivate(client *);
extern void *jack_port_get_buffer(port *, frames);
extern int jack_get_cycle_times(const client *, frames *, usecs *, usecs *, float *);
extern frames jack_get_sample_rate(client *);
extern frames jack_get_buffer_size(client *);
extern frames jack_frame_time(const client *);
extern usecs jack_get_time(void);
extern const char **jack_get_ports(client *, const char *, const char *, unsigned long);
extern port *jack_port_by_name(client *, const char *);
extern int jack_port_flags(const port *);
extern void jack_port_get_latency_range(port *, int, latency *);
extern const char **jack_port_get_all_connections(const client *, const port *);
extern void jack_free(void *);
#endif

#pragma weak jack_get_client_pid
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "JACK callbacks require lock-free 32-bit counters");
static client *jack;
static port *stamp, *cal, *probe[2];
/* A fresh random bit per PCM16 pair and lane. 349 seconds of frames at 48 kHz:
 * the native helper's lifetime is bounded at 175 seconds. */
enum { code_bytes = 1 << 20 };
static unsigned char code[2][code_bytes];
static unsigned char nonce[16];
static uint32_t sequence, table[256];
static _Atomic unsigned revision, xruns, pulse_frame, pulse_scheduled, stopped;
static volatile sig_atomic_t interrupted;

static int changed(void *unused) {
    (void)unused;
    atomic_fetch_add(&revision, 1);
    return 0;
}
/* A latency recalculation need not change routing. This zero-delay source has
 * no inputs or algorithmic delay to propagate. JACK computes its output
 * playback latency from the connected inputs before invoking this callback. */
static void latency_changed(latency_mode mode, void *arg) {
    if ((int)mode == 1)
        changed(arg);
}
static int overrun(void *unused) {
    (void)unused;
    atomic_fetch_add(&xruns, 1);
    return 0;
}
static void edge(frames a, frames b, int connected, void *arg) {
    (void)a;
    (void)b;
    (void)connected;
    changed(arg);
}
static void shutdown_cb(void *unused) {
    (void)unused;
    atomic_store(&stopped, 1);
}
static void stop_signal(int sig) {
    (void)sig;
    interrupted = 1;
}
static void put(unsigned char *dest, uint64_t value, int count) {
    for (int i = 0; i < count; i++) {
        dest[i] = (unsigned char)value;
        value >>= 8;
    }
}
static void schedule_pulse(frames at) {
    atomic_store(&pulse_frame, at);
    atomic_store(&pulse_scheduled, 1);
}
static void emit_pulse(float *samples, frames frame, frames n) {
    if (atomic_load(&pulse_scheduled)) {
        frames at = atomic_load(&pulse_frame);
        for (unsigned i = 0; i < n; i++) {
            unsigned off = frame + i - at;
            if (off < 16)
                samples[i] = (nonce[off] & 1) ? 0.5f : -0.5f;
        }
    }
}

static int process(frames n, void *unused) {
    (void)unused;
    float *out = jack_port_get_buffer(stamp, n), *sync = jack_port_get_buffer(cal, n);
    memset(out, 0, n * sizeof(*out));
    memset(sync, 0, n * sizeof(*sync));
    frames frame;
    usecs now, next;
    float estimate;
    if (n < 61 || jack_get_cycle_times(jack, &frame, &now, &next, &estimate) != 0)
        return 0;
    for (unsigned lane = 0; lane < 2 && probe[lane]; lane++) {
        float *samples = jack_port_get_buffer(probe[lane], n);
        for (frames i = 0; i < n; i++) {
            frames f = frame + i;
            unsigned bit = (code[lane][(f >> 4) & (code_bytes - 1)] >> ((f >> 1) & 7)) & 1;
            samples[i] = (bit ^ (f & 1)) ? 8.0f / 32768 : -8.0f / 32768;
        }
    }
    unsigned char bytes[60];
    memcpy(bytes, nonce, 16);
    put(bytes + 16, frame, 4);
    put(bytes + 20, ++sequence, 4);
    put(bytes + 24, atomic_load(&revision), 4);
    put(bytes + 28, atomic_load(&xruns), 4);
    put(bytes + 32, jack_get_sample_rate(jack), 4);
    put(bytes + 36, n, 4);
    put(bytes + 40, now, 8);
    put(bytes + 48, next, 8);
    uint32_t crc = UINT32_MAX;
    for (int i = 0; i < 56; i++)
        crc = table[(crc ^ bytes[i]) & 255] ^ (crc >> 8);
    put(bytes + 56, crc ^ UINT32_MAX, 4);
    out[0] = -0.75f;
    for (int i = 0; i < 60; i++)
        out[i + 1] = (1024 + 64 * bytes[i]) / 32768.0f;
    emit_pulse(sync, frame, n);
    return 0;
}

static void quoted(const char *s) {
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (*p == '"' || *p == '\\')
            putchar('\\');
        if (*p < 32)
            printf("\\u%04x", *p);
        else
            putchar(*p);
    }
    putchar('"');
}
static void graph(void) {
    unsigned first = atomic_load(&revision);
    printf("{\"revision\":%u,\"at_us\":%" PRIu64 ",\"rate\":%u,\"period\":%u,\"xruns\":%u,\"ports\":{",
           first, jack_get_time(), jack_get_sample_rate(jack), jack_get_buffer_size(jack),
           atomic_load(&xruns));
    const char **names = jack_get_ports(jack, NULL, "32 bit float mono audio", 0);
    int count = 0;
    if (names) {
        for (const char **n = names; *n; n++) {
            port *p = jack_port_by_name(jack, *n);
            if (!p)
                continue;
            latency range = {0, 0};
            jack_port_get_latency_range(p, 1, &range); /* JackPlaybackLatency */
            if (count++)
                putchar(',');
            quoted(*n);
            printf(":[%d,%u,%u,[", jack_port_flags(p), range.min, range.max);
            const char **cs = jack_port_get_all_connections(jack, p);
            if (cs) {
                for (int i = 0; cs[i]; i++) {
                    if (i)
                        putchar(',');
                    quoted(cs[i]);
                }
                jack_free((void *)cs);
            }
            latency capture = {0, 0};
            jack_port_get_latency_range(p, 0, &capture);
            printf("],%u,%u,%" PRIu64 "]", capture.min, capture.max, (uint64_t)jack_port_uuid(p));
        }
        jack_free((void *)names);
    }
    fputs("},\"clients\":{", stdout);
    if (probe[0]) {
        const char *clients[] = {"crone", "SuperCollider"};
        for (unsigned i = 0; i < 2; i++) {
            if (i)
                putchar(',');
            quoted(clients[i]);
            putchar(':');
            char *id = jack_get_uuid_for_client_name(jack, clients[i]);
            if (id) {
                quoted(id);
                jack_free(id);
            } else {
                fputs("null", stdout);
            }
        }
    }
    int pid = probe[0] && jack_get_client_pid ? jack_get_client_pid("crone") : 0;
    printf("},\"end_revision\":%u,\"crone_pid\":%d}", atomic_load(&revision), pid);
}

int main(int argc, char **argv) {
    if ((argc != 3 && argc != 4) || strlen(argv[2]) != 32)
        return 2;
    for (int i = 0; i < 16; i++) {
        if (!isxdigit((unsigned char)argv[2][2 * i]) || !isxdigit((unsigned char)argv[2][2 * i + 1]))
            return 2;
        char b[3] = {argv[2][2 * i], argv[2][2 * i + 1], 0};
        nonce[i] = (unsigned char)strtol(b, NULL, 16);
    }
    for (unsigned i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++)
            c = (c & 1) ? (c >> 1) ^ 0xedb88320u : c >> 1;
        table[i] = c;
    }
    signal(SIGTERM, stop_signal);
    signal(SIGINT, stop_signal);
    status_bits status = 0;
    jack = jack_client_open(argv[1], 3, &status); /* no server start, exact name */
    if (!jack) {
        fprintf(stderr, "jack_client_open status %d\n", status);
        return 3;
    }
    int result = 1;
    stamp = jack_port_register(jack, "stamp", "32 bit float mono audio", 2, 0);
    cal = jack_port_register(jack, "cal", "32 bit float mono audio", 2, 0);
    if (argc == 4) {
        FILE *bits = fopen(argv[3], "rb");
        if (!bits) goto close_client;
        int complete = fread(code, 1, sizeof(code), bits) == sizeof(code) && fgetc(bits) == EOF;
        fclose(bits);
        if (!complete) goto close_client;
        probe[0] = jack_port_register(jack, "probe_1", "32 bit float mono audio", 2, 0);
        probe[1] = jack_port_register(jack, "probe_2", "32 bit float mono audio", 2, 0);
        if (!probe[0] || !probe[1]) goto close_client;
    }
    if (!stamp || !cal || jack_set_process_callback(jack, process, NULL) ||
        jack_set_xrun_callback(jack, overrun, NULL) || jack_set_graph_order_callback(jack, changed, NULL) ||
        jack_set_port_connect_callback(jack, edge, NULL) ||
        jack_set_latency_callback(jack, latency_changed, NULL))
        goto close_client;
    jack_on_shutdown(jack, shutdown_cb, NULL);
    if (jack_get_buffer_size(jack) < 61 || jack_activate(jack))
        goto close_client;
    setvbuf(stdin, NULL, _IONBF, 0);
    printf("READY %s %d %u %u\n", argv[2], (int)getpid(), jack_get_sample_rate(jack),
           jack_get_buffer_size(jack));
    fflush(stdout);
    alarm(5); /* also bounds a truncated input line or a blocked stdout */
    usecs started = jack_get_time(), last = started;
    while (!interrupted && !atomic_load(&stopped) && jack_get_time() - started < 180000000 &&
           jack_get_time() - last < 5000000) {
        struct pollfd p = {STDIN_FILENO, POLLIN, 0};
        if (poll(&p, 1, 100) <= 0)
            continue;
        char line[96], op, identity[33];
        unsigned seq;
        if (!(p.revents & POLLIN) || !fgets(line, sizeof(line), stdin))
            break;
        if (sscanf(line, "%c %32s %u", &op, identity, &seq) != 3 || strcmp(identity, argv[2]))
            break;
        last = jack_get_time();
        alarm(5);
        printf("%c %s %u ", op, identity, seq);
        if (op == 'Q')
            printf("%" PRIu64 " %u %u", last, atomic_load(&revision), atomic_load(&xruns));
        else if (op == 'G')
            graph();
        else if ((op == 'P' || op == 'U') && probe[0] && probe[1]) {
            const char *destinations[] = {"crone:input_5", "crone:input_6"};
            int error = 0;
            for (unsigned lane = 0; lane < 2; lane++) {
                const char *source = jack_port_name(probe[lane]);
                error |= op == 'P' ? jack_connect(jack, source, destinations[lane])
                                   : jack_disconnect(jack, source, destinations[lane]);
            }
            printf("%d", error);
        } else if (op == 'C') {
            frames at = jack_frame_time(jack) + jack_get_sample_rate(jack) / 3;
            schedule_pulse(at);
            printf("%u", at);
        } else if (op == 'X') {
            puts("closing");
            fflush(stdout);
            result = 0;
            break;
        } else
            break;
        putchar('\n');
        fflush(stdout);
    }
    if (!atomic_load(&stopped))
        jack_deactivate(jack);
close_client:
    jack_client_close(jack);
    return result;
}
