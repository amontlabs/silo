// Probe 2: can another program of the same user take a sign-in callback from Silo's loopback listener?
//
// matrix  : for each way Silo can hold port P (see SILO_CONFIGS), a second process tries every
//           bind of P (127.0.0.1, ::1, 0.0.0.0, :: v6-only, :: dual-stack) with no option,
//           SO_REUSEADDR, SO_REUSEPORT and both. Where its bind succeeds, the probe connects to
//           127.0.0.1:P and [::1]:P and reports which process answered.
// first   : the other process binds P first; Silo then binds with each config, all or nothing.
// rebind  : whether Silo can bind P again right after a callback left a TIME_WAIT on it.
// serve   : an HTTP listener for curl: `serve <tag> <config|attacker spec> <port>`.
//
// Build: clang -O2 -o p2_loopback p2_loopback.c
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

enum { RA = 1, RP = 2 };

typedef struct {
    const char *name;
    int fam;         // AF_INET or AF_INET6
    const char *ip;  // literal
    int v6only;      // for AF_INET6
} Addr;

static const Addr ADDRS[] = {
    {"127.0.0.1", AF_INET, "127.0.0.1", 0},
    {"[::1]", AF_INET6, "::1", 1},
    {"0.0.0.0", AF_INET, "0.0.0.0", 0},
    {"[::] v6only", AF_INET6, "::", 1},
    {"[::] dual", AF_INET6, "::", 0},
};
#define NADDR (int)(sizeof ADDRS / sizeof ADDRS[0])
static const char *OPTNAME[] = {"none", "REUSEADDR", "REUSEPORT", "ADDR+PORT"};

typedef struct {
    const char *name;
    int both;  // also [::1]
    int opts;
} Config;

static const Config SILO_CONFIGS[] = {
    {"S0 127.0.0.1 only, no option", 0, 0},
    {"S1 both, no option", 1, 0},
    {"S2 both, SO_REUSEADDR", 1, RA},
    {"S3 both, SO_REUSEPORT", 1, RP},
    {"S4 both, REUSEADDR+REUSEPORT", 1, RA | RP},
};
#define NCONF (int)(sizeof SILO_CONFIGS / sizeof SILO_CONFIGS[0])

static int bind_one(const Addr *a, int port, int opts) {
    int fd = socket(a->fam, SOCK_STREAM, 0);
    int one = 1;
    if (opts & RA) setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    if (opts & RP) setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one);
    if (a->fam == AF_INET6) setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &a->v6only, sizeof a->v6only);
    int r;
    if (a->fam == AF_INET) {
        struct sockaddr_in s = {.sin_len = sizeof s, .sin_family = AF_INET, .sin_port = htons(port)};
        inet_pton(AF_INET, a->ip, &s.sin_addr);
        r = bind(fd, (struct sockaddr *)&s, sizeof s);
    } else {
        struct sockaddr_in6 s = {.sin6_len = sizeof s, .sin6_family = AF_INET6, .sin6_port = htons(port)};
        inet_pton(AF_INET6, a->ip, &s.sin6_addr);
        r = bind(fd, (struct sockaddr *)&s, sizeof s);
    }
    if (r || listen(fd, 16)) { int e = errno; close(fd); return -e; }
    return fd;
}

static int port_of(int fd) {
    struct sockaddr_storage s; socklen_t l = sizeof s;
    getsockname(fd, (struct sockaddr *)&s, &l);
    return ntohs(((struct sockaddr_in *)&s)->sin_port);
}

// Silo's open: 127.0.0.1 first (port 0 picks one), then [::1] on the same port; all or nothing.
static int silo_open(const Config *c, int port, int fds[2]) {
    fds[0] = fds[1] = -1;
    fds[0] = bind_one(&ADDRS[0], port, c->opts);
    if (fds[0] < 0) return fds[0];
    if (c->both) {
        fds[1] = bind_one(&ADDRS[1], port_of(fds[0]), c->opts);
        if (fds[1] < 0) { int e = fds[1]; close(fds[0]); fds[0] = -1; return e; }
    }
    return port_of(fds[0]);
}

// Answers every connection on the given listeners with a tag, until stopped.
typedef struct { int fds[8]; int n; const char *tag; volatile int stop; } Server;
static void *serve_loop(void *p) {
    Server *s = p;
    while (!s->stop) {
        struct pollfd pf[8];
        for (int i = 0; i < s->n; i++) pf[i] = (struct pollfd){.fd = s->fds[i], .events = POLLIN};
        if (poll(pf, s->n, 50) <= 0) continue;
        for (int i = 0; i < s->n; i++)
            if (pf[i].revents & POLLIN) {
                int c = accept(s->fds[i], NULL, NULL);
                if (c >= 0) { write(c, s->tag, strlen(s->tag)); close(c); }
            }
    }
    return NULL;
}

