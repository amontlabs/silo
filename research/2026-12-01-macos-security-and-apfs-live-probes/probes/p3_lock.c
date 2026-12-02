// Probe 3: which lock keeps a second engine off a data directory when someone removes files under it?
//
// For each lock mechanism and each removal, engine 1 (a process) takes the lock, creates
// engine/log, engine/state.a and engine/seal.key and listens on run/engine.sock; then the removal
// is done; then engine 2 (another process) starts on the same data directory the same way. The probe
// reports whether engine 2 is refused, and whether engine 1's own check (fstat of what it locked
// against stat of its path) sees what happened.
//
// Build: clang -O2 -o p3_lock p3_lock.c
// Use:   p3_lock matrix <scratch dir>     p3_lock bench <scratch dir>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { M_FILE, M_FILE_INO, M_FCNTL, M_FILE_SOCK, M_DIR, M_ROOT, M_ROOT_SOCK, NM };
static const char *MNAME[] = {
    "flock engine/lock (as built)",
    "flock engine/lock + stat==fstat",
    "fcntl F_SETLK engine/lock",
    "flock engine/lock + socket probe",
    "flock engine/ directory",
    "flock data directory",
    "flock data directory + socket probe",
};

enum { X_NONE, X_RM_LOCK, X_MV_LOCK, X_RM_SOCK, X_RM_ENGINE, X_MV_ENGINE, X_RM_DATA, X_MV_DATA, X_KILL9, X_RM_LOCK_SOCK, NX };
static const char *XNAME[] = {
    "nothing removed", "rm engine/lock", "mv engine/lock away", "rm run/engine.sock", "rm -rf engine/",
    "mv engine/ engine.old", "rm -rf <data>, mkdir", "mv <data> <data>.old", "engine 1 killed -9",
    "rm engine/lock and run/engine.sock",
};

static char ROOT[512];

static void path(char *out, const char *d, const char *rel) { snprintf(out, 1024, "%s/%s", d, rel); }

// Removes a tree; the scratch directories only.
static void rmtree(const char *p) {
    char cmd[1200];
    snprintf(cmd, sizeof cmd, "rm -rf '%s'", p);
    system(cmd);
}

