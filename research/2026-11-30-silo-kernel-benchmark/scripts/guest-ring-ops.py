#!/usr/bin/env python3
"""Runs inside the computer, as root: operations whose reports are known, on ext4 and on tmpfs.
Prints one JSON object: what each operation was, the process that did it, and the inode
number and generation it touched, with CLOCK_MONOTONIC brackets, for check-ring.py to compare
with the ring. Also turns on the jbd2 commit tracepoints (trace clock "mono", the ring's clock)
so that each record's transaction can be checked against when that transaction committed.
"""
import fcntl, json, mmap, os, shutil, socket, struct, subprocess, threading, time

FS_IOC_GETVERSION = 0x80087601
T = "/sys/kernel/tracing"


def mono():
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC)


def gen(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        buf = bytearray(8)
        fcntl.ioctl(fd, FS_IOC_GETVERSION, buf)
        return struct.unpack("<q", buf)[0] & 0xffffffff
    except OSError:
        return None
    finally:
        os.close(fd)


def ident(path):
    st = os.stat(path)
    return {"ino": st.st_ino, "gen": gen(path), "dev": st.st_dev}


def w(path, data):
    with open(f"{T}/{path}", "w") as f:
        f.write(data)


ops = []


def op(name, **kw):
    kw.update(op=name, tid=threading.get_native_id(), t=mono())
    ops.append(kw)


w("trace_clock", "mono")
w("trace", "")
w("events/jbd2/jbd2_start_commit/enable", "1")
w("events/jbd2/jbd2_end_commit/enable", "1")
w("tracing_on", "1")
t_start = mono()
for top in ("/home/silo/rt", "/dev/shm/rt"):
    shutil.rmtree(top, ignore_errors=True)
    os.makedirs(top)
    fs = "ext4" if top.startswith("/home") else "tmpfs"
    a = f"{top}/a"
    t0 = mono()
    fd = os.open(a, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
    for _ in range(1000):
        os.write(fd, b"x" * 100)
    os.close(fd)
    op("create_and_1000_writes", fs=fs, t0=t0, **ident(a))
    os.rename(a, f"{top}/b")
    op("rename", fs=fs, **ident(f"{top}/b"))
    os.link(f"{top}/b", f"{top}/c")
    op("link", fs=fs, **ident(f"{top}/c"))
    os.unlink(f"{top}/c")
    op("unlink", fs=fs, **ident(f"{top}/b"))
    os.truncate(f"{top}/b", 10)
    os.chmod(f"{top}/b", 0o600)
    op("truncate_and_chmod", fs=fs, **ident(f"{top}/b"))
    # Writes through a shared mapping, the last ones after the descriptor was closed.
    m = f"{top}/m"
    fd = os.open(m, os.O_CREAT | os.O_RDWR | os.O_TRUNC, 0o644)
    os.ftruncate(fd, 1 << 20)
    mm = mmap.mmap(fd, 1 << 20, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
    os.close(fd)
    for off in range(0, 1 << 20, 4096):
        mm[off] = 1
    mm.flush()
    for off in range(0, 1 << 20, 4096):
        mm[off] = 2
    mm.close()
    op("mmap_shared_256_pages_twice_after_close", fs=fs, **ident(m))
    # An unnamed file, then given a name.
    fd = os.open(top, os.O_TMPFILE | os.O_WRONLY, 0o600)
    os.write(fd, b"tmp")
    st = os.fstat(fd)
    os.link(f"/proc/self/fd/{fd}", f"{top}/t", follow_symlinks=True)
    os.close(fd)
    op("tmpfile_then_linkat", fs=fs, ino=st.st_ino, gen=gen(f"{top}/t"), dev=st.st_dev)
    # A rename over an existing name.
    with open(f"{top}/old", "w") as f:
        f.write("old")
    victim = ident(f"{top}/old")
    with open(f"{top}/new", "w") as f:
        f.write("new")
    os.rename(f"{top}/new", f"{top}/old")
    op("rename_over", fs=fs, victim=victim, **ident(f"{top}/old"))
# Writes over 12 seconds, one every 0.1 s: one report per jbd2 transaction, not 120.
p = "/home/silo/rt/slow"
fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
t0 = mono()
for _ in range(120):
    os.write(fd, b"y" * 10)
    time.sleep(0.1)
os.close(fd)
op("slow_writes_12s", fs="ext4", t0=t0, **ident(p))
# A socket connect, IPv4 and IPv6.
for fam, addr in ((socket.AF_INET, ("192.0.2.7", 9)), (socket.AF_INET6, ("2001:db8::7", 9))):
    s = socket.socket(fam, socket.SOCK_DGRAM)
    try:
        s.connect(addr)
        res = "ok"
    except OSError as e:  # no IPv6 route here: the hook runs before the protocol refuses
        res = e.strerror
    s.close()
    op("connect", addr=addr[0], port=addr[1], result=res)
# A child that executes a program which exits with 7.
r = subprocess.run(["/bin/sh", "-c", "exit 7"])
op("fork_exec_exit7", rc=r.returncode)
os.sync()
time.sleep(0.5)
t_end = mono()
w("tracing_on", "0")
commits = []
with open(f"{T}/trace") as f:
    for line in f:
        if "jbd2_start_commit" in line or "jbd2_end_commit" in line:
            parts = line.split()
            ts = next(float(x.rstrip(":")) for x in parts if x.rstrip(":").replace(".", "").isdigit() and "." in x)
            tid = int(parts[parts.index("transaction") + 1])
            dev = parts[parts.index("dev") + 1]
            commits.append({"ev": "start" if "start_commit" in line else "end", "ts": int(ts * 1e9), "tid": tid, "dev": dev})
w("events/jbd2/jbd2_start_commit/enable", "0")
w("events/jbd2/jbd2_end_commit/enable", "0")
print(json.dumps({"pid": os.getpid(), "t_start": t_start, "t_end": t_end, "ops": ops, "commits": commits}))