// Connects to ip:port and returns who answered, or the error.
static const char *who_answers(int fam, const char *ip, int port, char *buf, size_t len) {
    int fd = socket(fam, SOCK_STREAM, 0);
    int r;
    if (fam == AF_INET) {
        struct sockaddr_in s = {.sin_len = sizeof s, .sin_family = AF_INET, .sin_port = htons(port)};
        inet_pton(AF_INET, ip, &s.sin_addr);
        r = connect(fd, (struct sockaddr *)&s, sizeof s);
    } else {
        struct sockaddr_in6 s = {.sin6_len = sizeof s, .sin6_family = AF_INET6, .sin6_port = htons(port)};
        inet_pton(AF_INET6, ip, &s.sin6_addr);
        r = connect(fd, (struct sockaddr *)&s, sizeof s);
    }
    if (r) { snprintf(buf, len, "refused"); close(fd); return buf; }
    struct pollfd pf = {.fd = fd, .events = POLLIN};
    ssize_t n = poll(&pf, 1, 1000) > 0 ? read(fd, buf, len - 1) : 0;
    buf[n > 0 ? n : 0] = 0;
    if (n <= 0) snprintf(buf, len, "no answer");
    close(fd);
    return buf;
}

// A second process binds `a` with `opts` on `port`; returns 0 and keeps serving, or -errno.
static pid_t attacker(const Addr *a, int port, int opts, int *result) {
    int p[2];
    pipe(p);
    pid_t pid = fork();
    if (pid == 0) {
        close(p[0]);
        int fd = bind_one(a, port, opts);
        int r = fd < 0 ? fd : 0;
        write(p[1], &r, sizeof r);
        if (fd < 0) _exit(0);
        Server s = {.fds = {fd}, .n = 1, .tag = "ATTACKER"};
        serve_loop(&s);  // until killed
        _exit(0);
    }
    close(p[1]);
    read(p[0], result, sizeof *result);
    close(p[0]);
    return pid;
}

static void stop_attacker(pid_t pid) {
    kill(pid, SIGKILL);
    waitpid(pid, NULL, 0);
}

static int matrix(void) {
    for (int ci = 0; ci < NCONF; ci++) {
        const Config *c = &SILO_CONFIGS[ci];
        printf("\n== Silo holds P with %s\n", c->name);
        printf("%-12s %-10s %-24s %-10s %-10s\n", "attacker", "option", "attacker bind", "127.0.0.1", "[::1]");
        int stolen = 0, binds = 0;
        for (int ai = 0; ai < NADDR; ai++)
            for (int o = 0; o < 4; o++) {
                int fds[2], port;
                do port = silo_open(c, 0, fds); while (port < 0);  // a port free on both families
                Server s = {.fds = {fds[0], fds[1]}, .n = c->both ? 2 : 1, .tag = "SILO"};
                pthread_t th;
                pthread_create(&th, NULL, serve_loop, &s);
                int r;
                pid_t pid = attacker(&ADDRS[ai], port, o, &r);
                char b4[32] = "-", b6[32] = "-", res[40];
                if (r == 0) {
                    binds++;
                    who_answers(AF_INET, "127.0.0.1", port, b4, sizeof b4);
                    who_answers(AF_INET6, "::1", port, b6, sizeof b6);
                    if (!strcmp(b4, "ATTACKER") || !strcmp(b6, "ATTACKER")) stolen++;
                    snprintf(res, sizeof res, "BOUND");
                } else snprintf(res, sizeof res, "fails: %s", strerror(-r));
                printf("%-12s %-10s %-24s %-10s %-10s\n", ADDRS[ai].name, OPTNAME[o], res, b4, b6);
                stop_attacker(pid);
                s.stop = 1;
                pthread_join(th, NULL);
                close(fds[0]);
                if (fds[1] >= 0) close(fds[1]);
            }
        printf("-> %d of %d attacker binds succeeded; %d reached a callback\n", binds, NADDR * 4, stolen);
    }
    return 0;
}

