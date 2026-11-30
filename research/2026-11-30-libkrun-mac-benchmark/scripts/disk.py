"""The two disk microbenchmarks, the same code in the computer (Linux) and on the Mac (APFS).

    python3 -I disk.py seq DIR MODE      1 GiB in 1 MiB writes, then one sync
    python3 -I disk.py rand4k DIR MODE   2,000 random 4 KiB writes, each synced
    python3 -I disk.py prep DIR          the 256 MiB file rand4k writes into, written and synced

MODE says how the writes bypass the cache and how they are synced:
  Linux: direct (O_DIRECT, then fsync) for seq; dsync (O_DSYNC) for rand4k.
  macOS: nocache-fsync / nocache-fullfsync (F_NOCACHE, then fsync or F_FULLFSYNC) for seq;
         fsync / fullfsync (after each write) for rand4k.
Prints one JSON line: seconds, MB/s or writes/s. Data is random, so nothing below can skip it.
"""
import json, mmap, os, sys, time

F_NOCACHE, F_FULLFSYNC = 48, 51
what, d, mode = sys.argv[1], sys.argv[2], (sys.argv[3] if len(sys.argv) > 3 else "")
MiB = 1 << 20


def sync(fd):
    if mode.endswith("fullfsync"):
        import fcntl
        fcntl.fcntl(fd, F_FULLFSYNC)
    else:
        os.fsync(fd)


if what == "prep":
    p = os.path.join(d, "rnd")
    with open(p, "wb") as f:
        for _ in range(256):
            f.write(os.urandom(MiB))
        f.flush(); os.fsync(f.fileno())
    print(json.dumps({"prep": p}))
elif what == "seq":
    p = os.path.join(d, "seq")
    if os.path.exists(p):
        os.unlink(p)
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
    if mode == "direct":
        flags |= os.O_DIRECT
    buf = mmap.mmap(-1, MiB)  # page-aligned, as O_DIRECT needs
    buf.write(os.urandom(MiB))
    fd = os.open(p, flags, 0o644)
    if mode.startswith("nocache"):
        import fcntl
        fcntl.fcntl(fd, F_NOCACHE, 1)
    t = time.monotonic()
    for _ in range(1024):
        os.write(fd, buf)
    sync(fd)
    el = time.monotonic() - t
    os.close(fd); os.unlink(p)
    print(json.dumps({"bench": "seq", "mode": mode, "s": round(el, 4), "MBps": round(1024 / el, 1)}))
elif what == "rand4k":
    p = os.path.join(d, "rnd")
    flags = os.O_RDWR
    if mode == "dsync":
        flags |= os.O_DSYNC
    fd = os.open(p, flags)
    blocks = [os.urandom(4096) for _ in range(16)]
    n = 2000
    lat = []
    t = time.monotonic()
    for i in range(n):
        a = time.monotonic()
        os.pwrite(fd, blocks[i % 16], (i * 7919 % 65536) * 4096)
        if mode != "dsync":
            sync(fd)
        lat.append(time.monotonic() - a)
    el = time.monotonic() - t
    os.close(fd)
    lat.sort()
    print(json.dumps({"bench": "rand4k", "mode": mode, "s": round(el, 4), "wps": round(n / el, 1),
                      "lat_p50_us": round(lat[n // 2] * 1e6, 1), "lat_p99_us": round(lat[int(n * 0.99)] * 1e6, 1)}))
else:
    sys.exit("unknown " + what)
