#!/usr/bin/env python3
"""The part of Silo's helper that owns a computer's network link, three ways (#390, #425):

  pair      a socketpair: one end to libkrun (sbnet --net gramfd:N), the other inherited by
            gvproxy (-listen-vfkit fd://M, gvproxy-fd.patch). The helper keeps a copy of
            gvproxy's end and hands the same end to the next gvproxy.
  repoint   the helper makes libkrun's datagram socket itself, connects it to gvproxy's socket and
            says VFKT, hands it to libkrun (gramfd:N) and keeps a copy; after a new gvproxy is up
            it connects its copy again and says VFKT once. Stock gvproxy, no patch.
  stream    a stream socketpair to libkrun (streamfd:N); gvproxy has no fd:// for -listen-qemu, so
            this only shows whether libkrun takes the stream end.

usage: linkhelper.py MODE VMDIR GVBIN MTU [--no-bufs] [--gap S] -- GVFLAGS... -- SBNET-ARGS...
Control: write "restart" to VMDIR/ctl (a FIFO): gvproxy is killed with SIGKILL and started again
after --gap seconds; the helper logs epoch times of each kill and start to VMDIR/link.log.
"""
import os
import signal
import socket
import subprocess
import sys
import time

mode, vm, gvbin, mtu = sys.argv[1:5]
rest = sys.argv[5:]
bufs = "--no-bufs" not in rest
gap = 1.0
if "--gap" in rest:
    gap = float(rest[rest.index("--gap") + 1])
i = rest.index("--")
j = rest.index("--", i + 1)
gvflags, sbargs = rest[i + 1:j], rest[j + 1:]
log = open(f"{vm}/link.log", "a", buffering=1)


def note(s):
    log.write(f"{time.time():.3f} {s}\n")


# On macOS the send buffer of a datagram socket is also the largest datagram it can send
# (net.local.dgram.maxdgram, 2048 by default). libkrun sets it on a socket it opens itself
# (65550) but not on one it is handed, so the helper sets it here, as libkrun would.
def size(s, snd, rcv):
    if bufs:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, snd)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcv)


gvsock = f"{vm}/gv.sock"
if mode == "pair":
    kr, gv = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
    size(kr, 65550, 7 << 20)
    size(gv, 1 << 20, 4 << 20)
elif mode == "stream":
    kr, gv = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
elif mode == "repoint":
    kr = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    local = f"{vm}/kr.sock"
    if os.path.exists(local):
        os.unlink(local)
    kr.bind(local)
    size(kr, 65550, 7 << 20)
    gv = None
else:
    sys.exit(f"mode {mode}")
os.set_inheritable(kr.fileno(), True)
if gv is not None:
    os.set_inheritable(gv.fileno(), True)

gvp = None


def start_gv():
    global gvp
    if mode == "pair":
        listen = ["-listen-vfkit", f"fd://{gv.fileno()}"]
        fds = [gv.fileno()]
    elif mode == "repoint":
        if os.path.exists(gvsock):
            os.unlink(gvsock)
        listen = ["-listen-vfkit", f"unixgram://{gvsock}"]
        fds = []
    else:
        listen = ["-listen-qemu", f"unix://{gvsock}"]
        fds = []
    out = open(f"{vm}/gvproxy.out", "a")
    gvp = subprocess.Popen([gvbin, *listen, "-mtu", mtu, "-ssh-port", "-1", "-log-file", f"{vm}/gvproxy.log",
                            *gvflags], pass_fds=fds, stdout=out, stderr=out)
    open(f"{vm}/gvproxy.pid", "w").write(str(gvp.pid))
    if mode == "repoint":
        for _ in range(200):
            if os.path.exists(gvsock):
                break
            time.sleep(0.01)
        kr.connect(gvsock)
        kr.send(b"VFKT")
    note(f"gvproxy-started pid={gvp.pid}")


start_gv()
net = {"pair": "gramfd", "repoint": "gramfd", "stream": "streamfd"}[mode] + f":{kr.fileno()}"
sb = subprocess.Popen([*sbargs, "--net", net], pass_fds=[kr.fileno()])
open(f"{vm}/krun.pid", "w").write(str(sb.pid))
note(f"sbnet-started pid={sb.pid} net={net} bufs={bufs}")

ctl = f"{vm}/ctl"
if os.path.exists(ctl):
    os.unlink(ctl)
os.mkfifo(ctl)
signal.signal(signal.SIGTERM, lambda *_: (gvp.kill(), sb.kill(), sys.exit(0)))
while sb.poll() is None:
    fd = os.open(ctl, os.O_RDONLY | os.O_NONBLOCK)
    data = b""
    while sb.poll() is None and not data:
        try:
            data = os.read(fd, 64)
        except BlockingIOError:
            pass
        if not data:
            time.sleep(0.02)
    os.close(fd)
    if b"restart" in data:
        gvp.kill()
        gvp.wait()
        note("gvproxy-killed")
        time.sleep(gap)
        start_gv()
gvp.kill()
note("sbnet-exited")
