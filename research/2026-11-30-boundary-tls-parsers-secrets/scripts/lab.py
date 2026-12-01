"""What the end-to-end scripts share: a boundary and a stand-in host set up in a scratch
directory, a client that reaches the boundary the way the network stack hands connections over,
and readers for replies and for the record.

Nothing here is a real secret: every value is made up for the run.
"""
import base64
import json
import os
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SCRATCH = os.environ.get("SILO_SCRATCH", "/tmp/silo-r2-boundary")
BOUNDARY = os.environ.get("SILO_BOUNDARY", os.path.join(SCRATCH, "out/bin/silo-boundary-proto"))
PYTHON = os.environ.get("SILO_PYTHON", sys.executable)

# The secrets of the tests. A placeholder has its value's length and its public prefix, as the
# plan's notes describe; `opaque` is one that does not, like the engine's `silo-secret-7`.
def shaped(value, prefix, tag):
    """A placeholder with the value's length and its public prefix, the rest made up."""
    body = (tag + "x" * len(value))[:len(value) - len(prefix)]
    return prefix + body


ANTHROPIC_VALUE = "sk-ant-" + "api03-R3alV4lueR3alV4lueR3alV4lueR3alV4lue00"
ECHO_VALUE = "echo_9fK2mQ7xT4vB8nL1pW6zR3yH5jD0sGcE+a/U=A"

SECRETS = [
    {"name": "anthropic", "computer": "c1", "placeholder": shaped(ANTHROPIC_VALUE, "sk-ant-" + "api03-", "PLACEHOLDERc1"),
     "value": ANTHROPIC_VALUE, "hosts": ["api.anthropic.com"], "places": ["header:x-api-key", "authorization:Bearer"]},
    {"name": "echo", "computer": "c1", "placeholder": shaped(ECHO_VALUE, "echo_", "PLACEHOLDERc1"),
     "value": ECHO_VALUE, "hosts": ["echo.example"],
     "places": ["header:x-token", "authorization:Bearer", "authorization:token", "basic-password", "query:key", "cookie:sid", "path-segment"]},
    {"name": "opaque", "computer": "c1", "placeholder": "silo-secret-7",
     "value": "ghp" + "_0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R", "hosts": ["echo.example"], "places": ["header:x-opaque"]},
    {"name": "other-computer", "computer": "c2", "placeholder": shaped(ECHO_VALUE, "echo_", "PLACEHOLDERc2"),
     "value": "", "hosts": ["echo.example"], "places": ["header:x-token"]},
]

HOSTS_READ = ["read.example", "wrongname.example", "unknownroot.example", "expired.example", "tls11.example", "tls12.example"]
MODEL_HOSTS = ["api.anthropic.com", "api.openai.com", "chatgpt.com", "generativelanguage.googleapis.com"]
HOSTS_ALLOWED = ["plain.example"]
ALL_NAMES = ["echo.example", "read.example", "plain.example", "evil.example", "tls12.example", "tls11.example"] + MODEL_HOSTS


def secret(name):
    return next(s for s in SECRETS if s["name"] == name)


