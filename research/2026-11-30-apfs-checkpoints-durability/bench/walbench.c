/* walbench: what a write-ahead log's flush costs on this Mac's APFS, and whether an overwrite of
 * a preallocated log takes new space while an APFS clone shares it.
 *
 *   walbench DIR MODE RECORD_BYTES PER_FLUSH FLUSHES LAYOUT CLONE
 *     MODE        none | fsync | barrier (fcntl F_BARRIERFSYNC) | full (fcntl F_FULLFSYNC)
 *     PER_FLUSH   records written (pwrite, one after another) before each flush: 1 is one flush
 *                 per record, more is group commit
 *     LAYOUT      prealloc: the log is written in full with zeroes and flushed first, and the
 *                           records overwrite it from offset 0, as a log of fixed size;
 *                 fprealloc: the log's space is reserved with F_PREALLOCATE and ftruncate, never
 *                            written, and the records overwrite it;
 *                 append:   a new file, each record appended
 *     CLONE       1: clonefile(2) the log just before the run, as a checkpoint or a backup that
 *                 shares it; 0: no clone
 *
 * One JSON object: the latency of each group (its writes and its flush, which acknowledges all its
 * records), records and flushes a second, and, for the overwriting layouts, the share of the
 * overwritten 4 KiB blocks whose device address moved (F_LOG2PHYS_EXT before and after) and the
 * volume's free space before and after (statfs; other programs move it too).
 */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define BS 4096LL
static uint64_t ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void die(const char *m) { perror(m); exit(1); }
static int cmpu(const void *a, const void *b) { uint64_t x = *(uint64_t *)a, y = *(uint64_t *)b; return x < y ? -1 : x > y; }

static long long devoff(int fd, long long off) {
  struct log2phys l; memset(&l, 0, sizeof l);
  l.l2p_contigbytes = BS; l.l2p_devoffset = off;
  if (fcntl(fd, F_LOG2PHYS_EXT, &l) < 0) return -2;
  return l.l2p_devoffset;
}
static long long avail(const char *dir) {
  struct statfs s; sync(); usleep(300000);
  if (statfs(dir, &s)) die("statfs");
  return (long long)s.f_bavail * s.f_bsize;
}

