// Probe 4: what the checkpoint hook's flush costs on APFS, and what a full APFS volume still allows.
//
// hook   : the copy-before-write hook on a 256 MiB disk.raw, for N random 4 KiB guest writes:
//          pread the old block, pwrite it to the delta, pwrite a 32-byte index entry
//          (block, delta offset, CRC32C), flush (by mode), then pwrite the new block to disk.raw.
//          Modes: none, barrier (F_BARRIERFSYNC of the delta), barrier2 (delta and index),
//          batchK (K copies, one barrier of both, then the K guest writes), full (F_FULLFSYNC of
//          the delta), fsync (fsync of the delta).
// bg     : a competing writer: 1 MiB writes to its own file, F_FULLFSYNC every 32 MiB, for S seconds.
// punch  : F_PUNCHHOLE on every other 4 KiB block of a file of M MiB, and on a clonefile copy;
//          st_blocks and the volume's free space before and after; which alignments it accepts.
// punchcost: the time of one punch by hole size, on the same 32 MiB.
// full   : fills the volume to ENOSPC, then tries each write the hook and a punched drop need;
//          `full <dir> punch-first` punches before any write has failed.
//
// Build: clang -O2 -o p4_apfs p4_apfs.c
#include <arm_acle.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define BLK 4096

static uint64_t ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static int cmp(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}
static uint32_t crc32c(const uint8_t *p, size_t n) {
    uint32_t c = ~0u;
    for (size_t i = 0; i + 8 <= n; i += 8) c = __crc32cd(c, *(const uint64_t *)(p + i));
    return ~c;
}
static void fill_random(uint8_t *b, size_t n) { arc4random_buf(b, n); }
static long long free_bytes(const char *dir) {
    struct statfs s;
    statfs(dir, &s);
    return (long long)s.f_bavail * s.f_bsize;
}
static long long alloc(int fd) {
    struct stat st;
    fstat(fd, &st);
    return (long long)st.st_blocks * 512;
}

typedef struct { uint64_t block, offset; uint32_t crc, pad[3]; } Entry;  // 32 bytes

static int hook(const char *dir, int n, const char *mode) {
    char p[1024];
    size_t disk_size = 256u << 20, nblk = disk_size / BLK;
    snprintf(p, sizeof p, "%s/disk.raw", dir);
    int disk = open(p, O_RDWR | O_CREAT, 0600);
    struct stat st;
    fstat(disk, &st);
    if ((size_t)st.st_size != disk_size) {
        uint8_t *b = malloc(1 << 20);
        for (size_t o = 0; o < disk_size; o += 1 << 20) { fill_random(b, 1 << 20); pwrite(disk, b, 1 << 20, o); }
        fcntl(disk, F_FULLFSYNC);
        free(b);
    }
    snprintf(p, sizeof p, "%s/delta", dir);
    unlink(p);
    int delta = open(p, O_RDWR | O_CREAT | O_EXCL, 0600);
    snprintf(p, sizeof p, "%s/delta.idx", dir);
    unlink(p);
    int idx = open(p, O_RDWR | O_CREAT | O_EXCL, 0600);

    int batch = 1;
    if (!strncmp(mode, "batch", 5)) batch = atoi(mode + 5);
    uint64_t *lat = calloc(n, 8);
    uint8_t old[BLK], neu[BLK * 64];
    uint64_t blocks[64];
    off_t doff = 0, ioff = 0;
    uint64_t t_start = ns();
    int nlat = 0;
    for (int i = 0; i < n; i += batch) {
        uint64_t t0 = ns();
        int k = batch;
        if (i + k > n) k = n - i;
        for (int j = 0; j < k; j++) {
            blocks[j] = arc4random_uniform(nblk);
            fill_random(neu + j * BLK, BLK);
            pread(disk, old, BLK, blocks[j] * BLK);
            if (pwrite(delta, old, BLK, doff) != BLK) { perror("delta"); return 1; }
            Entry e = {blocks[j], doff, crc32c(old, BLK), {0}};
            if (pwrite(idx, &e, sizeof e, ioff) != sizeof e) { perror("idx"); return 1; }
            doff += BLK;
            ioff += sizeof e;
            if (batch == 1) {
                if (!strcmp(mode, "barrier")) fcntl(delta, F_BARRIERFSYNC);
                else if (!strcmp(mode, "barrier2")) { fcntl(delta, F_BARRIERFSYNC); fcntl(idx, F_BARRIERFSYNC); }
                else if (!strcmp(mode, "full")) fcntl(delta, F_FULLFSYNC);
                else if (!strcmp(mode, "fsync")) fsync(delta);
            }
        }
        if (batch > 1) { fcntl(delta, F_BARRIERFSYNC); fcntl(idx, F_BARRIERFSYNC); }
        for (int j = 0; j < k; j++) pwrite(disk, neu + j * BLK, BLK, blocks[j] * BLK);
        lat[nlat++] = ns() - t0;  // per guest write, or per batch of guest writes
    }
    double secs = (ns() - t_start) / 1e9;
    qsort(lat, nlat, 8, cmp);
    printf("%-9s n=%d  %8.0f writes/s  %s p50=%7.3f ms p95=%7.3f ms p99=%7.3f ms max=%7.2f ms\n", mode, n, n / secs,
           batch > 1 ? "per batch" : "per write", lat[nlat / 2] / 1e6, lat[(int)(nlat * 0.95)] / 1e6,
           lat[(int)(nlat * 0.99)] / 1e6, lat[nlat - 1] / 1e6);
    // Outside the timing: flush what this run left dirty, so the next run starts clean.
    fcntl(disk, F_FULLFSYNC);
    fcntl(delta, F_FULLFSYNC);
    close(delta);
    close(idx);
    close(disk);
    return 0;
}

