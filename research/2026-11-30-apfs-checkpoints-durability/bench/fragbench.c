/* fragbench: a disk image on APFS, cut into pieces, and what a checkpoint of it costs a writer.
 *
 *   fragbench fill FILE SIZE_GIB DATA_GIB
 *       a sparse image of SIZE_GIB with its first DATA_GIB written, as an installed disk
 *   fragbench frag FILE CLONEDIR TARGET BATCH KEEP MAX_S [preserve]
 *       rounds of BATCH random 4 KiB overwrites inside the written ranges, each round ending with
 *       a clonefile(2) into CLONEDIR (the last KEEP kept), until the file is in TARGET pieces or
 *       MAX_S seconds pass. An overwrite of a block a clone shares moves it, which cuts the file.
 *       With `preserve`, each block is written back with its own bytes (a guest's disk stays valid).
 *   fragbench stall FILE MODE ACTION REPS WORKDIR
 *       a writer paced at 1,000 random 4 KiB writes a second inside the written ranges, and REPS
 *       checkpoints one second apart. MODE: cached (pwrite), dsync (pwrite then fsync, as libkrun
 *       carries a guest's flush in its default mode), nocache (F_NOCACHE pwrite).
 *       ACTION clone:  clonefile(FILE, WORKDIR/probe) while the writer runs, then unlink it.
 *       ACTION delta:  no clone; the writer copies a block's old bytes into the open delta before
 *                      its first write after a checkpoint's moment, and the moment swaps the delta.
 *                      The first moment also takes a reference clonefile while the writer is held
 *                      (left out of the latency figures), and at the end checkpoint 1 is restored
 *                      from the live file and every delta and compared with that reference.
 *   One JSON object out.
 */
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define BS 4096LL
#define MAXD 64

static uint64_t ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void die(const char *m) { perror(m); exit(1); }

/* ---- the written ranges of a file, from SEEK_DATA / SEEK_HOLE ---- */
static long long *rs, *rl, nr, total;
static void ranges(int fd, long long size) {
  long long off = 0, cap = 1024;
  rs = malloc(cap * 8); rl = malloc(cap * 8); nr = 0; total = 0;
  while (off < size) {
    off_t d = lseek(fd, off, SEEK_DATA);
    if (d < 0) break;
    off_t h = lseek(fd, d, SEEK_HOLE);
    if (h < 0) h = size;
    long long a = (d + BS - 1) / BS * BS, b = h / BS * BS;
    if (b > a) {
      if (nr == cap) { cap *= 2; rs = realloc(rs, cap * 8); rl = realloc(rl, cap * 8); }
      rs[nr] = a; rl[nr] = b - a; total += b - a; nr++;
    }
    off = h;
  }
}
static uint64_t rng = 88172645463325252ULL;
static uint64_t xr(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }
static long long pick(void) { /* a random 4 KiB block inside the written ranges */
  long long x = (long long)(xr() % (uint64_t)(total / BS)) * BS;
  for (long long i = 0; i < nr; i++) { if (x < rl[i]) return rs[i] + x; x -= rl[i]; }
  return rs[0];
}

static long long count_extents(int fd, long long size) {
  long long n = 0, cl = -1, cd = -1, cn = 0, off = 0;
  while (off < size) {
    off_t d = lseek(fd, off, SEEK_DATA);
    if (d < 0) break;
    off_t h = lseek(fd, d, SEEK_HOLE);
    if (h < 0) h = size;
    long long p = d;
    while (p < h) {
      struct log2phys l; memset(&l, 0, sizeof l);
      l.l2p_contigbytes = h - p; l.l2p_devoffset = p;
      if (fcntl(fd, F_LOG2PHYS_EXT, &l) < 0 || l.l2p_contigbytes <= 0) { if (cn) n++; cn = 0; p += BS; continue; }
      long long len = l.l2p_contigbytes; if (len > h - p) len = h - p;
      if (l.l2p_devoffset < 0) { if (cn) n++; cn = 0; p += len; continue; }
      if (cn && cl + cn == p && cd + cn == l.l2p_devoffset) cn += len;
      else { if (cn) n++; cl = p; cd = l.l2p_devoffset; cn = len; }
      p += len;
    }
    if (cn) n++; cn = 0;
    off = h;
  }
  return n;
}

