#!/usr/bin/env python3
"""A stand-in for the hosts a computer reaches, for the tests of the prototype's boundary.

It listens on one port and presents, for each name a client asks for, the certificate found for
that name in a directory. It keeps every request it receives, byte for byte, in a directory, so a
test can compare what a program sent with what the host got. What it answers is decided by the
request's path:

  /echo            the bytes of the request it received, as the body
  /ok              a short JSON body
  /reply/<name>    the bytes of the file <replies>/<name>, sent as they are: a whole HTTP reply
                   written by the test, well-formed or not. A file <name>.plan beside it holds
                   offsets where the reply is cut into pieces, and a pause between pieces.
  any other path   the reply named for it in <replies>/paths.txt, if that file names one

usage: standin.py --certs DIR --requests DIR --replies DIR [--port N] [--tls-max 1.2] [--plain]
Prints "port N" once it listens.
"""
import argparse
import os
import socket
import ssl
import sys
import threading
import time


def read_request(conn):
    """Reads one request: its head, and its body by its length or its chunks. Returns the raw
    bytes, or None when the client is gone."""
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(65536)
        if not chunk:
            return None
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    raw = head + b"\r\n\r\n"
    headers = {}
    for line in head.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        headers[name.strip().lower()] = value.strip()
    if headers.get(b"transfer-encoding", b"").lower() == b"chunked":
        body = rest
        while not body.endswith(b"0\r\n\r\n"):
            chunk = conn.recv(65536)
            if not chunk:
                break
            body += chunk
        raw += body
    else:
        length = int(headers.get(b"content-length", b"0"))
        body = rest
        while len(body) < length:
            chunk = conn.recv(min(1 << 20, length - len(body)))
            if not chunk:
                break
            body += chunk
        raw += body[:length]
    return raw


class Standin:
    def __init__(self, args):
        self.args = args
        self.count = 0
        self.lock = threading.Lock()

    def keep(self, raw):
        with self.lock:
            self.count += 1
            n = self.count
        with open(os.path.join(self.args.requests, "%06d.bin" % n), "wb") as f:
            f.write(raw)
        return n

    def serve(self, conn):
        try:
            while True:
                raw = read_request(conn)
                if raw is None:
                    return
                self.keep(raw)
                line = raw.split(b"\r\n", 1)[0].split(b" ")
                path = line[1].decode("latin-1") if len(line) > 1 else "/"
                path = path.split("?", 1)[0]
                # A test can also tie a path of its own to a reply: one "path name" per line.
                routes = {}
                table = os.path.join(self.args.replies, "paths.txt")
                if os.path.exists(table):
                    routes = dict(line.split() for line in open(table) if line.strip())
                if path in routes:
                    path = "/reply/" + routes[path]
                if path.startswith("/reply/"):
                    name = path[len("/reply/"):]
                    with open(os.path.join(self.args.replies, name), "rb") as f:
                        reply = f.read()
                    cuts, pause = [], 0.0
                    plan = os.path.join(self.args.replies, name + ".plan")
                    if os.path.exists(plan):
                        words = open(plan).read().split()
                        pause = float(words[0])
                        cuts = [int(w) for w in words[1:]]
                    at = 0
                    for cut in cuts + [len(reply)]:
                        conn.sendall(reply[at:cut])
                        at = cut
                        if pause and cut != len(reply):
                            time.sleep(pause)
                    # A reply with no length and no chunks ends when the connection does.
                    head = reply.split(b"\r\n\r\n", 1)[0].lower()
                    bodiless = reply[9:12] in (b"204", b"304")
                    if b"connection: close" in head or (not bodiless and b"content-length" not in head and b"chunked" not in head):
                        return
                elif path == "/echo":
                    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: %d\r\n\r\n" % len(raw) + raw)
                else:
                    body = b'{"ok":true}\n'
                    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
        except (OSError, ssl.SSLError, ValueError):
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--certs", required=True)
    p.add_argument("--requests", required=True)
    p.add_argument("--replies", required=True)
    p.add_argument("--port", type=int, default=0)
    p.add_argument("--tls-max", default="")
    p.add_argument("--tls-min", default="")
    p.add_argument("--plain", action="store_true")
    args = p.parse_args()
    os.makedirs(args.requests, exist_ok=True)

    contexts = {}

    def limit(ctx):
        """The TLS versions this stand-in speaks, when the test narrows them."""
        if args.tls_max == "1.2":
            ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        if args.tls_max == "1.1":
            ctx.minimum_version = ssl.TLSVersion.TLSv1_1
            ctx.maximum_version = ssl.TLSVersion.TLSv1_1
            ctx.set_ciphers("DEFAULT:@SECLEVEL=0")
        if args.tls_min == "1.3":
            ctx.minimum_version = ssl.TLSVersion.TLSv1_3
        return ctx

    def context_for(name):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(os.path.join(args.certs, name + ".pem"))
        ctx.set_alpn_protocols(["http/1.1"])
        return limit(ctx)

    names = [f[:-4] for f in os.listdir(args.certs) if f.endswith(".pem")]
    for name in names:
        contexts[name] = context_for(name)
    default = contexts[sorted(names)[0]]

    def pick(sock, name, _ctx):
        # A name with no certificate here gets the first one: the client's check then fails,
        # which is what a test of a wrong certificate wants.
        sock.context = contexts.get(name, default)

    # The versions are agreed with the first context, before a name picks another.
    base = limit(ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER))
    base.load_cert_chain(os.path.join(args.certs, sorted(names)[0] + ".pem"))
    base.set_alpn_protocols(["http/1.1"])
    base.sni_callback = pick

    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", args.port))
    listener.listen(512)
    print("port %d" % listener.getsockname()[1], flush=True)
    standin = Standin(args)
    while True:
        conn, _ = listener.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

        def run(c=conn):
            try:
                if not args.plain:
                    c = base.wrap_socket(c, server_side=True)
            except (OSError, ssl.SSLError):
                c.close()
                return
            standin.serve(c)

        threading.Thread(target=run, daemon=True).start()


if __name__ == "__main__":
    main()