static int bg(const char *dir, int secs) {
    char p[1024];
    snprintf(p, sizeof p, "%s/bg.bin", dir);
    int fd = open(p, O_RDWR | O_CREAT | O_TRUNC, 0600);
    uint8_t *b = malloc(1 << 20);
    fill_random(b, 1 << 20);
    uint64_t end = ns() + (uint64_t)secs * 1000000000ull;
    off_t off = 0;
    long long mib = 0;
    while (ns() < end) {
        b[0]++;
        pwrite(fd, b, 1 << 20, off);
        off = (off + (1 << 20)) % (1ll << 30);  // wraps over 1 GiB
        if (++mib % 32 == 0) fcntl(fd, F_FULLFSYNC);
    }
    printf("bg: wrote %lld MiB in %d s (%.0f MiB/s)\n", mib, secs, mib / (double)secs);
    close(fd);
    unlink(p);
    return 0;
}

static int punch_one(int fd, off_t off, off_t len) {
    fpunchhole_t ph = {.fp_flags = 0, .fp_offset = off, .fp_length = len};
    return fcntl(fd, F_PUNCHHOLE, &ph) ? errno : 0;
}

static int punch(const char *dir, int mib) {
    char a[1024], c[1024];
    snprintf(a, sizeof a, "%s/punch.delta", dir);
    snprintf(c, sizeof c, "%s/punch.clone", dir);
    unlink(a);
    unlink(c);
    size_t size = (size_t)mib << 20;
    int fd = open(a, O_RDWR | O_CREAT, 0600);
    uint8_t *b = malloc(1 << 20);
    for (size_t o = 0; o < size; o += 1 << 20) { fill_random(b, 1 << 20); pwrite(fd, b, 1 << 20, o); }
    fcntl(fd, F_FULLFSYNC);
    sync();
    long long f0 = free_bytes(dir), a0 = alloc(fd);
    printf("file of %d MiB: allocated %lld KiB, volume free %lld KiB\n", mib, a0 >> 10, f0 >> 10);

    // Alignment: which offsets and lengths does APFS accept?
    struct { off_t off, len; } al[] = {{0, 512}, {512, 4096}, {1024, 1024}, {2048, 2048}, {4096, 2048},
                                      {4096 + 512, 4096}, {8192, 4096}, {16384, 8192}, {size - 4096, 8192}};
    for (unsigned i = 0; i < sizeof al / sizeof al[0]; i++) {
        long long before = alloc(fd);
        int e = punch_one(fd, al[i].off, al[i].len);
        printf("  punch off=%-9lld len=%-6lld -> %-22s allocated change %lld bytes\n", (long long)al[i].off,
               (long long)al[i].len, e ? strerror(e) : "ok", alloc(fd) - before);
    }
    // Rewrite the blocks the alignment test punched, so the half-punch below starts from a full file.
    for (size_t o = 0; o < 32768; o += BLK) { fill_random(b, BLK); pwrite(fd, b, BLK, o); }
    fill_random(b, 8192);
    pwrite(fd, b, 4096, size - 4096);
    fcntl(fd, F_FULLFSYNC);

    // A clone of the delta, as a fork or a restore would hold one.
    if (clonefile(a, c, 0)) { perror("clonefile"); return 1; }
    int cfd = open(c, O_RDWR);
    sync();
    long long f1 = free_bytes(dir);
    printf("after clonefile: original %lld KiB, clone %lld KiB, volume free change %lld KiB\n", alloc(fd) >> 10,
           alloc(cfd) >> 10, (f1 - f0) >> 10);

    // Punch every other block of the clone: the original still holds them.
    uint64_t t0 = ns();
    int fails = 0;
    for (size_t o = 0; o < size; o += 2 * BLK) fails += punch_one(cfd, o, BLK) != 0;
    uint64_t t1 = ns();
    fcntl(cfd, F_FULLFSYNC);
    sync();
    long long f2 = free_bytes(dir);
    printf("punched half of the clone (%zu holes, %d failed, %.1f us each): clone %lld KiB, volume free change %lld KiB\n",
           size / (2 * BLK), fails, (t1 - t0) / 1e3 / (size / (2 * BLK)), alloc(cfd) >> 10, (f2 - f1) >> 10);

    // Punch the same half of the original: now nothing else holds those blocks.
    t0 = ns();
    for (size_t o = 0; o < size; o += 2 * BLK) fails += punch_one(fd, o, BLK) != 0;
    t1 = ns();
    long long f3a = free_bytes(dir);
    fcntl(fd, F_FULLFSYNC);
    sync();
    long long f3 = free_bytes(dir);
    printf("punched the same half of the original (%.1f us each): original %lld KiB, volume free change %lld KiB "
           "before the flush, %lld KiB after\n",
           (t1 - t0) / 1e3 / (size / (2 * BLK)), alloc(fd) >> 10, (f3a - f2) >> 10, (f3 - f2) >> 10);
    struct stat st;
    fstat(fd, &st);
    printf("original's size stays %lld bytes; a punched block reads as zeroes: ", (long long)st.st_size);
    uint8_t z[BLK];
    pread(fd, z, BLK, 0);
    int zero = 1;
    for (int i = 0; i < BLK; i++) zero &= z[i] == 0;
    printf("%s\n", zero ? "yes" : "NO");
    close(fd);
    close(cfd);
    unlink(a);
    unlink(c);
    free(b);
    return 0;
}