static int cmd_fill(char **a) {
  long long size = atoll(a[1]) << 30, data = atoll(a[2]) << 30;
  int fd = open(a[0], O_RDWR | O_CREAT | O_TRUNC, 0600);
  if (fd < 0) die("open");
  if (ftruncate(fd, size)) die("ftruncate");
  size_t chunk = 1 << 20; char *b = malloc(chunk);
  for (size_t i = 0; i < chunk / 8; i++) ((uint64_t *)b)[i] = xr();
  uint64_t t = ns();
  for (long long o = 0; o < data; o += chunk) {
    ((uint64_t *)b)[0] = o; /* every MiB differs */
    if (pwrite(fd, b, chunk, o) != (ssize_t)chunk) die("pwrite");
  }
  if (fcntl(fd, F_FULLFSYNC)) die("F_FULLFSYNC");
  struct stat st; fstat(fd, &st);
  printf("{\"size\":%lld,\"data\":%lld,\"fill_s\":%.3f,\"blocks_bytes\":%lld,\"extents\":%lld}\n", size, data,
         (ns() - t) / 1e9, (long long)st.st_blocks * 512, count_extents(fd, size));
  return 0;
}

static int cmd_frag(char **a, int argc) {
  const char *f = a[0], *dir = a[1];
  long long target = atoll(a[2]), batch = atoll(a[3]), keep = atoll(a[4]);
  double max_s = atof(a[5]);
  int preserve = argc > 6 && !strcmp(a[6], "preserve");
  int fd = open(f, O_RDWR);
  if (fd < 0) die("open");
  struct stat st; fstat(fd, &st);
  ranges(fd, st.st_size);
  rng ^= (uint64_t)getpid() << 20;
  char buf[BS], p[1024];
  for (int i = 0; i < (int)BS; i++) buf[i] = (char)xr();
  uint64_t t0 = ns();
  long long k = 0, ext = count_extents(fd, st.st_size);
  printf("{\"round\":0,\"extents\":%lld,\"s\":0}\n", ext); fflush(stdout);
  while (ext < target && (ns() - t0) / 1e9 < max_s) {
    for (long long i = 0; i < batch; i++) {
      long long o = pick();
      if (preserve) { if (pread(fd, buf, BS, o) != BS) die("pread"); }
      else ((uint64_t *)buf)[0] = xr();
      if (pwrite(fd, buf, BS, o) != BS) die("pwrite");
    }
    k++;
    snprintf(p, sizeof p, "%s/f-%lld", dir, k);
    uint64_t c = ns();
    if (clonefile(f, p, 0)) die("clonefile");
    double cs = (ns() - c) / 1e9;
    if (k > keep) { snprintf(p, sizeof p, "%s/f-%lld", dir, k - keep); unlink(p); }
    if (ext < 200000 || k % 5 == 0 || cs > 1.0) { /* count often near the small targets */
      ext = count_extents(fd, st.st_size);
      printf("{\"round\":%lld,\"extents\":%lld,\"clone_s\":%.4f,\"s\":%.1f}\n", k, ext, cs, (ns() - t0) / 1e9);
      fflush(stdout);
    }
  }
  ext = count_extents(fd, st.st_size);
  printf("{\"done\":true,\"rounds\":%lld,\"extents\":%lld,\"s\":%.1f}\n", k, ext, (ns() - t0) / 1e9);
  return 0;
}

/* ---- the writer, and the delta it feeds ---- */
typedef struct { uint64_t t, lat; } rec_t;
static rec_t *recs; static volatile long long nrec; static long long maxrec = 4000000;
static volatile int stop_w;
static int wfd, rfd, mode; /* 0 cached, 1 dsync, 2 nocache */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
typedef struct { int dfd, ifd; uint64_t *bits; long long blocks, ioff; } delta_t;
static delta_t *cur; static int use_delta;
static long long disk_blocks;
static uint64_t hook_max, hook_sum, cow_blocks;

static void hook(long long o) {
  uint64_t t = ns();
  pthread_mutex_lock(&mu);
  if (cur) {
    long long b = o / BS;
    if (!(cur->bits[b / 64] & (1ULL << (b % 64)))) {
      char old[BS];
      if (pread(rfd, old, BS, o) != BS) die("pread old");
      if (pwrite(cur->dfd, old, BS, cur->blocks * BS) != BS) die("pwrite delta");
      long long e[2] = {b, cur->blocks * BS};
      if (pwrite(cur->ifd, e, 16, cur->ioff) != 16) die("pwrite idx");
      cur->ioff += 16; cur->blocks++; cow_blocks++;
      cur->bits[b / 64] |= 1ULL << (b % 64);
    }
  }
  pthread_mutex_unlock(&mu);
  uint64_t d = ns() - t; hook_sum += d; if (d > hook_max) hook_max = d;
}

