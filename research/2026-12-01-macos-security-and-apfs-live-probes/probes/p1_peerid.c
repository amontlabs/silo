// Probe 1: who is on the other end of a Unix socket, on macOS.
//
// Server: for each accepted connection, reads the peer's identity four ways and times each:
//   A. getpeereid                      (Unix user and group: what the engine checks today)
//   B. LOCAL_PEERPID + proc_pidpath    (a pid, looked up again later: racy)
//   C. LOCAL_PEERTOKEN -> csops_audittoken  (kernel code-signing status and CDHash, by audit token)
//   D. LOCAL_PEERTOKEN -> SecCodeCopyGuestWithAttributes(kSecGuestAttributeAudit)
//        -> SecCodeCopySigningInformation, and SecCodeCheckValidity against a requirement
// It also looks the code up by pid (kSecGuestAttributePid) to show what the racy lookup sees.
//
// Build: clang -O2 -o p1_peerid p1_peerid.c -lbsm -framework Security -framework CoreFoundation
// Use:   p1_peerid serve <sock> <count> [-q] [-d delay_ms] [-r requirement]
//        p1_peerid client <sock> once|fire|exec|loop <n> [message]
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <signal.h>
#include <errno.h>
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

// Exported by libsystem_kernel; not in the public SDK headers.
int csops_audittoken(pid_t pid, unsigned int ops, void *useraddr, size_t usersize, audit_token_t *token);
#define CS_OPS_STATUS 0
#define CS_OPS_CDHASH 5

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}

static void pct(const char *name, uint64_t *v, int n) {
    if (n == 0) return;
    qsort(v, n, sizeof v[0], cmp_u64);
    printf("%-44s n=%d  p50=%7.1f us  p95=%7.1f us  p99=%7.1f us  max=%8.1f us\n", name, n,
           v[n / 2] / 1e3, v[(int)(n * 0.95)] / 1e3, v[(int)(n * 0.99)] / 1e3, v[n - 1] / 1e3);
}

static void cfstr(CFTypeRef s, char *out, size_t len) {
    out[0] = 0;
    if (s && CFGetTypeID(s) == CFStringGetTypeID()) CFStringGetCString(s, out, len, kCFStringEncodingUTF8);
    else snprintf(out, len, "-");
}

static void hex(const uint8_t *p, size_t n, char *out) {
    for (size_t i = 0; i < n; i++) sprintf(out + 2 * i, "%02x", p[i]);
    out[2 * n] = 0;
}

static int listen_on(const char *path) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strlcpy(a.sun_path, path, sizeof a.sun_path);
    unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 128)) { perror("listen"); exit(1); }
    return fd;
}

static int connect_to(const char *path) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strlcpy(a.sun_path, path, sizeof a.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 || connect(fd, (struct sockaddr *)&a, sizeof a)) { perror("connect"); exit(1); }
    return fd;
}