class Lab:
    """A boundary and a stand-in host, running."""

    def __init__(self, name="lab", mode="limited", removal="runs", window=12, extra=None, tls_binary=None):
        self.dir = os.path.join(SCRATCH, name)
        shutil.rmtree(self.dir, ignore_errors=True)
        for d in ("ca", "internet", "unknown", "certs", "requests", "replies"):
            os.makedirs(os.path.join(self.dir, d))
        self.binary = tls_binary or BOUNDARY
        self.procs = []
        run = lambda *a: subprocess.run([self.binary, *a], check=True, stdout=subprocess.DEVNULL)
        run("authority", self.path("ca"))
        run("authority", self.path("internet"))
        run("authority", self.path("unknown"))
        for host in ALL_NAMES:
            run("leaf", self.path("internet"), host, self.path("certs", host + ".pem"))
        # A host that presents another name's certificate, one signed by an authority the
        # boundary does not know, and one whose certificate is past its last day.
        run("leaf", self.path("internet"), "another-name.example", self.path("certs", "wrongname.example.pem"))
        run("leaf", self.path("unknown"), "unknownroot.example", self.path("certs", "unknownroot.example.pem"))
        run("leaf", self.path("internet"), "expired.example", self.path("certs", "expired.example.pem"), str(int(time.time()) - 90 * 86400))
        shutil.copy(self.path("internet", "authority.pem"), self.path("roots.pem"))

        self.standin_port = self.start_standin()
        self.standin_tls12 = self.start_standin("--tls-max", "1.2")
        self.standin_tls11 = self.start_standin("--tls-max", "1.1")
        resolve = [{"host": h, "address": "127.0.0.1:%d" % self.standin_port} for h in ALL_NAMES + ["wrongname.example", "unknownroot.example", "expired.example"]
                   if h not in ("tls12.example", "tls11.example")]
        resolve.append({"host": "tls12.example", "address": "127.0.0.1:%d" % self.standin_tls12})
        resolve.append({"host": "tls11.example", "address": "127.0.0.1:%d" % self.standin_tls11})
        config = {"computer": "c1", "mode": mode, "allow": HOSTS_ALLOWED, "read": HOSTS_READ, "model_hosts": MODEL_HOSTS,
                  "resolve": resolve, "roots": self.path("roots.pem"), "secrets": SECRETS, "removal": removal, "window": window}
        config.update(extra or {})
        with open(self.path("config.json"), "w") as f:
            json.dump(config, f, indent=1)
        self.record_at = 0
        self.start_boundary()
        self.ca = self.path("ca", "authority.pem")

    def path(self, *parts):
        return os.path.join(self.dir, *parts)

    def start_standin(self, *extra):
        p = subprocess.Popen([PYTHON, os.path.join(HERE, "standin.py"), "--certs", self.path("certs"), "--requests", self.path("requests"),
                              "--replies", self.path("replies"), *extra], stdout=subprocess.PIPE, text=True)
        self.procs.append(p)
        return int(p.stdout.readline().split()[1])

    def start_boundary(self):
        p = subprocess.Popen([self.binary, "serve", "--config", self.path("config.json"), "--authority", self.path("ca"),
                              "--record", self.path("record.jsonl"), "--handoff", "0", "--connect", "0"], stdout=subprocess.PIPE, text=True)
        self.procs.append(p)
        self.boundary = p
        self.handoff_port = self.connect_port = None
        while True:
            line = p.stdout.readline().split()
            if not line:
                raise RuntimeError("the boundary did not start")
            if line[0] == "handoff":
                self.handoff_port = int(line[1])
            elif line[0] == "connect":
                self.connect_port = int(line[1])
            elif line[0] == "ready":
                break

    def stop(self):
        for p in self.procs:
            p.terminate()
        for p in self.procs:
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()

    # The record.

    def record(self, wait=0.05):
        """The lines written since the last call."""
        time.sleep(wait)
        with open(self.path("record.jsonl"), "rb") as f:
            f.seek(self.record_at)
            data = f.read()
            self.record_at += len(data)
        return [json.loads(line) for line in data.decode().splitlines() if line]

    def record_bytes(self):
        with open(self.path("record.jsonl"), "rb") as f:
            return f.read()

    # What the stand-in received.

    def requests(self):
        names = sorted(os.listdir(self.path("requests")))
        return [open(self.path("requests", n), "rb").read() for n in names]

    def request_count(self):
        return len(os.listdir(self.path("requests")))

    def reply(self, name, raw, cuts=None, pause=0.0):
        """Sets what the stand-in answers to /reply/<name>."""
        with open(self.path("replies", name), "wb") as f:
            f.write(raw)
        plan = self.path("replies", name + ".plan")
        if cuts:
            with open(plan, "w") as f:
                f.write("%g %s" % (pause, " ".join(str(c) for c in cuts)))
        elif os.path.exists(plan):
            os.remove(plan)

    # Clients.

    def handoff(self, dst=("203.0.113.9", 443)):
        """A plain connection to the boundary, as the network stack hands one over: the PROXY
        protocol header first, with the address the computer asked for."""
        s = socket.create_connection(("127.0.0.1", self.handoff_port), timeout=20)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        header = b"\r\n\r\n\x00\r\nQUIT\n" + b"\x21\x11" + struct.pack(">H", 12)
        header += socket.inet_aton("10.0.2.15") + socket.inet_aton(dst[0]) + struct.pack(">HH", 40000, dst[1])
        s.sendall(header)
        return s

    def tls(self, host, dst=("203.0.113.9", 443), ca=None, alpn=("http/1.1",), tls_max=None, tls_min=None, sni=True, verify=True):
        s = self.handoff(dst)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        if verify:
            ctx.load_verify_locations(ca or self.ca)
        else:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        if alpn:
            ctx.set_alpn_protocols(list(alpn))
        if tls_max:
            ctx.maximum_version = tls_max
        if tls_min:
            ctx.minimum_version = tls_min
            if tls_min < ssl.TLSVersion.TLSv1_2:
                ctx.set_ciphers("DEFAULT:@SECLEVEL=0")
        return ctx.wrap_socket(s, server_hostname=host if sni else None)