static void *writer(void *x) {
  (void)x;
  char *buf; posix_memalign((void **)&buf, BS, BS);
  for (int i = 0; i < (int)BS; i++) buf[i] = (char)xr();
  uint64_t due = ns();
  while (!stop_w && nrec < maxrec) {
    uint64_t n = ns();
    if (n < due) { struct timespec s = {0, (long)(due - n)}; nanosleep(&s, 0); }
    due += 1000000; if (ns() > due + 1000000) due = ns();
    long long o = pick();
    ((uint64_t *)buf)[0] = xr();
    uint64_t t = ns();
    if (use_delta) hook(o);
    if (pwrite(wfd, buf, BS, o) != BS) die("pwrite");
    if (mode == 1 && fsync(wfd)) die("fsync");
    recs[nrec].t = t; recs[nrec].lat = ns() - t; nrec++;
  }
  return 0;
}

static delta_t *delta_new(const char *dir, int k) {
  char p[1024]; delta_t *d = calloc(1, sizeof *d);
  snprintf(p, sizeof p, "%s/d-%d.data", dir, k); d->dfd = open(p, O_RDWR | O_CREAT | O_TRUNC, 0600);
  snprintf(p, sizeof p, "%s/d-%d.idx", dir, k); d->ifd = open(p, O_RDWR | O_CREAT | O_TRUNC, 0600);
  if (d->dfd < 0 || d->ifd < 0) die("delta open");
  d->bits = calloc((disk_blocks + 63) / 64, 8);
  return d;
}

static int cmpu(const void *a, const void *b) { uint64_t x = *(uint64_t *)a, y = *(uint64_t *)b; return x < y ? -1 : x > y; }
static void pct(const char *name, uint64_t *v, long long n, int comma) {
  if (n <= 0) { printf("\"%s\":null%s", name, comma ? "," : ""); return; }
  qsort(v, n, 8, cmpu);
  printf("\"%s\":{\"n\":%lld,\"p50_ms\":%.3f,\"p95_ms\":%.3f,\"p99_ms\":%.3f,\"max_ms\":%.3f}%s", name, n, v[n / 2] / 1e6,
         v[(long long)(n * 0.95)] / 1e6, v[(long long)(n * 0.99)] / 1e6, v[n - 1] / 1e6, comma ? "," : "");
}