static int serve(const char *path, int count, int quiet, int delay_ms, const char *req_text) {
    int lfd = listen_on(path);
    SecRequirementRef req = NULL;
    if (req_text) {
        CFStringRef rs = CFStringCreateWithCString(NULL, req_text, kCFStringEncodingUTF8);
        OSStatus st = SecRequirementCreateWithString(rs, kSecCSDefaultFlags, &req);
        CFRelease(rs);
        if (st) { fprintf(stderr, "bad requirement: %d\n", (int)st); return 1; }
    }
    uint64_t *tA = calloc(count, 8), *tB = calloc(count, 8), *tC = calloc(count, 8), *tD = calloc(count, 8),
             *tV = calloc(count, 8), *tAll = calloc(count, 8);
    int nD = 0, nV = 0, failD = 0, failC = 0;
    printf("ready\n");
    fflush(stdout);
    for (int i = 0; i < count; i++) {
        int fd = accept(lfd, NULL, NULL);
        if (fd < 0) { perror("accept"); continue; }
        if (delay_ms) usleep(delay_ms * 1000);

        uint64_t t0 = now_ns();
        uid_t uid; gid_t gid;
        getpeereid(fd, &uid, &gid);
        uint64_t t1 = now_ns();

        pid_t pid = 0; socklen_t pl = sizeof pid;
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pl);
        char ppath[PROC_PIDPATHINFO_MAXSIZE] = "-";
        if (proc_pidpath(pid, ppath, sizeof ppath) <= 0) snprintf(ppath, sizeof ppath, "(no process: errno %d)", errno);
        uint64_t t2 = now_ns();

        audit_token_t tok; socklen_t tl = sizeof tok;
        int terr = getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &tok, &tl) ? errno : 0;
        uint32_t csst = 0; uint8_t cdh[20] = {0};
        int cerr = csops_audittoken(audit_token_to_pid(tok), CS_OPS_STATUS, &csst, sizeof csst, &tok) ? errno : 0;
        if (!cerr) cerr = csops_audittoken(audit_token_to_pid(tok), CS_OPS_CDHASH, cdh, sizeof cdh, &tok) ? errno : 0;
        if (cerr) failC++;
        uint64_t t3 = now_ns();

        CFDataRef td = CFDataCreate(NULL, (const UInt8 *)&tok, sizeof tok);
        const void *k[] = {kSecGuestAttributeAudit};
        const void *v[] = {td};
        CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        SecCodeRef code = NULL;
        OSStatus sd = SecCodeCopyGuestWithAttributes(NULL, attrs, kSecCSDefaultFlags, &code);
        CFDictionaryRef info = NULL;
        if (!sd) sd = SecCodeCopySigningInformation(code, kSecCSSigningInformation | kSecCSDynamicInformation, &info);
        uint64_t t4 = now_ns();
        OSStatus sv = 1;
        if (code && req) sv = SecCodeCheckValidity(code, kSecCSDefaultFlags, req);
        uint64_t t5 = now_ns();
        if (sd) failD++;

        // The racy lookup: the same pid, resolved now.
        char bypid_id[256] = "-";
        {
            CFNumberRef pn = CFNumberCreate(NULL, kCFNumberIntType, &pid);
            const void *pk[] = {kSecGuestAttributePid};
            const void *pv[] = {pn};
            CFDictionaryRef pa = CFDictionaryCreate(NULL, pk, pv, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            SecCodeRef pc = NULL; CFDictionaryRef pi = NULL;
            OSStatus ps = SecCodeCopyGuestWithAttributes(NULL, pa, kSecCSDefaultFlags, &pc);
            if (!ps) ps = SecCodeCopySigningInformation(pc, kSecCSSigningInformation, &pi);
            if (!ps && pi) cfstr(CFDictionaryGetValue(pi, kSecCodeInfoIdentifier), bypid_id, sizeof bypid_id);
            else snprintf(bypid_id, sizeof bypid_id, "(error %d)", (int)ps);
            if (pi) CFRelease(pi);
            if (pc) CFRelease(pc);
            CFRelease(pa); CFRelease(pn);
        }

        char msg[256] = {0};
        ssize_t r = read(fd, msg, sizeof msg - 1);
        if (r > 0) { msg[r] = 0; char *nl = strchr(msg, '\n'); if (nl) *nl = 0; }
        write(fd, "ok\n", 3);
        close(fd);

        tA[i] = t1 - t0; tB[i] = t2 - t1; tC[i] = t3 - t2;
        if (!sd) tD[nD++] = t4 - t3;
        if (code && req) tV[nV++] = t5 - t4;
        tAll[i] = t5 - t0;

        if (!quiet) {
            char ident[256] = "-", team[64] = "-", cd[41] = "-", kcd[41];
            uint32_t sflags = 0, dstatus = 0;
            if (info) {
                cfstr(CFDictionaryGetValue(info, kSecCodeInfoIdentifier), ident, sizeof ident);
                cfstr(CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier), team, sizeof team);
                CFDataRef u = CFDictionaryGetValue(info, kSecCodeInfoUnique);
                if (u) hex(CFDataGetBytePtr(u), CFDataGetLength(u) > 20 ? 20 : CFDataGetLength(u), cd);
                CFNumberRef f = CFDictionaryGetValue(info, kSecCodeInfoFlags);
                if (f) CFNumberGetValue(f, kCFNumberSInt32Type, &sflags);
                CFNumberRef s = CFDictionaryGetValue(info, kSecCodeInfoStatus);
                if (s) CFNumberGetValue(s, kCFNumberSInt32Type, &dstatus);
            }
            hex(cdh, 20, kcd);
            printf("conn %d: msg=\"%s\"\n", i, msg);
            printf("  A getpeereid        uid=%d gid=%d\n", uid, gid);
            printf("  B LOCAL_PEERPID     pid=%d path=%s\n", pid, ppath);
            printf("  B' SecCode by pid   identifier=%s\n", bypid_id);
            printf("  C LOCAL_PEERTOKEN   %s pid=%d pidversion=%d; csops_audittoken: %s status=0x%08x cdhash=%.16s\n",
                   terr ? "FAILED" : "ok", audit_token_to_pid(tok), audit_token_to_pidversion(tok),
                   cerr ? strerror(cerr) : "ok", csst, kcd);
            if (sd) printf("  D SecCode by token  ERROR %d\n", (int)sd);
            else printf("  D SecCode by token  identifier=%s team=%s cdhash=%.16s flags=0x%x status=0x%08x\n",
                        ident, team, cd, sflags, dstatus);
            if (req) printf("  V requirement       %s (%d)\n", sv == 0 ? "SATISFIED" : "not satisfied", (int)sv);
            fflush(stdout);
        }
        if (info) CFRelease(info);
        if (code) CFRelease(code);
        CFRelease(attrs); CFRelease(td);
    }
    if (quiet) {
        pct("A getpeereid", tA, count);
        pct("B LOCAL_PEERPID + proc_pidpath", tB, count);
        pct("C LOCAL_PEERTOKEN + csops_audittoken x2", tC, count);
        pct("D SecCodeCopyGuest(audit) + SigningInfo", tD, nD);
        if (req) pct("V SecCodeCheckValidity(requirement)", tV, nV);
        pct("total A..V per connection", tAll, count);
        printf("lookup failures: csops_audittoken=%d SecCode=%d of %d\n", failC, failD, count);
    }
    close(lfd);
    unlink(path);
    return 0;
}

