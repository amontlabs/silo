#!/usr/bin/env python3
"""Inside the computer, during restarts of gvproxy: every 50 ms a new TCP connection to the
bench's connection server (send one byte, read it back, 300 ms timeout), and one connection opened
at the start that does a 1-byte round trip every 500 ms. Prints JSON lines with epoch times:
transitions of the new-connection probe, and what happened to the long-lived connection.

usage: guest-probe.py HOST CONNPORT RRPORT SECONDS
"""
import json
import socket
import sys
import threading
import time

host, cport, rport, secs = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4])
end = time.time() + secs
lock = threading.Lock()


def out(**d):
    with lock:
        print(json.dumps(d), flush=True)


def one():
    s = socket.socket()
    s.settimeout(0.3)
    try:
        s.connect((host, cport))
        s.sendall(b"x")
        return s.recv(1) == b"x"
    except OSError:
        return False
    finally:
        s.close()


def longlived():
    try:
        s = socket.create_connection((host, rport), 2)
    except OSError as e:
        out(kind="long", event="open-failed", err=str(e), t=time.time())
        return
    out(kind="long", event="open", t=time.time())
    while time.time() < end:
        s.settimeout(2.0)
        try:
            s.sendall(b"p")
            if s.recv(1) != b"p":
                out(kind="long", event="closed", t=time.time())
                return
        except socket.timeout:
            out(kind="long", event="silent-2s", t=time.time())
        except OSError as e:
            out(kind="long", event="error", err=e.strerror or str(e), t=time.time())
            return
        time.sleep(0.5)
    out(kind="long", event="alive-at-end", t=time.time())


threading.Thread(target=longlived, daemon=True).start()
state = None
oks = fails = 0
while time.time() < end:
    t = time.time()
    ok = one()
    oks += ok
    fails += not ok
    if ok != state:
        out(kind="probe", state="up" if ok else "down", t=t)
        state = ok
    time.sleep(max(0.0, 0.05 - (time.time() - t)))
out(kind="probe", state="end", ok=oks, fail=fails, t=time.time())
time.sleep(0.6)
