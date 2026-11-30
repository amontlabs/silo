#!/usr/bin/env python3
"""Busy time in a macOS `sample` file, by kind: the top-of-stack counts with the idle waits taken
out, grouped into system calls, copies, Go's runtime, gVisor, libkrun, and the computer's own
code (hv_trap: a vCPU running the guest).
usage: profile-summary.py FILE.txt[.gz]..."""
import gzip
import re
import sys

IDLE = {"__psynch_cvwait", "__semwait_signal", "kevent", "semaphore_wait_trap", "__ulock_wait2",
        "__psynch_mutexwait", "__select", "mach_msg2_trap", "__workq_kernreturn", "__sigsuspend_nocancel"}
SYSCALLS = {"read", "write", "__sendto", "__recvfrom", "__sendmsg", "__recvmsg", "writev", "readv",
            "__psynch_cvsignal", "__ulock_wake", "mach_absolute_time", "__connect", "__close_nocancel"}


def kind(fn):
    if fn == "hv_trap" or fn.startswith("HvCore"):
        return "the computer (vCPU in guest, hv_trap)"
    if fn in SYSCALLS:
        return "system calls"
    if "memmove" in fn or "memclr" in fn or "memcpy" in fn:
        return "copies"
    if fn.startswith("gvisor.dev/"):
        return "gVisor"
    if fn.startswith("runtime.") or fn.startswith("sync."):
        return "Go runtime"
    if "krun" in fn or "virtio" in fn:
        return "libkrun"
    return "other"


for path in sys.argv[1:]:
    op = gzip.open if path.endswith(".gz") else open
    text = op(path, "rt", errors="replace").read()
    part = text.split("Sort by top of stack", 1)[-1].split("Binary Images", 1)[0]
    rows = []
    for line in part.splitlines()[1:]:
        m = re.match(r"\s+(.+?)\s+\(in [^)]+\)\s+(\d+)\s*$", line)
        if m:
            rows.append((m.group(1), int(m.group(2))))
    busy = [(f, n) for f, n in rows if f not in IDLE]
    total = sum(n for _, n in busy) or 1
    groups = {}
    for f, n in busy:
        groups[kind(f)] = groups.get(kind(f), 0) + n
    print(f"== {path.rsplit('/', 1)[-1]}: {total} busy samples (1 ms each, all threads)")
    for k, n in sorted(groups.items(), key=lambda kv: -kv[1]):
        print(f"   {k:40s} {n:6d}  {100 * n / total:5.1f}%")
    print("   top: " + "; ".join(f"{f} {n}" for f, n in sorted(busy, key=lambda x: -x[1])[:6]))
