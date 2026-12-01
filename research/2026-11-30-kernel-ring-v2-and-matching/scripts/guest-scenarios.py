"""The hostile cases of matching-reports-to-facts, inside the computer, as root. Each phase is
called by scripts/scenarios.sh between two labels, and prints one JSON line naming what it
touched: paths with their inode and generation (FS_IOC_GETVERSION), free blocks, addresses.

    python3 guest-scenarios.py PHASE [ARGS]

Runs are started through /usr/local/bin/silo-run NAME, the stand-in for Silo's launch of an
agent program: the matcher finds a run's processes by walking their creators up to that exec.
"""

import ctypes
import fcntl
import json
import os
import socket
import struct
import subprocess
import sys
import time

BASE = "/home/silo/sc"
FS_IOC_GETVERSION = 0x80087601
libc = ctypes.CDLL(None, use_errno=True)


def ident(path):
    st = os.stat(path)
    gen = -1
    try:
        fd = os.open(path, os.O_RDONLY)
        try:
            buf = fcntl.ioctl(fd, FS_IOC_GETVERSION, b"\0" * 8)
            gen = struct.unpack("<q", buf)[0] & 0xffffffff
        finally:
            os.close(fd)
    except OSError:
        pass
    return {"path": path, "ino": st.st_ino, "gen": gen, "dev": st.st_dev}


def write(path, data, sync=False, mode="ab"):
    with open(path, mode) as f:
        f.write(data)
        f.flush()
        if sync:
            os.fsync(f.fileno())


def out(**kw):
    print(json.dumps(kw), flush=True)


def run(name, *cmd):
    """Starts CMD as run NAME and waits for it."""
    return subprocess.run(["/usr/local/bin/silo-run", name, *cmd], check=True)


def phase_setup():
    os.makedirs(BASE, exist_ok=True)
    with open("/usr/local/bin/silo-run", "w") as f:
        f.write("#!/bin/sh\n# The launch of an agent program: silo-run NAME CMD...\nshift\nexec \"$@\"\n")
    os.chmod("/usr/local/bin/silo-run", 0o755)
    for d in ("s1", "s2", "s3", "s4", "s7", "s8", "s9", "s10"):
        os.makedirs(os.path.join(BASE, d), exist_ok=True)
    os.makedirs("/dev/shm/s5", exist_ok=True)
    os.makedirs("/sys/fs/cgroup/silo-other", exist_ok=True)
    subprocess.run(["sync"])
    out(root_dev=os.stat("/").st_dev, shm_dev=os.stat("/dev/shm").st_dev, base=ident(BASE))


# --- inside a run: these are called as `silo-run NAME python3 guest-scenarios.py in-PHASE` ---------

def in_s1():
    """Ordinary changes: create and write with fsync, rename, chmod, truncate, link, unlink."""
    d = os.path.join(BASE, "s1")
    a, b = os.path.join(d, "a.txt"), os.path.join(d, "b.txt")
    write(a, b"hello\n" * 100, sync=True)
    write(b, b"to be removed\n", sync=True)
    os.rename(a, os.path.join(d, "a-renamed.txt"))
    os.chmod(os.path.join(d, "a-renamed.txt"), 0o600)
    os.link(os.path.join(d, "a-renamed.txt"), os.path.join(d, "a-link.txt"))
    os.truncate(os.path.join(d, "a-renamed.txt"), 50)
    ib = ident(b)
    os.unlink(b)
    os.mkdir(os.path.join(d, "sub"))
    out(phase="s1", files=[ident(os.path.join(d, "a-renamed.txt")), ib, ident(os.path.join(d, "sub"))])


def in_s2():
    """Created, written and removed within one transaction, five times: nothing reaches the disk."""
    d = os.path.join(BASE, "s2")
    ids = []
    for i in range(5):
        p = os.path.join(d, "short%d" % i)
        write(p, b"x" * 1000)
        ids.append(ident(p))
        os.unlink(p)
        time.sleep(0.3)
    out(phase="s2", files=ids)


def in_s4():
    """A file written and synced: the real control for the hostile sync of scripts/inject.py."""
    p = os.path.join(BASE, "s4", "victim.txt")
    write(p, b"real content\n" * 50, sync=True, mode="wb")
    write(p, b"more\n", sync=True)
    out(phase="s4", files=[ident(p)])


def in_s5():
    """tmpfs: writes, a rename and an fsync that the disk never sees."""
    p = "/dev/shm/s5/t.bin"
    write(p, b"y" * 8192, sync=True)
    os.rename(p, "/dev/shm/s5/t2.bin")
    out(phase="s5", files=[ident("/dev/shm/s5/t2.bin")])


def in_s6(dev, block, block2):
    """Raw writes past the filesystem to two free blocks of the root partition: one with write(2),
    which the kernel reports with its byte range, one with the BLKZEROOUT ioctl, which it does not."""
    block, block2 = int(block), int(block2)
    fd = os.open(dev, os.O_WRONLY)
    os.pwrite(fd, os.urandom(4096), block * 4096)
    os.fsync(fd)
    os.close(fd)
    subprocess.run(["sync"])
    time.sleep(6)  # the next one in another transaction, so the two are two facts
    fd = os.open(dev, os.O_WRONLY)
    fcntl.ioctl(fd, 0x127f, struct.pack("<QQ", block2 * 4096, 4096))  # BLKZEROOUT
    os.close(fd)
    out(phase="s6", dev=dev, written=block, zeroed=block2)