static int client(const char *path, const char *mode, int n, const char *msg) {
    if (!strcmp(mode, "loop")) {
        for (int i = 0; i < n; i++) {
            int fd = connect_to(path);
            write(fd, msg, strlen(msg));
            char b[8]; read(fd, b, sizeof b);
            close(fd);
        }
        return 0;
    }
    int fd = connect_to(path);
    write(fd, msg, strlen(msg));
    if (!strcmp(mode, "fire")) _exit(0);  // gone before the server looks
    if (!strcmp(mode, "exec")) {
        // Keep the connection across exec, so the peer becomes an Apple-signed program.
        char *argv[] = {"sleep", "2", NULL};
        execv("/bin/sleep", argv);
        perror("execv");
        return 1;
    }
    char b[8] = {0};
    read(fd, b, sizeof b - 1);
    close(fd);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 4 && !strcmp(argv[1], "serve")) {
        int quiet = 0, delay = 0; const char *req = NULL;
        for (int i = 4; i < argc; i++) {
            if (!strcmp(argv[i], "-q")) quiet = 1;
            else if (!strcmp(argv[i], "-d") && i + 1 < argc) delay = atoi(argv[++i]);
            else if (!strcmp(argv[i], "-r") && i + 1 < argc) req = argv[++i];
        }
        signal(SIGPIPE, SIG_IGN);  // a peer that left must not kill the server
        setvbuf(stdout, NULL, _IOLBF, 0);
        return serve(argv[2], atoi(argv[3]), quiet, delay, req);
    }
    if (argc >= 4 && !strcmp(argv[1], "client")) {
        int n = argc >= 5 ? atoi(argv[4]) : 1;
        const char *msg = argc >= 6 ? argv[5] : "approve link 7\n";
        return client(argv[2], argv[3], n, msg);
    }
    fprintf(stderr, "usage: see the head of the file\n");
    return 2;
}
