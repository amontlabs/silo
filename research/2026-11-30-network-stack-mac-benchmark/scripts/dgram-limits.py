#!/usr/bin/env python3
"""macOS AF_UNIX SOCK_DGRAM limits: the buffers a socket gets and the largest datagram it sends,
with the defaults and with the sizes libkrun (65550 send, 7 MiB receive) and gvproxy (1 MiB send,
4 MiB receive) ask for. Prints one line per setting."""
import os, socket, subprocess

def largest(a, b):
    lo, hi = 0, 1 << 22
    while lo < hi:
        m = (lo + hi + 1) // 2
        try:
            a.send(b"x" * m); b.recv(m + 1); lo = m
        except OSError:
            hi = m - 1
    return lo

print(subprocess.run(["sysctl", "net.local.dgram.maxdgram", "net.local.dgram.recvspace", "kern.ipc.maxsockbuf"],
                     capture_output=True, text=True).stdout.strip().replace("\n", "; "))
for label, snd, rcv in [("defaults", None, None), ("libkrun's own socket (65550 / 7 MiB)", 65550, 7 << 20),
                        ("gvproxy's vfkit socket (1 MiB / 4 MiB)", 1 << 20, 4 << 20), ("8 MiB / 8 MiB", 8 << 20, 8 << 20)]:
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
    err = ""
    for s in (a, b):
        try:
            if snd: s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, snd)
            if rcv: s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcv)
        except OSError as e:
            err = f" setsockopt: {e.strerror}"
    a.settimeout(0.2); b.settimeout(0.2)
    got = (a.getsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF), a.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF))
    # How many 1514-byte and 65534-byte frames queue before the sender gets ENOBUFS.
    def queued(n):
        k = 0
        a.setblocking(False)
        try:
            while k < 100000:
                a.send(b"y" * n); k += 1
        except OSError as e:
            pass
        b.setblocking(False)
        try:
            while True: b.recv(1 << 17)
        except OSError:
            pass
        a.settimeout(0.2); b.settimeout(0.2)
        return k
    print(f"{label}: SO_SNDBUF={got[0]} SO_RCVBUF={got[1]} largest datagram={largest(a, b)} "
          f"frames queued before ENOBUFS: 1514 B x{queued(1514)}, 65534 B x{queued(65534)}{err}")