// What one punch costs by its size: the same 32 MiB punched as 4 KiB, 64 KiB, 1 MiB holes or one range.
static int punchcost(const char *dir, int mib) {
    char a[1024];
    snprintf(a, sizeof a, "%s/cost.delta", dir);
    size_t size = (size_t)mib << 20;
    uint8_t *b = malloc(1 << 20);
    size_t holes[] = {BLK, 64 << 10, 1 << 20, size};
    for (int h = 0; h < 4; h++)
        for (int every_other = 0; every_other < 2; every_other++) {
            if (holes[h] == size && every_other) continue;
            unlink(a);
            int fd = open(a, O_RDWR | O_CREAT, 0600);
            for (size_t o = 0; o < size; o += 1 << 20) { fill_random(b, 1 << 20); pwrite(fd, b, 1 << 20, o); }
            fcntl(fd, F_FULLFSYNC);
            size_t step = every_other ? 2 * holes[h] : holes[h];
            int calls = 0;
            uint64_t t0 = ns();
            for (size_t o = 0; o < size; o += step, calls++) punch_one(fd, o, holes[h]);
            uint64_t t1 = ns();
            fcntl(fd, F_FULLFSYNC);
            uint64_t t2 = ns();
            printf("  holes of %7zu KiB%s: %5d calls, %8.1f us per call, %7.1f ms in all, %6.1f ms flush after; "
                   "allocated left %lld KiB\n",
                   holes[h] >> 10, every_other ? ", every other" : ",   contiguous", calls, (t1 - t0) / 1e3 / calls,
                   (t1 - t0) / 1e6, (t2 - t1) / 1e6, alloc(fd) >> 10);
            close(fd);
        }
    unlink(a);
    free(b);
    return 0;
}

static const char *res(ssize_t r, int e) { return r < 0 ? strerror(e) : "ok"; }

static int mkfile(const char *dir, const char *name, int blocks) {
    char p[1024];
    uint8_t b[BLK];
    snprintf(p, sizeof p, "%s/%s", dir, name);
    int fd = open(p, O_RDWR | O_CREAT | O_TRUNC, 0600);
    for (int i = 0; i < blocks; i++) { fill_random(b, BLK); pwrite(fd, b, BLK, (off_t)i * BLK); }
    fcntl(fd, F_FULLFSYNC);
    return fd;
}

// Free space as statfs reports it once APFS has settled (it frees asynchronously).
static long long settled_free(const char *dir) {
    long long f = free_bytes(dir), g;
    for (int i = 0; i < 20; i++) {
        usleep(100 * 1000);
        g = free_bytes(dir);
        if (g == f && i >= 3) break;
        f = g;
    }
    return f;
}

