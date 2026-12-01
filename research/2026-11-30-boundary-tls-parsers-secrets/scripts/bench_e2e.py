#!/usr/bin/env python3
"""What the prototype's boundary adds to a connection, a request and a reply, measured through
real TLS on this machine's loopback, against the same stand-in host reached directly.

Three ways to the same host: directly (TLS to the stand-in), through the boundary to a host it
reads and that gets no secret, and through the boundary to a host that gets a secret, so every
reply is searched. Each number is the median of the rounds, with the slowest in brackets.

The timed part holds the lock the benchmark agents of this Mac share, so no two time at once.

usage: bench_e2e.py [rounds]
"""
import gzip
import os
import random
import ssl
import socket
import statistics
import sys
import time

import lab
from lab import Lab, read_reply

LOCK = "/tmp/silo-bench-measure.lock"


def lock_take(what):
    t0 = time.time()
    while True:
        try:
            os.mkdir(LOCK)
            break
        except FileExistsError:
            try:
                pid = open(os.path.join(LOCK, "owner")).read().split(" ")[0]
                os.kill(int(pid), 0)
            except (OSError, ValueError, IndexError):
                # The owner is gone, or the lock has no owner yet: look again shortly.
                try:
                    if time.time() - os.stat(LOCK).st_mtime > 5:
                        os.system("rm -rf " + LOCK)
                except OSError:
                    pass
            time.sleep(0.002)
    with open(os.path.join(LOCK, "owner"), "w") as f:
        f.write("%d r2b %s\n" % (os.getpid(), what))
    return time.time() - t0


def lock_drop():
    try:
        if open(os.path.join(LOCK, "owner")).read().startswith("%d r2b" % os.getpid()):
            os.system("rm -rf " + LOCK)
    except OSError:
        pass


def body_json(size, seed):
    rnd = random.Random(seed)
    words = ["name", "version", "dependencies", "resolved", "integrity", "tarball", "license", "express", "typescript", "https://registry.npmjs.org/"]
    out = []
    n = 0
    while n < size:
        piece = '{"%s":"%s","%s":"sha512-%s==","n":%d},\n' % (rnd.choice(words), rnd.choice(words), rnd.choice(words), "".join(rnd.choice("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/") for _ in range(64)), n)
        out.append(piece)
        n += len(piece)
    return "".join(out).encode()[:size]


def body_events(size, seed):
    rnd = random.Random(seed)
    words = ["the", "function", "returns", "a", "list", "of", "files", "in", "this", "folder"]
    out = []
    n = 0
    while n < size:
        piece = 'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" %s %s"}}\n\n' % (rnd.choice(words), rnd.choice(words))
        out.append(piece)
        n += len(piece)
    return "".join(out).encode()


def chunked(body, size):
    out = []
    for at in range(0, len(body), size):
        part = body[at:at + size]
        out.append(b"%x\r\n" % len(part) + part + b"\r\n")
    return b"".join(out) + b"0\r\n\r\n"


def direct(L, host):
    s = socket.create_connection(("127.0.0.1", L.standin_port))
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.load_verify_locations(L.path("internet", "authority.pem"))
    ctx.set_alpn_protocols(["http/1.1"])
    return ctx.wrap_socket(s, server_hostname=host)


def show(name, samples, unit="ms", scale=1000.0):
    samples = sorted(samples)
    return "%s %8.2f [%8.2f] %s" % (name, statistics.median(samples) * scale, samples[-1] * scale, unit)


def main():
    rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 15
    L = Lab("bench")
    try:
        started = L.record()[0]
        print("boundary with %s; python %s; %d rounds; load %s" % (started["tls"], sys.version.split()[0], rounds, os.getloadavg()[0]))
        ways = [("directly", lambda: direct(L, "read.example"), "read.example"),
                ("through the boundary, read", lambda: L.tls("read.example"), "read.example"),
                ("through the boundary, read and searched", lambda: L.tls("echo.example"), "echo.example")]
        replies = {}
        for index, (label, size) in enumerate((("100 KB", 100_000), ("1 MB", 1_000_000), ("10 MB", 10_000_000))):
            plain = body_json(size, 1)
            events = body_events(size, 2)
            packed = gzip.compress(plain, 6)
            replies[label] = [
                ("JSON with its length", "json%d" % index, b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(plain) + plain, len(plain)),
                ("events in chunks of 2 KB", "events%d" % index, b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(events, 2000), len(events)),
                ("gzip in chunks of 16 KB", "gzip%d" % index, b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(packed, 16384), len(packed)),
            ]
            for _, name, raw, _ in replies[label]:
                L.reply(name, raw)

        waited = lock_take("boundary e2e")
        print("measuring lock taken after %.0f s" % waited)

        print("\nA new connection and one small request, to the first byte of the reply (ms, median [slowest])")
        for way, connect, host in ways:
            samples = []
            for _ in range(rounds * 4):
                t0 = time.perf_counter()
                s = connect()
                s.sendall(b"GET /ok HTTP/1.1\r\nHost: " + host.encode() + b"\r\n\r\n")
                s.recv(1)
                samples.append(time.perf_counter() - t0)
                s.close()
            print("  " + show("%-42s" % way, samples))

        print("\nOne small request and its reply on an open connection (ms, median [slowest])")
        for way, connect, host in ways:
            s = connect()
            req = b"GET /ok HTTP/1.1\r\nHost: " + host.encode() + b"\r\nX-Token: " + lab.secret("echo")["placeholder"].encode() + b"\r\n\r\n"
            samples = []
            for _ in range(rounds * 60):
                t0 = time.perf_counter()
                s.sendall(req)
                read_reply(s)
                samples.append(time.perf_counter() - t0)
            s.close()
            print("  " + show("%-42s" % way, samples))

        for label, cases in replies.items():
            print("\nA reply of %s, from the request to its last byte (ms, median [slowest]; MB/s of what crossed)" % label)
            for what, name, raw, wire_len in cases:
                for way, connect, host in ways:
                    s = connect()
                    req = b"GET /reply/" + name.encode() + b" HTTP/1.1\r\nHost: " + host.encode() + b"\r\n\r\n"
                    samples = []
                    for _ in range(rounds):
                        t0 = time.perf_counter()
                        s.sendall(req)
                        read_reply(s)
                        samples.append(time.perf_counter() - t0)
                    s.close()
                    med = statistics.median(samples)
                    print("  %-26s %s  %7.0f MB/s" % (what, show("%-42s" % way, samples), wire_len / 1e6 / med))
        lock_drop()
        cut = [f for f in L.record(0.3) if f["kind"] in ("reply-cut", "reply-refused", "request-refused")]
        print("\nreplies cut or refused during the run: %d" % len(cut))
    finally:
        lock_drop()
        L.stop()


if __name__ == "__main__":
    main()