static int cmd_stall(char **a) {
  const char *f = a[0], *dir = a[4];
  mode = !strcmp(a[1], "dsync") ? 1 : !strcmp(a[1], "nocache") ? 2 : 0;
  use_delta = !strcmp(a[2], "delta");
  int reps = atoi(a[3]);
  wfd = open(f, O_RDWR); rfd = open(f, O_RDONLY);
  if (wfd < 0 || rfd < 0) die("open");
  if (mode == 2) fcntl(wfd, F_NOCACHE, 1);
  struct stat st; fstat(wfd, &st);
  disk_blocks = (st.st_size + BS - 1) / BS;
  ranges(wfd, st.st_size);
  recs = malloc(maxrec * sizeof *recs);
  uint64_t win0[MAXD], win1[MAXD], del0[MAXD], del1[MAXD];
  double act_ms[MAXD], del_ms[MAXD], swap_us[MAXD], seal_ms[MAXD];
  long long dblocks[MAXD];
  char probe[1024], ref[1024], p[1024];
  snprintf(probe, sizeof probe, "%s/probe", dir); snprintf(ref, sizeof ref, "%s/ref-1", dir);
  unlink(probe); unlink(ref);
  if (reps > MAXD - 1) reps = MAXD - 1;
  pthread_t th; pthread_create(&th, 0, writer, 0);
  sleep(2);
  for (int r = 0; r < reps; r++) {
    if (!use_delta) {
      win0[r] = ns();
      if (clonefile(f, probe, 0)) die("clonefile");
      win1[r] = ns(); act_ms[r] = (win1[r] - win0[r]) / 1e6;
      usleep(500000);
      del0[r] = ns(); unlink(probe); del1[r] = ns(); del_ms[r] = (del1[r] - del0[r]) / 1e6;
    } else {
      delta_t *nd = delta_new(dir, r + 1), *old;
      win0[r] = ns();
      pthread_mutex_lock(&mu);
      uint64_t s0 = ns();
      old = cur; cur = nd;
      swap_us[r] = (ns() - s0) / 1e3;
      if (r == 0 && clonefile(f, ref, 0)) die("clonefile ref"); /* the writer waits on the mutex */
      pthread_mutex_unlock(&mu);
      win1[r] = ns(); act_ms[r] = (win1[r] - win0[r]) / 1e6;
      uint64_t z = ns();
      dblocks[r] = old ? old->blocks : 0;
      if (old) { fcntl(old->dfd, F_FULLFSYNC); fcntl(old->ifd, F_FULLFSYNC); close(old->dfd); close(old->ifd); free(old->bits); free(old); }
      seal_ms[r] = (ns() - z) / 1e6;
      del0[r] = del1[r] = 0;
    }
    usleep(r + 1 < reps ? 500000 : 2000000);
  }
  stop_w = 1; pthread_join(th, 0);
  long long last_blocks = 0;
  if (use_delta) {
    pthread_mutex_lock(&mu);
    if (cur) { last_blocks = cur->blocks; fcntl(cur->dfd, F_FULLFSYNC); close(cur->dfd); close(cur->ifd); free(cur->bits); free(cur); cur = 0; }
    pthread_mutex_unlock(&mu);
  }
  /* latencies: all, during a checkpoint action (overlapping its window), and in the 100 ms after */
  long long n = nrec;
  uint64_t *all = malloc(n * 8), *dur = malloc(n * 8), *aft = malloc(n * 8), *dd = malloc(n * 8);
  long long na = 0, nd = 0, nf = 0, ndd = 0;
  /* For a delta, the first moment also took the reference clonefile with the writer held: the
     writes that overlap it are left out of every figure (it is the check's cost, not the delta's). */
  uint64_t ex0 = use_delta ? win0[0] : 1, ex1 = use_delta ? win1[0] : 0;
  for (long long i = 0; i < n; i++) {
    uint64_t s = recs[i].t, e = s + recs[i].lat;
    if (s <= ex1 && e >= ex0) continue;
    all[na++] = recs[i].lat;
    int in = 0, af = 0, de = 0;
    for (int r = use_delta ? 1 : 0; r < reps; r++) {
      if (s <= win1[r] && e >= win0[r]) in = 1;
      else if (s > win1[r] && s < win1[r] + 100000000) af = 1;
      if (del1[r] && s <= del1[r] && e >= del0[r]) de = 1;
    }
    if (in) dur[nd++] = recs[i].lat;
    if (af) aft[nf++] = recs[i].lat;
    if (de) dd[ndd++] = recs[i].lat;
  }
  /* The writer's stall per checkpoint: its longest write from the checkpoint's start to 100 ms
     after its end (a write just after a clonefile can pay for it), or for a delta to the next
     moment (the copies before writes follow the moment). */
  double stall[MAXD];
  for (int r = 0; r < reps; r++) {
    uint64_t lo = win0[r], hi = use_delta ? (r + 1 < reps ? win0[r + 1] : win1[r] + 1000000000ULL) : win1[r] + 100000000ULL;
    uint64_t m = 0;
    for (long long i = 0; i < n; i++) {
      uint64_t s0 = recs[i].t, e0 = s0 + recs[i].lat;
      if (s0 <= hi && e0 >= lo && !(s0 <= ex1 && e0 >= ex0) && recs[i].lat > m) m = recs[i].lat;
    }
    stall[r] = m / 1e6;
  }
  printf("{\"mode\":\"%s\",\"action\":\"%s\",\"reps\":%d,\"extents\":%lld,\"data_bytes\":%lld,", a[1], a[2], reps,
         count_extents(wfd, st.st_size), total);
  printf("\"stall_per_checkpoint_ms\":[");
  for (int r = use_delta ? 1 : 0; r < reps; r++) printf("%s%.3f", r > (use_delta ? 1 : 0) ? "," : "", stall[r]);
  printf("],");
  pct("all", all, na, 1); pct("during", dur, nd, 1); pct("after_100ms", aft, nf, 1); pct("during_delete", dd, ndd, 1);
  printf("\"action_ms\":[");
  for (int r = 0; r < reps; r++) printf("%s%.3f", r ? "," : "", act_ms[r]);
  printf("],");
  if (!use_delta) {
    printf("\"delete_ms\":[");
    for (int r = 0; r < reps; r++) printf("%s%.3f", r ? "," : "", del_ms[r]);
    printf("]");
  } else {
    printf("\"swap_us\":["); for (int r = 0; r < reps; r++) printf("%s%.3f", r ? "," : "", swap_us[r]);
    printf("],\"seal_ms\":["); for (int r = 0; r < reps; r++) printf("%s%.3f", r ? "," : "", seal_ms[r]);
    printf("],\"delta_blocks\":["); for (int r = 1; r < reps; r++) printf("%s%lld", r > 1 ? "," : "", dblocks[r]);
    printf("%s%lld],\"hook_max_ms\":%.3f,\"hook_mean_us\":%.3f,\"cow_blocks\":%lld,", reps > 1 ? "," : "", last_blocks,
           hook_max / 1e6, n ? hook_sum / 1e3 / n : 0, (long long)cow_blocks);
    /* restore checkpoint 1: a clone of the live file with deltas 1..reps laid over it, oldest first */
    char out[1024]; snprintf(out, sizeof out, "%s/restored-1", dir); unlink(out);
    uint64_t t0 = ns();
    if (clonefile(f, out, 0)) die("clonefile restore");
    uint64_t t1 = ns();
    int ofd = open(out, O_RDWR);
    uint64_t *done = calloc((disk_blocks + 63) / 64, 8);
    long long wrote = 0; char blk[BS];
    for (int r = 1; r <= reps; r++) {
      snprintf(p, sizeof p, "%s/d-%d.idx", dir, r); int ifd = open(p, O_RDONLY);
      snprintf(p, sizeof p, "%s/d-%d.data", dir, r); int dfd = open(p, O_RDONLY);
      long long e[2];
      for (long long off = 0; pread(ifd, e, 16, off) == 16; off += 16) {
        if (done[e[0] / 64] & (1ULL << (e[0] % 64))) continue;
        done[e[0] / 64] |= 1ULL << (e[0] % 64);
        if (pread(dfd, blk, BS, e[1]) != BS || pwrite(ofd, blk, BS, e[0] * BS) != BS) die("restore io");
        wrote++;
      }
      close(ifd); close(dfd);
    }
    fsync(ofd);
    uint64_t t2 = ns();
    /* compare with the reference clone of moment 1 over the written ranges */
    int xfd = open(ref, O_RDONLY); long long diff = 0; size_t cb = 1 << 20;
    char *x = malloc(cb), *y = malloc(cb);
    for (long long i = 0; i < nr; i++)
      for (long long o = rs[i]; o < rs[i] + rl[i]; o += cb) {
        size_t m = (size_t)((rs[i] + rl[i] - o) < (long long)cb ? rs[i] + rl[i] - o : (long long)cb);
        if (pread(xfd, x, m, o) != (ssize_t)m || pread(ofd, y, m, o) != (ssize_t)m) die("compare read");
        if (memcmp(x, y, m)) diff++;
      }
    uint64_t t3 = ns();
    printf("\"restore\":{\"clone_ms\":%.3f,\"apply_ms\":%.3f,\"blocks\":%lld,\"compare_ms\":%.1f,\"mib_differing_from_reference\":%lld},",
           (t1 - t0) / 1e6, (t2 - t1) / 1e6, wrote, (t3 - t2) / 1e6, diff);
    close(ofd); close(xfd); unlink(out); unlink(ref);
    long long dbytes = 0;
    for (int r = 1; r <= reps; r++) {
      snprintf(p, sizeof p, "%s/d-%d.data", dir, r); struct stat s2; if (!stat(p, &s2)) dbytes += s2.st_size; unlink(p);
      snprintf(p, sizeof p, "%s/d-%d.idx", dir, r); if (!stat(p, &s2)) dbytes += s2.st_size; unlink(p);
    }
    printf("\"delta_bytes_total\":%lld", dbytes);
  }
  printf("}\n");
  return 0;
}

int main(int argc, char **argv) {
  if (argc >= 5 && !strcmp(argv[1], "fill")) return cmd_fill(argv + 2);
  if (argc >= 8 && !strcmp(argv[1], "frag")) return cmd_frag(argv + 2, argc - 2);
  if (argc >= 7 && !strcmp(argv[1], "stall")) return cmd_stall(argv + 2);
  if (argc >= 3 && !strcmp(argv[1], "extents")) {
    int fd = open(argv[2], O_RDONLY); struct stat st; fstat(fd, &st);
    uint64_t t = ns(); long long e = count_extents(fd, st.st_size);
    printf("{\"extents\":%lld,\"size\":%lld,\"allocated\":%lld,\"count_s\":%.3f}\n", e, (long long)st.st_size,
           (long long)st.st_blocks * 512, (ns() - t) / 1e9);
    return 0;
  }
  fprintf(stderr, "usage: see the comment at the top of fragbench.c\n");
  return 2;
}