// The other process binds first, on the port the redirect names; Silo then opens all or nothing.
static int first(void) {
    for (int ci = 1; ci < NCONF; ci++) {
        const Config *c = &SILO_CONFIGS[ci];
        printf("\n== Attacker binds P first; then Silo opens with %s\n", c->name);
        printf("%-12s %-10s %-26s %-10s %-10s %s\n", "attacker", "option", "Silo open", "127.0.0.1", "[::1]", "port left free");
        for (int ai = 0; ai < NADDR; ai++)
            for (int o = 0; o < 4; o++) {
                // a port free on every address: bind and release the dual-stack wildcard
                int probe = bind_one(&ADDRS[4], 0, 0);
                int port = port_of(probe);
                close(probe);
                int r;
                pid_t pid = attacker(&ADDRS[ai], port, o, &r);
                if (r) { stop_attacker(pid); continue; }  // the attacker could not even bind alone
                int fds[2];
                int got = silo_open(c, port, fds);
                char b4[32] = "-", b6[32] = "-", res[40], left[24] = "";
                if (got > 0) {
                    Server s = {.fds = {fds[0], fds[1]}, .n = 2, .tag = "SILO"};
                    pthread_t th;
                    pthread_create(&th, NULL, serve_loop, &s);
                    who_answers(AF_INET, "127.0.0.1", port, b4, sizeof b4);
                    who_answers(AF_INET6, "::1", port, b6, sizeof b6);
                    s.stop = 1;
                    pthread_join(th, NULL);
                    close(fds[0]);
                    close(fds[1]);
                    snprintf(res, sizeof res, "opened");
                } else {
                    snprintf(res, sizeof res, "refused: %s", strerror(-got));
                    // Rollback: the 127.0.0.1 socket must not have stayed bound.
                    stop_attacker(pid);
                    pid = 0;
                    int t = bind_one(&ADDRS[0], port, 0);
                    snprintf(left, sizeof left, "%s", t >= 0 ? "yes" : "NO (leaked)");
                    if (t >= 0) close(t);
                }
                printf("%-12s %-10s %-26s %-10s %-10s %s\n", ADDRS[ai].name, OPTNAME[o], res, b4, b6, left);
                if (pid) stop_attacker(pid);
            }
    }
    return 0;
}

// A callback leaves the server side of its connection in TIME_WAIT when Silo closes first.
static int rebind(void) {
    for (int opts = 0; opts < 2; opts++) {
        int fds[2];
        const Config c = {"", 1, opts ? RA : 0};
        int port = silo_open(&c, 0, fds);
        char b[16];
        int cl = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in s = {.sin_len = sizeof s, .sin_family = AF_INET, .sin_port = htons(port)};
        inet_pton(AF_INET, "127.0.0.1", &s.sin_addr);
        connect(cl, (struct sockaddr *)&s, sizeof s);
        int a = accept(fds[0], NULL, NULL);
        write(a, "SILO", 4);
        close(a);  // Silo closes first: its side goes to TIME_WAIT
        read(cl, b, sizeof b);
        close(cl);
        close(fds[0]);
        close(fds[1]);
        usleep(100 * 1000);
        int again = silo_open(&c, port, fds);
        printf("rebind of the same P right after a callback, %s: %s\n", opts ? "SO_REUSEADDR" : "no option",
               again > 0 ? "ok" : strerror(-again));
        if (again > 0) { close(fds[0]); close(fds[1]); }
    }
    return 0;
}

// HTTP listener for curl. `serve silo <config index> <port>` or `serve attacker <addr index> <port> <opts>`.
static int serve_http(int argc, char **argv) {
    int port = atoi(argv[4]);
    int fds[8], n = 0;
    const char *tag = argv[2];
    if (!strcmp(tag, "silo")) {
        int f[2];
        int got = silo_open(&SILO_CONFIGS[atoi(argv[3])], port, f);
        if (got < 0) { printf("silo: open failed: %s\n", strerror(-got)); return 1; }
        fds[n++] = f[0];
        if (f[1] >= 0) fds[n++] = f[1];
        printf("silo: listening on %d\n", got);
    } else {
        int f = bind_one(&ADDRS[atoi(argv[3])], port, argc > 5 ? atoi(argv[5]) : 0);
        if (f < 0) { printf("attacker: bind %s:%d failed: %s\n", ADDRS[atoi(argv[3])].name, port, strerror(-f)); return 1; }
        fds[n++] = f;
        printf("attacker: listening on %s:%d\n", ADDRS[atoi(argv[3])].name, port);
    }
    fflush(stdout);
    for (;;) {
        struct pollfd pf[8];
        for (int i = 0; i < n; i++) pf[i] = (struct pollfd){.fd = fds[i], .events = POLLIN};
        poll(pf, n, -1);
        for (int i = 0; i < n; i++)
            if (pf[i].revents & POLLIN) {
                int c = accept(fds[i], NULL, NULL);
                char req[512] = {0};
                read(c, req, sizeof req - 1);
                req[strcspn(req, "\r\n")] = 0;
                printf("%s got: %s\n", tag, req);
                fflush(stdout);
                char resp[128];
                snprintf(resp, sizeof resp, "HTTP/1.0 200 OK\r\nContent-Length: %zu\r\n\r\n%s\n", strlen(tag) + 1, tag);
                write(c, resp, strlen(resp));
                close(c);
            }
    }
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    if (argc >= 2 && !strcmp(argv[1], "matrix")) return matrix();
    if (argc >= 2 && !strcmp(argv[1], "first")) return first();
    if (argc >= 2 && !strcmp(argv[1], "rebind")) return rebind();
    if (argc >= 5 && !strcmp(argv[1], "serve")) return serve_http(argc, argv);
    fprintf(stderr, "usage: p2_loopback matrix|first|rebind|serve ...\n");
    return 2;
}