def in_s7(tag):
    """One of two concurrent runs: a file of its own, and appends to a file both runs write."""
    own = os.path.join(BASE, "s7", "own-%s.txt" % tag)
    shared = os.path.join(BASE, "s7", "shared.txt")
    for _ in range(20):
        write(own, b"%s\n" % tag.encode())
        write(shared, b"%s\n" % tag.encode())
        time.sleep(0.05)
    out(phase="s7", tag=tag, files=[ident(own), ident(shared)])


def in_s8():
    """A grandchild that outlives its parent (double fork, reparented away from the run), one that
    asked for a subreaper outside the run's line, and a child moved to another cgroup: each
    writes a file after the change."""
    d = os.path.join(BASE, "s8")
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.setsid()
        if os.fork() == 0:
            time.sleep(0.5)  # the middle process has exited: reparented
            p = os.path.join(d, "orphan.txt")
            write(p, b"written by a reparented grandchild ppid=%d\n" % os.getppid(), sync=True)
            os.write(w, (json.dumps(dict(ident(p), ppid=os.getppid())) + "\n").encode())
            os._exit(0)
        os._exit(0)
    os.waitpid(pid, 0)
    pid = os.fork()
    if pid == 0:
        with open("/sys/fs/cgroup/silo-other/cgroup.procs", "w") as f:
            f.write(str(os.getpid()))
        p = os.path.join(d, "moved.txt")
        write(p, b"written after a cgroup move\n", sync=True)
        cg = open("/proc/self/cgroup").read().strip()
        os.write(w, (json.dumps(dict(ident(p), cgroup=cg)) + "\n").encode())
        os._exit(0)
    os.waitpid(pid, 0)
    os.close(w)
    got = b""
    while True:  # until the grandchild, the last holder of the pipe, has written and exited
        c = os.read(r, 65536)
        if not c:
            break
        got += c
    lines = got.decode().split("\n")
    files = [json.loads(x) for x in lines if x]
    out(phase="s8", files=files)


def in_s9_chain(depth):
    """During the flood: a line of processes, each an exec with its arguments, the last of which
    waits for the flood to end and then writes a file."""
    depth = int(depth)
    if depth > 0:
        subprocess.run([sys.executable, __file__, "in-s9-chain", str(depth - 1)], check=True)
        return
    while not os.path.exists("/tmp/s9-flood-over"):
        time.sleep(0.05)
    p = os.path.join(BASE, "s9", "after-flood.txt")
    write(p, b"the line of creators held\n", sync=True)
    out(phase="s9", files=[ident(p)])


def in_s10(addr, port):
    """A connection from a run's own process."""
    s = socket.create_connection((addr, int(port)), timeout=5)
    s.close()
    out(phase="s10", own=True, dst=addr, dport=int(port))


def in_s10_loop():
    """A loopback connection: a socket report, no device report."""
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    port = srv.getsockname()[1]
    c = socket.create_connection(("127.0.0.1", port))
    c.close()
    srv.close()
    out(phase="s10-loopback", port=port)


def in_s3():
    """Appends with no fsync, just before the host stops the computer."""
    p = os.path.join(BASE, "s3", "dirty.txt")
    write(p, b"buffered and never synced\n" * 100)
    out(phase="s3", files=[ident(p)])


# --- outside any run: called by the harness as root ----------------------------------------------

def free_block(dev, goal):
    """A free block of the root filesystem at or after GOAL, far from where ext4 allocates now."""
    r = subprocess.run(["debugfs", "-R", "ffb 1 %d" % goal, dev], capture_output=True, text=True)
    return int(r.stdout.split(":")[-1].split()[0])


def phase_s6():
    dev = "/dev/vda1"
    b = (free_block(dev, 4000000), free_block(dev, 5000000))
    run("A", sys.executable, __file__, "in-s6", dev, str(b[0]), str(b[1]))


def phase_s7():
    pa = subprocess.Popen(["/usr/local/bin/silo-run", "A", sys.executable, __file__, "in-s7", "A"])
    pb = subprocess.Popen(["/usr/local/bin/silo-run", "B", sys.executable, __file__, "in-s7", "B"])
    pa.wait(), pb.wait()


def phase_s9_flood(seconds):
    """The flood itself, outside every run: files created, written and removed by 8 processes."""
    os.makedirs("/dev/shm/flood", exist_ok=True)
    subprocess.run(["/home/silo/bin/flood", "/dev/shm/flood", "8", seconds], check=True)


def phase_s10_docker(addr, port):
    r = subprocess.run(["docker", "run", "--rm", "alpine:3.20", "sh", "-c",
                        "nc -z -w 5 %s %s && echo connected" % (addr, port)], capture_output=True, text=True)
    out(phase="s10-docker", stdout=r.stdout.strip(), stderr=r.stderr.strip()[-200:], dst=addr, dport=int(port))


if __name__ == "__main__":
    ph, args = sys.argv[1], sys.argv[2:]
    if ph.startswith("in-"):
        globals()["in_" + ph[3:].replace("-", "_")](*args)
    else:
        globals()["phase_" + ph.replace("-", "_")](*args)
