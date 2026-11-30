#!/usr/bin/env python3
"""Operation-to-fact delay on a running benchmark computer: the guest does one operation and
says when (its clock), and the host waits for the fact naming it in facts.jsonl (host clock).
The guest's clock is put on the host's by the ssh round trip with the smallest delay.

    latency.py NAME ARM OUT.jsonl [N]

Cases, N times each with a random pause of 0 to 5 s before (so the operation falls anywhere in
the commit interval): create, unlink, rename (left to the commit timer); create then fsync;
git commit; then fewer of the slow ones: a buffered overwrite in place, an overwrite then sync,
an mmap write without msync, an mmap write with msync.
"""
import json, os, random, subprocess, sys, time

B = "/tmp/sjb"
name, arm, out = sys.argv[1], sys.argv[2], sys.argv[3]
N = int(sys.argv[4]) if len(sys.argv) > 4 else 10
V = f"{B}/vm/{name}"
FACTS = f"{V}/out/facts.jsonl"
KEY = f"{B}/key/id"

def ssh(cmd):
    return subprocess.run(
        ["ssh", "-F", "/dev/null", "-q", "-i", KEY, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
         "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "ControlMaster=auto",
         "-o", f"ControlPath={V}/cm.sock", "-o", "ControlPersist=600", "-o", f"ProxyCommand=nc -U {V}/ssh.sock",
         "silo@bench", cmd], capture_output=True, text=True, check=True).stdout

def offset():
    best = None
    for _ in range(15):
        h0 = time.time_ns()
        g = int(ssh("date +%s%N").strip())
        h1 = time.time_ns()
        if best is None or h1 - h0 < best[0]:
            best = (h1 - h0, g - (h0 + h1) // 2)
    return best

class Tail:
    def __init__(self):
        self.f = open(FACTS)
        self.f.seek(0, 2)
        self.buf = ""

    def wait(self, pred, timeout):
        end = time.time() + timeout
        while time.time() < end:
            chunk = self.f.read()
            if chunk:
                self.buf += chunk
                *lines, self.buf = self.buf.split("\n")
                for l in lines:
                    if l and pred(json.loads(l)):
                        return json.loads(l)
            else:
                time.sleep(0.01)
        return None

rtt, off = offset()
print(f"clock: guest - host = {off / 1e6:.1f} ms, ssh round trip {rtt / 1e6:.1f} ms")
ssh("rm -rf ~/lat && mkdir -p ~/lat && cd ~/lat && git init -q repo && cd repo && git -c user.name=bench -c user.email=bench@localhost commit -q --allow-empty -m 0 && sync")
for i in range(N + 4):
    ssh(f"printf 'content %04d\\n' {i} > ~/lat/u{i} && printf 'content %04d\\n' {i} > ~/lat/r{i} && printf 'x%.0s' $(seq 4096) > ~/lat/w{i}")
ssh("sync")
time.sleep(6)
P = "/home/silo/lat/"
cases = [
    ("create", lambda i: f": > ~/lat/c{i}", lambda f, i: f["op"] == "create" and f["path"] == f"{P}c{i}", N, 30),
    ("unlink", lambda i: f"rm ~/lat/u{i}", lambda f, i: f["op"] == "delete" and f["path"] == f"{P}u{i}", N, 30),
    ("rename", lambda i: f"mv ~/lat/r{i} ~/lat/r{i}.moved", lambda f, i: f["op"] == "rename" and f["path"] == f"{P}r{i}.moved", N, 30),
    ("create+fsync", lambda i: f"python3 -c 'import os; fd = os.open(os.path.expanduser(\"~/lat/s{i}\"), os.O_CREAT | os.O_WRONLY); os.write(fd, b\"x\"); os.fsync(fd)'",
        lambda f, i: f["op"] == "create" and f["path"] == f"{P}s{i}", N, 30),
    ("git commit", lambda i: f"cd ~/lat/repo && echo {i} > f && git add f && git -c user.name=bench -c user.email=bench@localhost commit -q -m {i}",
        lambda f, i: f["path"].startswith(f"{P}repo/.git/refs/heads/") and f["op"] in ("rename", "create", "change"), N, 30),
    ("overwrite, no sync", lambda i: f"printf 'y' | dd of=$HOME/lat/w{i} bs=1 seek=100 conv=notrunc status=none",
        lambda f, i: f["path"] == f"{P}w{i}" and f["op"] in ("write", "change"), 3, 60),
    ("overwrite + sync", lambda i: f"printf 'z' | dd of=$HOME/lat/w{i+3} bs=1 seek=200 conv=notrunc status=none && sync",
        lambda f, i: f["path"] == f"{P}w{i+3}" and f["op"] in ("write", "change"), 3, 30),
    ("mmap, no msync", lambda i: f"python3 -c 'import mmap, os; f = open(os.path.expanduser(\"~/lat/u{N}\"), \"r+b\"); m = mmap.mmap(f.fileno(), 0); m[0:1] = b\"M\"; m.close() if False else None; import time; time.sleep(0.2)'",
        lambda f, i: f["path"] == f"{P}u{N}" and f["op"] in ("write", "change"), 1, 60),
    ("mmap + msync", lambda i: f"python3 -c 'import mmap, os; f = open(os.path.expanduser(\"~/lat/u{N+1}\"), \"r+b\"); m = mmap.mmap(f.fileno(), 0); m[0:1] = b\"N\"; m.flush()'",
        lambda f, i: f["path"] == f"{P}u{N+1}" and f["op"] in ("write", "change"), 1, 30),
]
results = []
with open(out, "a") as o:
    for cname, cmd, pred, n, timeout in cases:
        lat = []
        for i in range(n):
            time.sleep(random.uniform(0, 5))
            tail = Tail()
            t_guest = int(ssh(f"t=$(date +%s%N); {cmd(i)}; echo $t").strip().splitlines()[-1])
            f = tail.wait(lambda f: "path" in f and pred(f, i), timeout)
            t_op = t_guest - off
            d = (f["t"] - t_op) / 1e9 if f else None
            # For a write in place, the first fact is usually the time change at the next commit;
            # the write itself is seen when its block reaches the disk.
            dw = None
            if f and cname.startswith(("overwrite", "mmap")):
                fw = f if f["op"] == "write" else tail.wait(lambda g: g.get("path") == f["path"] and g["op"] == "write", timeout)
                dw = (fw["t"] - t_op) / 1e9 if fw else None
            lat.append((d, dw))
            o.write(json.dumps({"arm": arm, "case": cname, "i": i, "delay_s": d, "fact": f["op"] if f else None, "write_delay_s": dw}) + "\n")
        got = sorted(x[0] for x in lat if x[0] is not None)
        gw = sorted(x[1] for x in lat if x[1] is not None)
        miss = sum(x[0] is None for x in lat)
        if got:
            line = f"{cname:<20} n={len(lat)} first fact: median {got[len(got) // 2]:.3f} s  min {got[0]:.3f}  max {got[-1]:.3f}" + (f"  missed {miss}" if miss else "")
            if gw:
                line += f" | write fact: median {gw[len(gw) // 2]:.3f} s  max {gw[-1]:.3f}"
            print(line)
        else:
            print(f"{cname:<20} n={len(lat)} no fact within {timeout} s")