static int sock_connects(const char *d) {
    char p[1024];
    path(p, d, "run/engine.sock");
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strlcpy(a.sun_path, p, sizeof a.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    int ok = connect(fd, (struct sockaddr *)&a, sizeof a) == 0;
    close(fd);
    return ok;
}

// Takes the lock by mechanism m; returns the locked fd, or -errno.
static int acquire(int m, const char *d) {
    char p[1024];
    mkdir(d, 0700);
    path(p, d, "engine");
    mkdir(p, 0700);
    path(p, d, "run");
    mkdir(p, 0700);
    int fd;
    switch (m) {
    case M_DIR:
        path(p, d, "engine");
        fd = open(p, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0) return -errno;
        if (flock(fd, LOCK_EX | LOCK_NB)) { int e = errno; close(fd); return -e; }
        return fd;
    case M_ROOT:
    case M_ROOT_SOCK:
        fd = open(d, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0) return -errno;
        if (flock(fd, LOCK_EX | LOCK_NB)) { int e = errno; close(fd); return -e; }
        break;
    case M_FCNTL: {
        path(p, d, "engine/lock");
        fd = open(p, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        struct flock fl = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
        if (fcntl(fd, F_SETLK, &fl)) { int e = errno; close(fd); return -e; }
        return fd;
    }
    default:
        path(p, d, "engine/lock");
        fd = open(p, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd < 0) return -errno;
        if (flock(fd, LOCK_EX | LOCK_NB)) { int e = errno; close(fd); return -e; }
        if (m == M_FILE_INO) {
            struct stat a, b;
            fstat(fd, &a);
            if (stat(p, &b) || a.st_ino != b.st_ino || a.st_dev != b.st_dev) { close(fd); return -ESTALE; }
        }
    }
    if ((m == M_FILE_SOCK || m == M_ROOT_SOCK) && sock_connects(d)) { close(fd); return -EBUSY; }
    return fd;
}

// What a started engine does next: its files, and its socket (unlink then bind, as socket.listen).
static void start(const char *d) {
    const char *files[] = {"engine/log", "engine/state.a", "engine/seal.key"};
    char p[1024];
    for (int i = 0; i < 3; i++) {
        path(p, d, files[i]);
        int f = open(p, O_RDWR | O_CREAT, 0600);
        write(f, "x", 1);
        close(f);
    }
    path(p, d, "run/engine.sock");
    unlink(p);
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strlcpy(a.sun_path, p, sizeof a.sun_path);
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    bind(s, (struct sockaddr *)&a, sizeof a);
    listen(s, 8);
}

// Engine 1's own check: is what it locked still what its path names?
static const char *self_check(int m, int fd, const char *d) {
    char p[1024];
    if (m == M_DIR) path(p, d, "engine");
    else if (m == M_ROOT || m == M_ROOT_SOCK) snprintf(p, sizeof p, "%s", d);
    else path(p, d, "engine/lock");
    struct stat a, b;
    fstat(fd, &a);
    if (a.st_nlink == 0) return "sees it: nlink 0";
    if (stat(p, &b)) return "sees it: path gone";
    if (a.st_ino != b.st_ino) return "sees it: path names another inode";
    return "sees nothing";
}

typedef struct { pid_t pid; int cmd, res; } Engine;

// An engine process: reports the acquire result, then answers self-check requests until killed.
static Engine engine(int m, const char *d) {
    int c[2], r[2];
    pipe(c);
    pipe(r);
    pid_t pid = fork();
    if (pid == 0) {
        close(c[1]);
        close(r[0]);
        int fd = acquire(m, d);
        int res = fd < 0 ? fd : 0;
        if (fd >= 0) start(d);
        write(r[1], &res, sizeof res);
        char ch;
        while (read(c[0], &ch, 1) == 1) {
            const char *s = fd >= 0 ? self_check(m, fd, d) : "-";
            write(r[1], s, strlen(s) + 1);
        }
        _exit(0);
    }
    close(c[0]);
    close(r[1]);
    Engine e = {pid, c[1], r[0]};
    return e;
}

static int engine_result(Engine *e) {
    int res;
    read(e->res, &res, sizeof res);
    return res;
}

static void engine_check(Engine *e, char *out, size_t n) {
    write(e->cmd, "c", 1);
    ssize_t k = read(e->res, out, n - 1);
    out[k > 0 ? k : 0] = 0;
}

static void engine_stop(Engine *e) {
    kill(e->pid, SIGKILL);
    waitpid(e->pid, NULL, 0);
    close(e->cmd);
    close(e->res);
}

static void attack(int x, const char *d, Engine *e1) {
    char a[1024], b[1024];
    switch (x) {
    case X_RM_LOCK: path(a, d, "engine/lock"); unlink(a); break;
    case X_MV_LOCK: path(a, d, "engine/lock"); path(b, d, "engine/lock.old"); rename(a, b); break;
    case X_RM_SOCK: path(a, d, "run/engine.sock"); unlink(a); break;
    case X_RM_ENGINE: path(a, d, "engine"); rmtree(a); break;
    case X_MV_ENGINE: path(a, d, "engine"); path(b, d, "engine.old"); rename(a, b); break;
    case X_RM_DATA: rmtree(d); mkdir(d, 0700); break;
    case X_MV_DATA: snprintf(b, sizeof b, "%s.old", d); rename(d, b); break;
    case X_KILL9: kill(e1->pid, SIGKILL); waitpid(e1->pid, NULL, 0); e1->pid = 0; break;
    case X_RM_LOCK_SOCK: path(a, d, "engine/lock"); unlink(a); path(a, d, "run/engine.sock"); unlink(a); break;
    }
}

static int matrix(void) {
    char d[1024], old[1100];
    printf("%-36s", "engine 2 starts after:");
    for (int x = 0; x < NX; x++) printf(" | %s", XNAME[x]);
    printf("\n");
    for (int m = 0; m < NM; m++) {
        printf("%-36s", MNAME[m]);
        for (int x = 0; x < NX; x++) {
            snprintf(d, sizeof d, "%s/data-%d-%d", ROOT, m, x);
            snprintf(old, sizeof old, "%s.old", d);
            rmtree(d);
            rmtree(old);
            Engine e1 = engine(m, d);
            int r1 = engine_result(&e1);
            if (r1) { printf(" | e1 failed %s", strerror(-r1)); engine_stop(&e1); continue; }
            char logp[1024];
            struct stat l1, l2;
            path(logp, d, "engine/log");
            stat(logp, &l1);
            attack(x, d, &e1);
            Engine e2 = engine(m, d);
            int r2 = engine_result(&e2);
            char chk[64] = "-";
            if (e1.pid) engine_check(&e1, chk, sizeof chk);
            // A second engine that writes engine 1's log is the corruption; one on fresh files is not.
            int shared = r2 == 0 && stat(logp, &l2) == 0 && l1.st_ino == l2.st_ino && l1.st_dev == l2.st_dev;
            const char *verdict = r2 == 0 ? (x == X_KILL9 ? "starts (right)"
                                             : shared     ? "SECOND ENGINE ON THE SAME LOG"
                                                          : "second engine, fresh files")
                                          : (x == X_KILL9 ? "REFUSED (stale)" : "refused");
            printf(" | %s; e1 %s", verdict, x == X_KILL9 ? "dead" : chk);
            if (r2 && r2 != -EWOULDBLOCK && r2 != -EAGAIN) printf(" (%s)", strerror(-r2));
            engine_stop(&e2);
            if (e1.pid) engine_stop(&e1);
            rmtree(d);
            rmtree(old);
        }
        printf("\n");
    }
    return 0;
}

static uint64_t ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static int bench(void) {
    char d[1024], p[1024];
    snprintf(d, sizeof d, "%s/bench", ROOT);
    rmtree(d);
    int n = 20000;
    for (int m = 0; m < NM; m++) {
        if (m == M_FILE_SOCK || m == M_ROOT_SOCK) continue;
        uint64_t t = 0;
        for (int i = 0; i < 2000; i++) {
            uint64_t a = ns();
            int fd = acquire(m, d);
            t += ns() - a;
            if (fd >= 0) close(fd);
        }
        printf("acquire %-34s %6.1f us\n", MNAME[m], t / 2000 / 1e3);
    }
    int fd = acquire(M_ROOT, d);
    uint64_t a = ns();
    for (int i = 0; i < n; i++) self_check(M_ROOT, fd, d);
    printf("self-check (fstat + stat), per call       %6.2f us\n", (ns() - a) / (double)n / 1e3);
    a = ns();
    struct stat st;
    for (int i = 0; i < n; i++) fstat(fd, &st);
    printf("fstat nlink only, per call                %6.2f us\n", (ns() - a) / (double)n / 1e3);
    close(fd);
    // A directory's flock: a second open file of the same directory is refused, and rmdir of a
    // directory that holds files is refused.
    fd = acquire(M_DIR, d);
    path(p, d, "engine");
    int fd2 = open(p, O_RDONLY | O_DIRECTORY);
    int r = flock(fd2, LOCK_EX | LOCK_NB);
    printf("second flock on the engine/ directory (same process, other open): %s\n", r ? strerror(errno) : "TAKEN");
    struct flock fl = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
    r = fcntl(fd2, F_SETLK, &fl);
    printf("fcntl F_SETLK write lock on a directory fd: %s\n", r ? strerror(errno) : "taken");
    path(p, d, "engine/log");
    close(open(p, O_CREAT | O_RDWR, 0600));
    path(p, d, "engine");
    r = rmdir(p);
    printf("rmdir engine/ while it holds a file: %s\n", r ? strerror(errno) : "removed");
    close(fd2);
    close(fd);
    rmtree(d);
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    if (argc != 3) { fprintf(stderr, "usage: p3_lock matrix|bench <scratch dir>\n"); return 2; }
    snprintf(ROOT, sizeof ROOT, "%s", argv[2]);
    mkdir(ROOT, 0700);
    if (!strcmp(argv[1], "matrix")) return matrix();
    if (!strcmp(argv[1], "bench")) return bench();
    return 2;
}