def read_reply(sock, head_request=False):
    """Reads one HTTP reply. Returns (status, headers, body as sent, body with chunks undone).
    A reply cut short raises EOFError with what came."""
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = sock.recv(65536)
        if not chunk:
            raise EOFError(data)
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    lines = head.split(b"\r\n")
    status = int(lines[0].split(b" ")[1])
    headers = {}
    for line in lines[1:]:
        name, _, value = line.partition(b":")
        headers[name.strip().lower().decode("latin-1")] = value.strip().decode("latin-1")
    if head_request or status in (204, 304) or status < 200:
        return status, headers, b"", b""
    if headers.get("transfer-encoding", "").lower() == "chunked":
        wire, body = rest, b""
        at = 0
        while True:
            while b"\r\n" not in wire[at:]:
                chunk = sock.recv(65536)
                if not chunk:
                    raise EOFError(head + b"\r\n\r\n" + wire)
                wire += chunk
            end = wire.index(b"\r\n", at)
            size = int(wire[at:end], 16)
            need = end + 2 + size + 2
            while len(wire) < need:
                chunk = sock.recv(65536)
                if not chunk:
                    raise EOFError(head + b"\r\n\r\n" + wire)
                wire += chunk
            body += wire[end + 2:end + 2 + size]
            at = need
            if size == 0:
                return status, headers, wire[:at], body
    if "content-length" in headers:
        length = int(headers["content-length"])
        while len(rest) < length:
            chunk = sock.recv(65536)
            if not chunk:
                raise EOFError(head + b"\r\n\r\n" + rest)
            rest += chunk
        return status, headers, rest[:length], rest[:length]
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            return status, headers, rest, rest
        rest += chunk


def read_all(sock):
    """Everything the other side sends until it ends the connection."""
    data = b""
    try:
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            data += chunk
    except (OSError, ssl.SSLError):
        pass
    return data


class Results:
    """Counts what held and what did not, and prints one line per check."""

    def __init__(self, title):
        self.title = title
        self.passed = 0
        self.failed = []
        print("== " + title, flush=True)

    def check(self, name, ok, detail=""):
        if ok:
            self.passed += 1
            print("  ok    " + name, flush=True)
        else:
            self.failed.append(name)
            print("  FAIL  " + name + ("  -- " + str(detail)[:300] if detail != "" else ""), flush=True)
        return ok

    def done(self):
        total = self.passed + len(self.failed)
        print("-- %s: %d of %d held%s" % (self.title, self.passed, total, "" if not self.failed else "; failed: " + ", ".join(self.failed)), flush=True)
        return not self.failed


def b64(data, url=False, pad=True):
    out = base64.urlsafe_b64encode(data) if url else base64.b64encode(data)
    return out if pad else out.rstrip(b"=")