int main(int argc, char **argv) {
  if (argc != 8) { fprintf(stderr, "usage: walbench DIR MODE RECORD_BYTES PER_FLUSH FLUSHES LAYOUT CLONE\n"); return 2; }
  const char *dir = argv[1], *mode = argv[2], *layout = argv[6];
  long long rec = atoll(argv[3]), per = atoll(argv[4]), flushes = atoll(argv[5]);
  int clone = atoi(argv[7]);
  int m = !strcmp(mode, "fsync") ? 1 : !strcmp(mode, "barrier") ? 2 : !strcmp(mode, "full") ? 3 : 0;
  int lay = !strcmp(layout, "prealloc") ? 1 : !strcmp(layout, "fprealloc") ? 2 : 0;
  long long bytes = rec * per * flushes;
  char path[1024], cpath[1024];
  snprintf(path, sizeof path, "%s/wal-%d.log", dir, getpid());
  snprintf(cpath, sizeof cpath, "%s.clone", path);
  unlink(path); unlink(cpath);
  int fd = open(path, O_RDWR | O_CREAT | O_TRUNC | (lay ? 0 : O_APPEND), 0600);
  if (fd < 0) die("open");
  char *buf = malloc(rec);
  for (long long i = 0; i < rec; i++) buf[i] = (char)(i * 131 + 7);
  if (lay == 1) {
    char *z = calloc(1, 1 << 20);
    for (long long o = 0; o < bytes; o += 1 << 20)
      if (pwrite(fd, z, (bytes - o) < (1 << 20) ? (size_t)(bytes - o) : (size_t)(1 << 20), o) < 0) die("prefill");
    free(z);
    if (fcntl(fd, F_FULLFSYNC)) die("F_FULLFSYNC");
  } else if (lay == 2) {
    fstore_t fs = {F_ALLOCATEALL, F_PEOFPOSMODE, 0, bytes, 0};
    if (fcntl(fd, F_PREALLOCATE, &fs) < 0) die("F_PREALLOCATE");
    if (ftruncate(fd, bytes)) die("ftruncate");
    if (fcntl(fd, F_FULLFSYNC)) die("F_FULLFSYNC");
  } else if (clone) {
    /* an appending log with history: 64 MiB already in it, which the clone shares */
    char *z = calloc(1, 1 << 20);
    for (int i = 0; i < 64; i++) if (write(fd, z, 1 << 20) < 0) die("history");
    free(z);
    if (fcntl(fd, F_FULLFSYNC)) die("F_FULLFSYNC");
  }
  if (clone && clonefile(path, cpath, 0)) die("clonefile");
  /* device addresses of the blocks the run will overwrite, sampled every 16th block */
  long long nsamp = lay ? (bytes / BS + 15) / 16 : 0;
  long long *before = nsamp ? malloc(nsamp * 8) : 0;
  for (long long i = 0; i < nsamp; i++) before[i] = devoff(fd, i * 16 * BS);
  long long a0 = lay ? avail(dir) : 0;

  uint64_t *lat = malloc(flushes * 8);
  long long off = 0;
  uint64_t t0 = ns();
  for (long long f = 0; f < flushes; f++) {
    uint64_t t = ns();
    for (long long r = 0; r < per; r++) {
      ((uint64_t *)buf)[0] = f * per + r;
      if ((lay ? pwrite(fd, buf, rec, off) : write(fd, buf, rec)) != rec) die("write");
      off += rec;
    }
    int rc = 0;
    if (m == 1) rc = fsync(fd);
    else if (m == 2) rc = fcntl(fd, F_BARRIERFSYNC);
    else if (m == 3) rc = fcntl(fd, F_FULLFSYNC);
    if (rc) die(mode);
    lat[f] = ns() - t;
  }
  double el = (ns() - t0) / 1e9;
  long long moved = 0, unmapped = 0;
  if (nsamp) {
    if (fcntl(fd, F_FULLFSYNC)) die("F_FULLFSYNC");
    for (long long i = 0; i < nsamp; i++) {
      long long d = devoff(fd, i * 16 * BS);
      if (before[i] < 0 || d < 0) unmapped++;
      else if (d != before[i]) moved++;
    }
  }
  long long a1 = lay ? avail(dir) : 0;
  qsort(lat, flushes, 8, cmpu);
  printf("{\"mode\":\"%s\",\"record_bytes\":%lld,\"per_flush\":%lld,\"flushes\":%lld,\"layout\":\"%s\",\"clone\":%d,"
         "\"p50_ms\":%.3f,\"p95_ms\":%.3f,\"p99_ms\":%.3f,\"max_ms\":%.3f,\"records_per_s\":%.1f,\"flushes_per_s\":%.1f,"
         "\"mib_per_s\":%.1f",
         mode, rec, per, flushes, layout, clone, lat[flushes / 2] / 1e6, lat[(long long)(flushes * 0.95)] / 1e6,
         lat[(long long)(flushes * 0.99)] / 1e6, lat[flushes - 1] / 1e6, flushes * per / el, flushes / el,
         bytes / el / 1048576.0);
  if (nsamp)
    printf(",\"sampled_blocks\":%lld,\"moved\":%lld,\"unmapped\":%lld,\"moved_fraction\":%.3f,\"free_space_drop_mib\":%.1f,\"log_mib\":%.1f",
           nsamp, moved, unmapped, nsamp > unmapped ? (double)moved / (nsamp - unmapped) : 0, (a0 - a1) / 1048576.0,
           bytes / 1048576.0);
  printf("}\n");
  close(fd); unlink(path); unlink(cpath);
  return 0;
}