static void try_write(const char *label, int fd, const void *b, size_t n, off_t off) {
    errno = 0;
    ssize_t r = pwrite(fd, b, n, off);
    int e = errno;
    int eb = r >= 0 ? (fcntl(fd, F_BARRIERFSYNC) ? errno : 0) : 0;
    int ef = r >= 0 ? (fcntl(fd, F_FULLFSYNC) ? errno : 0) : 0;
    char back[64] = "-";
    if (r >= 0) {
        uint8_t rb[64];
        pread(fd, rb, n < 32 ? n : 32, off);
        snprintf(back, sizeof back, "%s", memcmp(rb, b, n < 32 ? n : 32) ? "old bytes" : "new bytes");
    }
    printf("  %-56s pwrite %-22s F_BARRIERFSYNC %-22s F_FULLFSYNC %-22s read back: %s\n", label, res(r, e),
           r < 0 ? "-" : eb ? strerror(eb) : "ok", r < 0 ? "-" : ef ? strerror(ef) : "ok", back);
}

static int full(const char *dir, int punch_first) {
    char p[1024], q[1024];
    uint8_t b[BLK];
    // One file per case, so a flush that fails leaves no dirty page in another case's file.
    int idx = mkfile(dir, "f.idx", 1);
    fill_random(b, 64);
    pwrite(idx, b, 64, BLK);  // size 4160: its second block holds 64 bytes
    fcntl(idx, F_FULLFSYNC);
    int own = mkfile(dir, "f.delta", 256);       // nothing else holds its blocks
    int app = mkfile(dir, "f.append", 4);        // to grow by a block
    int shared = mkfile(dir, "f.shared", 256);   // cloned below
    int punchme = mkfile(dir, "f.punch", 256);   // its blocks are freed by a punch
    snprintf(p, sizeof p, "%s/f.shared", dir);
    snprintf(q, sizeof q, "%s/f.clone", dir);
    clonefile(p, q, 0);
    int clone = open(q, O_RDWR);
    snprintf(p, sizeof p, "%s/f.small", dir);
    close(mkfile(dir, "f.small", 1));

    // Fill the volume.
    snprintf(p, sizeof p, "%s/f.filler", dir);
    int fill = open(p, O_RDWR | O_CREAT | O_TRUNC, 0600);
    static uint8_t big[1 << 20];
    fill_random(big, sizeof big);
    // APFS reserves more than it uses at write time and gives the rest back at the flush, so fill,
    // flush and fill again until a 512-byte append fails right after a flush.
    off_t off = 0;
    int rounds = 0, fe = 0;
    for (;;) {
        rounds++;
        for (size_t chunk = 1 << 20; chunk >= 512; chunk /= 2)
            for (;;) {
                ssize_t r = pwrite(fill, big, chunk, off);
                if (r <= 0) break;
                off += r;
            }
        fe = fcntl(fill, F_FULLFSYNC) ? errno : 0;
        settled_free(dir);
        if (pwrite(fill, big, 512, off) < 0) break;
        off += 512;
    }
    printf("filled in %d rounds: filler %lld KiB, last flush %s; statfs free now %lld bytes; a 512 B append fails\n",
           rounds, (long long)off >> 10, fe ? strerror(fe) : "ok", settled_free(dir));

    fill_random(b, BLK);
    if (punch_first) {
        // No write has failed yet in any file: does space a punch frees serve the next writes?
        long long before = settled_free(dir);
        int e = punch_one(punchme, 0, 64 * BLK);
        printf("  %-56s %s; free change %lld KiB\n", "F_PUNCHHOLE 256 KiB of an unshared delta, first",
               e ? strerror(e) : "ok", (settled_free(dir) - before) >> 10);
        try_write("then: append 32 B to the index, into a new block", idx, b, 32, 2 * BLK);
        try_write("then: overwrite 32 B of a block a clone shares", shared, b, 32, 3 * BLK);
        try_write("then: append 4 KiB to a delta", app, b, BLK, 4 * BLK);
        try_write("then: append 32 B to the index, into a new block", idx, b, 32, 2 * BLK);
        close(fill);
        snprintf(p, sizeof p, "%s/f.filler", dir);
        unlink(p);
        settled_free(dir);
        try_write("after the filler is gone: overwrite 32 B the clone shares", shared, b, 32, 3 * BLK);
        try_write("after the filler is gone: append 32 B to the index", idx, b, 32, 2 * BLK);
        close(idx); close(own); close(app); close(shared); close(punchme); close(clone);
        const char *names[] = {"f.idx", "f.delta", "f.append", "f.shared", "f.punch", "f.clone", "f.small"};
        for (int i = 0; i < 7; i++) { snprintf(p, sizeof p, "%s/%s", dir, names[i]); unlink(p); }
        return 0;
    }
    try_write("overwrite 32 B of the index in place", idx, b, 32, 0);
    try_write("append 32 B to the index, inside its last block", idx, b, 32, 4160);
    try_write("append 32 B to the index, into a new block", idx, b, 32, 2 * BLK);
    try_write("overwrite 4 KiB of an unshared delta in place", own, b, BLK, 7 * BLK);
    try_write("overwrite 32 B of an unshared delta in place", own, b, 32, 9 * BLK);
    {
        // 1 MiB rewritten in place on a full volume: if APFS copied unshared data on write, this fails.
        static uint8_t mib[1 << 20];
        fill_random(mib, sizeof mib);
        long long before = settled_free(dir);
        try_write("overwrite all 1 MiB of an unshared delta in place", own, mib, sizeof mib, 0);
        printf("  %-56s %lld KiB\n", "  free change after it", (settled_free(dir) - before) >> 10);
    }
    try_write("append 4 KiB to a delta (the hook's next copy)", app, b, BLK, 4 * BLK);
    try_write("overwrite 32 B of a block a clone shares", shared, b, 32, 3 * BLK);

    int nf = open(q, O_RDONLY);
    close(nf);
    snprintf(p, sizeof p, "%s/f.new", dir);
    nf = open(p, O_RDWR | O_CREAT | O_EXCL, 0600);
    printf("  %-56s %s\n", "create an empty file", nf >= 0 ? "ok" : strerror(errno));
    if (nf >= 0) close(nf);
    snprintf(q, sizeof q, "%s/f.renamed", dir);
    printf("  %-56s %s\n", "rename it", rename(p, q) ? strerror(errno) : "ok");
    printf("  %-56s %s\n", "unlink it", unlink(q) ? strerror(errno) : "ok");

    long long before = settled_free(dir);
    int e = punch_one(clone, 16 * BLK, 16 * BLK);
    printf("  %-56s %s; free change %lld KiB\n", "F_PUNCHHOLE 64 KiB of the clone (blocks shared)",
           e ? strerror(e) : "ok", (settled_free(dir) - before) >> 10);
    before = settled_free(dir);
    e = punch_one(punchme, 0, 64 * BLK);
    int ef = fcntl(punchme, F_FULLFSYNC) ? errno : 0;
    printf("  %-56s %s, flush %s; free change %lld KiB\n", "F_PUNCHHOLE 256 KiB of an unshared delta",
           e ? strerror(e) : "ok", ef ? strerror(ef) : "ok", (settled_free(dir) - before) >> 10);
    try_write("then: append 32 B to the index, into a new block", idx, b, 32, 2 * BLK);
    try_write("then: append 4 KiB to a delta", app, b, BLK, 4 * BLK);
    try_write("then: overwrite 32 B of a block a clone shares", shared, b, 32, 3 * BLK);
    close(fill);  // an unlinked file keeps its blocks while it is open
    fill = -1;
    before = free_bytes(dir);
    snprintf(p, sizeof p, "%s/f.filler", dir);
    unlink(p);
    uint64_t t0 = ns();
    while (free_bytes(dir) - before < (off / 2) && ns() - t0 < 30000000000ull) usleep(20 * 1000);
    printf("  %-56s free change %lld KiB, seen by statfs after %.2f s\n", "unlink the filler",
           (free_bytes(dir) - before) >> 10, (ns() - t0) / 1e9);
    close(idx); close(own); close(app); close(shared); close(punchme); close(clone);
    const char *names[] = {"f.idx", "f.delta", "f.append", "f.shared", "f.punch", "f.clone", "f.small"};
    for (int i = 0; i < 7; i++) { snprintf(p, sizeof p, "%s/%s", dir, names[i]); unlink(p); }
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc == 5 && !strcmp(argv[1], "hook")) return hook(argv[2], atoi(argv[3]), argv[4]);
    if (argc == 4 && !strcmp(argv[1], "bg")) return bg(argv[2], atoi(argv[3]));
    if (argc == 4 && !strcmp(argv[1], "punch")) return punch(argv[2], atoi(argv[3]));
    if (argc >= 3 && !strcmp(argv[1], "full")) return full(argv[2], argc == 4 && !strcmp(argv[3], "punch-first"));
    if (argc == 4 && !strcmp(argv[1], "punchcost")) return punchcost(argv[2], atoi(argv[3]));
    fprintf(stderr, "usage: see the head of the file\n");
    return 2;
}
