#!/usr/bin/env python3
"""The prototype's boundary, end to end: a stand-in host behind it, and clients in front that
behave well, badly, or with full knowledge of how it works.

Each check is one line: what held, or what did not. The groups:

  exchange   requests and replies pass, byte for byte but for the swap
  places     each declared place, and placeholders seen anywhere else
  refusals   every second spelling of a request, refused before the host sees a byte
  tls        the name, the versions, the certificates, and each failed handshake as a fact
  removal    a value in a reply: as it is, in base64, in runs, cut by anything, compressed
  models     a call in each of the four formats: its facts in the record
  record     no line of the record holds a value
  modes      the two other ways to search a reply: whole values only, and outside a public prefix

usage: e2e.py [group ...]
"""
import gzip
import os
import random
import socket
import ssl
import struct
import subprocess
import sys
import time
import zlib

import lab
from lab import Lab, Results, read_reply, read_all, secret, b64

try:
    from compression import zstd
except ImportError:
    zstd = None

ECHO = secret("echo")
ANTHROPIC = secret("anthropic")
OPAQUE = secret("opaque")
OTHER = secret("other-computer")
PH = ECHO["placeholder"].encode()
VAL = ECHO["value"].encode()


def post(host, path, headers=(), body=b"", method=b"POST"):
    out = method + b" " + path + b" HTTP/1.1\r\nHost: " + host.encode() + b"\r\n"
    for h in headers:
        out += h + b"\r\n"
    if body or method == b"POST":
        out += b"Content-Length: %d\r\n" % len(body)
    return out + b"\r\n" + body


def exchange(L):
    R = Results("exchange")
    rnd = random.Random(1)

    # A request with a header order, a casing and spaces of its own, and a body of every byte.
    s = L.tls("echo.example")
    body = bytes(rnd.randrange(256) for _ in range(200_000))
    req = (b"POST /echo?x=1&y=%20 HTTP/1.1\r\nuser-AGENT:  odd   spacing \r\nX-Token: " + PH + b"\r\nhOsT: ECHO.example\r\n"
           b"Accept: */*\r\nX-Empty:\r\nContent-Type: application/json\r\ncontent-length: %d\r\nZ-Last: 1\r\n\r\n" % len(body)) + body
    s.sendall(req)
    status, headers, wire, got = read_reply(s)
    sent = L.requests()[-1]
    R.check("the host got the request byte for byte, but for the value in place of the placeholder", sent == req.replace(PH, VAL))
    R.check("the body reached the host unchanged (200 000 bytes of every value)", sent.endswith(body))
    R.check("the program reads back what it sent: the value in the echo is the placeholder again", got == req, (len(got), len(req)))
    facts = L.record()
    R.check("the swap is in the record, by the secret's name", any(f["kind"] == "secret-swapped" and f["secret"] == "echo" for f in facts))
    R.check("the removal is in the record", any(f["kind"] == "secret-removed" and f["secret"] == "echo" and f["bytes"] == len(VAL) for f in facts))

    # More requests on the same connection, a chunked body, and two requests sent at once.
    s.sendall(post("echo.example", b"/ok", method=b"GET"))
    R.check("a second request on the same connection", read_reply(s)[0] == 200)
    chunks = b"5\r\nhello\r\n10\r\n" + PH[:16] + b"\r\n0\r\n\r\n"
    req = b"POST /echo HTTP/1.1\r\nHost: echo.example\r\nTransfer-Encoding: chunked\r\n\r\n" + chunks
    s.sendall(req)
    status, _, _, got = read_reply(s)
    R.check("a chunked body passes with its chunks as they were", L.requests()[-1] == req and got == req)
    two = post("echo.example", b"/echo", [b"X-N: 1"], b"first") + post("echo.example", b"/echo", [b"X-N: 2"], b"second")
    s.sendall(two)
    a = read_reply(s)[3]
    b_ = read_reply(s)[3]
    R.check("two requests sent at once are answered in order", a.endswith(b"first") and b_.endswith(b"second"))
    s.sendall(post("echo.example", b"/ok", method=b"HEAD"))
    R.check("a HEAD request", read_reply(s, head_request=True)[0] == 200)
    s.close()

    # A reply with no length, which ends when the host closes; an empty reply; an interim reply.
    L.reply("close", b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nuntil the end")
    s = L.tls("echo.example")
    s.sendall(post("echo.example", b"/reply/close", method=b"GET"))
    R.check("a reply that ends when the host closes", read_reply(s)[3] == b"until the end")
    L.reply("nocontent", b"HTTP/1.1 204 No Content\r\nX-A: 1\r\n\r\n")
    L.reply("continue", b"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
    s = L.tls("echo.example")
    s.sendall(post("echo.example", b"/reply/nocontent", method=b"GET"))
    R.check("a reply with no body", read_reply(s)[0] == 204)
    s.sendall(post("echo.example", b"/reply/continue", method=b"GET"))
    first = read_reply(s)
    second = read_reply(s)
    R.check("an interim reply, then the reply", first[0] == 100 and second[0] == 200 and second[3] == b"ok")
    s.close()

    # A large body both ways.
    s = L.tls("read.example")
    body = os.urandom(8 * 1024 * 1024)
    s.sendall(post("read.example", b"/echo", [], body))
    got = read_reply(s)[3]
    R.check("8 MiB each way through a host that is read and gets no secret", got.endswith(body))
    s.close()
    return R.done()


def places(L):
    R = Results("places")
    L.record()

    def roundtrip(req, host="echo.example"):
        s = L.tls(host)
        s.sendall(req)
        reply = read_reply(s)
        s.close()
        return L.requests()[-1], reply, L.record()

    cases = [
        ("a named header", post("echo.example", b"/echo", [b"X-Token: " + PH]), lambda r: r.replace(PH, VAL)),
        ("a named header, the placeholder inside a longer value", post("echo.example", b"/echo", [b"x-token: key=" + PH + b", v=7"]), lambda r: r.replace(PH, VAL)),
        ("the scheme Bearer in Authorization", post("echo.example", b"/echo", [b"Authorization: Bearer " + PH]), lambda r: r.replace(PH, VAL)),
        ("the scheme token in Authorization", post("echo.example", b"/echo", [b"authorization: token " + PH]), lambda r: r.replace(PH, VAL)),
        ("the password of Basic", post("echo.example", b"/echo", [b"Authorization: Basic " + b64(b"x-access-token:" + PH)]),
         lambda r: r.replace(b64(b"x-access-token:" + PH), b64(b"x-access-token:" + VAL))),
        ("a query parameter, percent-encoded", post("echo.example", b"/echo?a=1&key=" + PH + b"&b=2"), lambda r: r.replace(PH, b"echo_9fK2mQ7xT4vB8nL1pW6zR3yH5jD0sGcE%2Ba%2FU%3DA")),
        ("a cookie", post("echo.example", b"/echo", [b"Cookie: theme=dark; sid=" + PH + b"; x=1"]), None),
        ("a path segment, percent-encoded", post("echo.example", b"/echo/" + PH + b"/tail"), lambda r: r.replace(PH, b"echo_9fK2mQ7xT4vB8nL1pW6zR3yH5jD0sGcE%2Ba%2FU%3DA")),
    ]
    for name, req, want in cases:
        if want is None:
            # A cookie cannot carry this value's `=`... it can: `=` and `+` and `/` are cookie bytes.
            want = lambda r: r.replace(PH, VAL)
        got, reply, facts = roundtrip(req)
        R.check(name, got == want(req) and any(f["kind"] == "secret-swapped" for f in facts), got[:200])

    # Anywhere else: forwarded as it is, and noted.
    notes = [
        ("in a header the secret does not declare", post("echo.example", b"/echo", [b"X-Debug: " + PH]), "not_a_declared_place", "header"),
        ("under a scheme the secret does not declare", post("echo.example", b"/echo", [b"Authorization: Digest " + PH]), "not_a_declared_place", "header"),
        ("in a query parameter the secret does not declare", post("echo.example", b"/echo?other=" + PH), "not_a_declared_place", "query"),
        ("another computer's placeholder, in its declared place", post("echo.example", b"/echo", [b"X-Token: " + OTHER["placeholder"].encode()]), "other_computer", "header"),
    ]
    for name, req, why, where in notes:
        got, reply, facts = roundtrip(req)
        seen = [f for f in facts if f["kind"] == "placeholder-seen"]
        R.check("a placeholder " + name + " is forwarded as it is and noted", got == req and len(seen) == 1 and seen[0]["why"] == why and seen[0]["where"] == where
                and not any(f["kind"] == "secret-swapped" for f in facts), seen)

    got, reply, facts = roundtrip(post("read.example", b"/echo", [b"X-Token: " + PH]), host="read.example")
    seen = [f for f in facts if f["kind"] == "placeholder-seen"]
    R.check("a placeholder towards a host not allowed for its secret is forwarded as it is and noted", got.count(PH) == 1 and VAL not in got and seen and seen[0]["why"] == "host_not_allowed", seen)

    body = b'{"messages":[{"role":"user","content":"env says ECHO=' + PH + b' and base64 ' + b64(b"u:" + PH) + b'"}]}'
    got, reply, facts = roundtrip(post("echo.example", b"/echo", [b"X-Token: " + PH], body))
    seen = [f for f in facts if f["kind"] == "placeholder-seen" and f.get("where") == "body"]
    R.check("a placeholder in a request's body is never swapped, even towards its own host", got.endswith(body) and got.count(VAL) == 1)
    R.check("it is noted in the record, as it is and in base64", sorted(f["form"] for f in seen) == ["as-it-is", "base64"], seen)

    packed = gzip.compress(body)
    got, reply, facts = roundtrip(post("echo.example", b"/echo", [b"Content-Encoding: gzip"], packed))
    seen = [f for f in facts if f["kind"] == "placeholder-seen" and f.get("where") == "body"]
    R.check("a placeholder in a compressed body: the body passes as it came, and the placeholder is noted", got.endswith(packed) and len(seen) == 2, seen)

    # The placeholder that is not shaped like its value: swapped the same, and replaced in the echo
    # by as many stars, since it has another length.
    got, reply, facts = roundtrip(post("echo.example", b"/echo", [b"X-Opaque: " + OPAQUE["placeholder"].encode()]))
    R.check("a placeholder of another length than its value is swapped", OPAQUE["value"].encode() in got)
    R.check("its value in the reply is replaced by as many stars", b"X-Opaque: " + b"*" * len(OPAQUE["value"]) in reply[3], reply[3][:200])
    return R.done()


def refusals(L):
    R = Results("refusals")
    L.record()
    host = b"echo.example"
    tok = b"X-Token: " + PH + b"\r\n"
    cases = [
        ("a Host that names another host", b"GET /echo HTTP/1.1\r\nHost: evil.example\r\n" + tok + b"\r\n", "host-differs"),
        ("a Host with another port", b"GET /echo HTTP/1.1\r\nHost: echo.example:8443\r\n" + tok + b"\r\n", "host-differs"),
        ("two Host headers", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\nHost: evil.example\r\n" + tok + b"\r\n", "two-hosts"),
        ("no Host header", b"GET /echo HTTP/1.1\r\n" + tok + b"\r\n", "no-host"),
        ("a whole URL as the target", b"GET https://evil.example/echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"\r\n", "target-not-origin-form"),
        ("a length and chunks at once", b"POST /echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "length-and-chunked"),
        ("two lengths", b"POST /echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"Content-Length: 4\r\nContent-Length: 40\r\n\r\nabcd", "two-content-lengths"),
        ("a length that is not digits", b"POST /echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"Content-Length: +4\r\n\r\nabcd", "bad-content-length"),
        ("a coding before chunked", b"POST /echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"Transfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n", "bad-transfer-encoding"),
        ("chunked written with an underscore", b"POST /echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"Transfer_Encoding: chunked\r\n\r\n0\r\n\r\n", "ambiguous-framing-name"),
        ("a line that ends in a bare line feed", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\nX-Pad: a\nTransfer-Encoding: chunked\r\n" + tok + b"\r\n", "bare-line-feed"),
        ("a folded header line", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\nX-Pad: a\r\n Content-Length: 98\r\n" + tok + b"\r\n", "folded-line"),
        ("a space before a colon", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\nContent-Length : 5\r\n" + tok + b"\r\n", "space-before-colon"),
        ("a header injected with a carriage return", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\nX-A: b\rX-Token: " + PH + b"\r\n\r\n", "bare-carriage-return"),
        ("a null byte in a header", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\nX-A: a\x00b\r\n" + tok + b"\r\n", "control-character"),
        ("HTTP/1.0", b"GET /echo HTTP/1.0\r\nHost: echo.example\r\n" + tok + b"\r\n", "bad-version"),
        ("a space in the target", b"GET /echo x HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"\r\n", "bad-target"),
        ("a head past 64 KiB", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"X-Big: " + b"a" * 70000 + b"\r\n\r\n", "head-too-large"),
        ("129 headers", b"GET /echo HTTP/1.1\r\nHost: echo.example\r\n" + tok + b"".join(b"X-%d: 1\r\n" % i for i in range(128)) + b"\r\n", "too-many-headers"),
    ]
    for name, raw, why in cases:
        before = L.request_count()
        s = L.tls("echo.example")
        try:
            s.sendall(raw)
        except OSError:
            pass
        try:
            reply = read_all(s)
        finally:
            s.close()
        facts = L.record()
        refused = [f for f in facts if f["kind"] == "request-refused"]
        ok = (reply.startswith(b"HTTP/1.1 400") or reply.startswith(b"HTTP/1.1 431")) and L.request_count() == before
        ok = ok and len(refused) == 1 and refused[0]["why"] == why and not any(f["kind"] == "secret-swapped" for f in facts)
        R.check(name + ": refused, nothing reached the host, no swap", ok, (reply[:60], refused))

    # A chunk extension, and a chunk size that is not hex: the head went on, the body is refused.
    for name, body, why in [("a chunk with an extension", b"5;x=1\r\nhello\r\n0\r\n\r\n", "chunk-extension"), ("a chunk size that is not a number", b"0x5\r\nhello\r\n0\r\n\r\n", "bad-chunk-size")]:
        s = L.tls("echo.example")
        s.sendall(b"POST /echo HTTP/1.1\r\nHost: echo.example\r\nTransfer-Encoding: chunked\r\n\r\n" + body)
        reply = read_all(s)
        s.close()
        refused = [f for f in L.record() if f["kind"] == "request-refused"]
        R.check(name + ": the connection is ended", reply == b"" and refused and refused[0]["why"] == why, (reply[:60], refused))

    # The host's reply is read as strictly: one that could be read two ways is not forwarded.
    bad_replies = [
        ("a reply with a length and chunks at once", b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n", "length-and-chunked"),
        ("a reply with two lengths", b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 50\r\n\r\nhello", "two-content-lengths"),
        ("a reply with a bare line feed in its head", b"HTTP/1.1 200 OK\r\nX-A: 1\nContent-Length: 5\r\n\r\nhello", "bare-line-feed"),
        ("a reply in HTTP/1.0", b"HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nhello", "bad-version"),
    ]
    for name, raw, why in bad_replies:
        L.reply("bad", raw)
        s = L.tls("echo.example")
        s.sendall(post("echo.example", b"/reply/bad", method=b"GET"))
        reply = read_all(s)
        s.close()
        refused = [f for f in L.record() if f["kind"] == "reply-refused"]
        R.check(name + ": not forwarded, the program gets Silo's 502", reply.startswith(b"HTTP/1.1 502") and b"hello" not in reply and refused and refused[0]["why"] == why, (reply[:80], refused))

    # A request hidden in the body of another: the boundary reads one request, and so does the host.
    hidden = b"GET /ok HTTP/1.1\r\nHost: echo.example\r\nX-Hidden: 1\r\n\r\n"
    before = L.request_count()
    s = L.tls("echo.example")
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: echo.example\r\nContent-Length: %d\r\n\r\n" % len(hidden) + hidden)
    got = read_reply(s)[3]
    s.close()
    R.check("a request written in the body of another reaches the host as a body, once", L.request_count() == before + 1 and got.endswith(hidden))
    return R.done()


def hello_bytes(name=b"echo.example", ech=False, split=False, version=b"\x03\x03"):
    """A ClientHello written by hand, to send what no TLS library would."""
    ext = b""
    if name is not None:
        sni = b"\x00" + struct.pack(">H", len(name)) + name
        ext += struct.pack(">HH", 0, len(sni) + 2) + struct.pack(">H", len(sni)) + sni
    ext += struct.pack(">HH", 43, 5) + b"\x04\x03\x04\x03\x03"
    ext += struct.pack(">HH", 10, 4) + b"\x00\x02\x00\x1d"
    ext += struct.pack(">HH", 13, 4) + b"\x00\x02\x04\x03"
    ext += struct.pack(">HH", 51, 38) + b"\x00\x24\x00\x1d\x00\x20" + os.urandom(32)
    if ech:
        payload = b"\x00\x00\x01\x00\x01\x42\x00\x20" + os.urandom(32) + b"\x00\x40" + os.urandom(64)
        ext += struct.pack(">HH", 0xfe0d, len(payload)) + payload
    body = version + os.urandom(32) + b"\x20" + os.urandom(32) + b"\x00\x02\x13\x01" + b"\x01\x00" + struct.pack(">H", len(ext)) + ext
    msg = b"\x01" + struct.pack(">I", len(body))[1:] + body
    if split:
        half = len(msg) // 2
        return b"\x16\x03\x01" + struct.pack(">H", half) + msg[:half] + b"\x16\x03\x01" + struct.pack(">H", len(msg) - half) + msg[half:]
    return b"\x16\x03\x01" + struct.pack(">H", len(msg)) + msg


def tls_group(L):
    R = Results("tls")
    L.record()

    def refused_with(raw_or_none, why, dst=("203.0.113.9", 443), name="", fast=True):
        t0 = time.monotonic()
        s = L.handoff(dst)
        if raw_or_none is not None:
            s.sendall(raw_or_none)
        s.settimeout(15)
        got = read_all(s)
        took = time.monotonic() - t0
        s.close()
        facts = [f for f in L.record() if f["kind"] == "connection"]
        ok = facts and facts[-1]["way"] == "refused" and facts[-1]["why"] == why and got[:1] == b"\x15"
        if fast:
            ok = ok and took < 0.5
        return ok, (got[:10], facts, round(took, 3))

    ok, d = refused_with(hello_bytes(name=None), "no-server-name")
    R.check("no server name: refused at once with a TLS alert", ok, d)
    ok, d = refused_with(hello_bytes(name=b"192.168.1.10"), "address-as-server-name")
    R.check("an address as the server name: refused", ok, d)
    ok, d = refused_with(hello_bytes(name=b"evil.example"), "host-not-on-the-list")
    R.check("a host not on the list: refused at once, never left to time out", ok, d)
    ok, d = refused_with(hello_bytes(name=b"plain.example", ech=True), "encrypted-server-name")
    R.check("the encrypted-name extension towards a host that is not read: refused", ok, d)
    ok, d = refused_with(hello_bytes(split=True), "hello-in-several-records")
    R.check("a ClientHello cut in two records: refused", ok, d)
    ok, d = refused_with(b"GET / HTTP/1.1\r\nHost: echo.example\r\n\r\n", "no-tls-hello")
    R.check("plain HTTP where TLS is expected: refused", ok, d)
    ok, d = refused_with(b"\x16\x03\x01\x00\x05\x02\x00\x00\x01\x00", "no-tls-hello")
    R.check("a TLS record that is not a ClientHello: refused", ok, d)
    ok, d = refused_with(b"\x16\x03\x01\x02\x00\x01\x00\x01\xfc" + b"\xff" * 508, "hello-malformed")
    R.check("a ClientHello of noise: refused", ok, d)

    # The address the computer asked for does not decide where the connection goes.
    s = L.tls("echo.example", dst=("198.51.100.77", 443))
    s.sendall(post("echo.example", b"/ok", method=b"GET"))
    R.check("the host is reached at the address the boundary finds, whatever address the computer asked for", read_reply(s)[0] == 200)
    s.close()

    # A host that is allowed and not read: the program sees the host's own certificate.
    s = L.tls("plain.example", ca=L.path("internet", "authority.pem"))
    cert = s.getpeercert()
    s.sendall(post("plain.example", b"/echo", [b"X-Token: " + PH], b"unread"))
    got = read_reply(s)[3]
    s.close()
    facts = L.record(0.3)
    passed = [f for f in facts if f["kind"] == "connection" and f["way"] == "passed"]
    R.check("an allowed host that is not read passes encrypted: its own certificate, no swap, sizes in the record",
            dict(x[0] for x in cert["issuer"]).get("commonName") == "Silo authority (prototype)" and PH in got and VAL not in got and passed and passed[0]["sent"] > 0, (cert.get("issuer"), passed))

    # What the boundary presents.
    s = L.tls("echo.example")
    der = s.getpeercert(binary_form=True)
    info = s.getpeercert()
    R.check("the certificate presented names the host in subjectAltName", ("DNS", "echo.example") in info["subjectAltName"])
    R.check("TLS 1.3 towards the program, and HTTP/1.1 agreed", s.version() == "TLSv1.3" and s.selected_alpn_protocol() == "http/1.1")
    s.close()
    s = L.tls("echo.example", tls_max=ssl.TLSVersion.TLSv1_2)
    R.check("a program that speaks TLS 1.2 at most", s.version() == "TLSv1.2")
    s.close()
    s = L.tls("echo.example", alpn=("h2", "http/1.1"))
    R.check("a program that offers h2 first is given HTTP/1.1", s.selected_alpn_protocol() == "http/1.1")
    s.close()
    L.record()

    def handshake_fails(why, side, **kw):
        try:
            s = L.tls(**kw)
            s.close()
            return False, "the handshake went through"
        except (ssl.SSLError, OSError) as e:
            err = e
        facts = [f for f in L.record(0.3) if f["kind"] == "handshake-failed"]
        return bool(facts) and facts[-1]["side"] == side and facts[-1]["why"] == why, (str(err)[:80], facts)

    ok, d = handshake_fails("no-common-protocol", "computer", host="echo.example", alpn=("h2",))
    R.check("a program that offers only h2: the handshake fails, and the record says why", ok, d)
    ok, d = handshake_fails("certificate-refused", "computer", host="echo.example", ca=L.path("internet", "authority.pem"))
    R.check("a program that does not trust Silo's authority: recorded as a certificate refused", ok, d)
    try:
        ok, d = handshake_fails("no-common-tls", "computer", host="echo.example", tls_max=ssl.TLSVersion.TLSv1_1, tls_min=ssl.TLSVersion.TLSv1_1)
    except ValueError as e:
        ok, d = True, "this Python cannot offer TLS 1.1 at all: " + str(e)
    R.check("a program that speaks TLS 1.1 only: no common version, recorded", ok, d)

    ok, d = handshake_fails("certificate-for-another-name", "host", host="wrongname.example")
    R.check("a host whose certificate names another host: the program's connection fails, recorded", ok, d)
    ok, d = handshake_fails("certificate-from-an-unknown-authority", "host", host="unknownroot.example")
    R.check("a host whose certificate comes from an authority Silo does not know", ok, d)
    ok, d = handshake_fails("certificate-out-of-date", "host", host="expired.example")
    R.check("a host whose certificate is past its last day", ok, d)
    ok, d = handshake_fails("no-common-tls", "host", host="tls11.example")
    R.check("a host that speaks TLS 1.1 only: refused", ok, d)
    s = L.tls("tls12.example")
    s.sendall(post("tls12.example", b"/ok", method=b"GET"))
    ok = read_reply(s)[0] == 200
    s.close()
    ended = [f for f in L.record(0.2) if f["kind"] == "connection" and f["way"] == "ended"]
    R.check("a host that speaks TLS 1.2 at most is reached with TLS 1.2", ok and ended and ended[-1]["outside"].startswith("TLSv1.2"), ended)

    # The guest's own trust store plays no part: a host the computer would trust is still refused.
    ok, d = handshake_fails("certificate-from-an-unknown-authority", "host", host="unknownroot.example", ca=L.path("unknown", "authority.pem"))
    R.check("what the computer trusts does not make Silo trust a host", ok, d)

    # A real program's ClientHello with a random encrypted-name extension, as Chrome and Firefox send.
    openssl4 = "/opt/homebrew/opt/openssl@4/bin/openssl"
    if os.path.exists(openssl4):
        def s_client(host, *extra):
            p = subprocess.run([openssl4, "s_client", "-proxy", "127.0.0.1:%d" % L.connect_port, "-connect", host + ":443", "-servername", host,
                                "-CAfile", L.ca, "-verify_return_error", "-ign_eof", *extra], input=post(host, b"/ok", [b"Connection: close"], method=b"GET"), capture_output=True, timeout=30)
            return p.stdout + p.stderr
        out = s_client("echo.example", "-ech_grease")
        facts = [f for f in L.record(0.3) if f["kind"] == "connection"]
        R.check("OpenSSL 4.1's client with a random encrypted-name extension, towards a host that is read: the extension is ignored and the exchange works",
                b"HTTP/1.1 200" in out and facts and facts[-1]["way"] == "ended" and facts[-1]["ech"] is True, (out[-200:], facts))
        out = s_client("plain.example", "-ech_grease")
        facts = [f for f in L.record(0.3) if f["kind"] == "connection"]
        R.check("the same client towards an allowed host that is not read: refused, though no name is hidden",
                b"HTTP/1.1 200" not in out and facts and facts[-1]["why"] == "encrypted-server-name", (out[-200:], facts))
    return R.done()


def chunked(body, sizes):
    out, at, i = b"", 0, 0
    while at < len(body):
        n = min(sizes[i % len(sizes)], len(body) - at)
        out += b"%x\r\n" % n + body[at:at + n] + b"\r\n"
        at += n
        i += 1
    return out + b"0\r\n\r\n"


def removal(L):
    R = Results("removal")
    rnd = random.Random(7)
    L.record()

    def fetch(name, raw, cuts=None, pause=0.0):
        L.reply(name, raw, cuts, pause)
        s = L.tls("echo.example")
        s.sendall(post("echo.example", b"/reply/" + name.encode(), method=b"GET"))
        try:
            reply = read_reply(s)
            cut = False
        except EOFError as e:
            reply = (0, {}, e.args[0], e.args[0])
            cut = True
        s.close()
        return reply, cut, L.record(0.1)

    def clean(reply):
        """No 12 bytes in a row of the value are in what the program got."""
        data = reply[2] + reply[3] + repr(reply[1]).encode()
        return not any(VAL[i:i + 12] in data for i in range(len(VAL) - 11))

    filler = lambda n: bytes(rnd.choice(b"abcdefghijklmnopqrstuvwxyz0123456789{}\":, ") for _ in range(n))
    before, after = b'{"account":{"id":7,"token":"', b'"},"more":"' + filler(300) + b'"}'
    plain = before + VAL + after
    want = before + PH + after

    reply, cut, facts = fetch("exact", b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(plain) + plain)
    R.check("the value as it is: replaced by the placeholder, every other byte and the length as they were", reply[3] == want and not cut)

    ok = True
    for sizes in ([1], [2, 3], [7], [11, 1], [12], [13], [64, 5], [1000]):
        reply, cut, facts = fetch("chunks", b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(plain, sizes))
        ok = ok and reply[3] == want and reply[2] == chunked(want, sizes)
    R.check("the value cut by chunks of 1, 2, 3, 7, 11, 12, 13, 64 and 1000 bytes: replaced, and each chunk's size line as it was", ok)

    raw = b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(plain) + plain
    at = raw.index(VAL)
    ok = True
    for k in range(1, len(VAL)):
        reply, cut, facts = fetch("pieces", raw, cuts=[at + k], pause=0.03)
        ok = ok and reply[3] == want
    R.check("the value cut between two deliveries of the host, at each of its %d inner positions: replaced" % (len(VAL) - 1), ok)
    reply, cut, facts = fetch("bytes", raw, cuts=list(range(at - 3, at + len(VAL) + 3)), pause=0.002)
    R.check("the value delivered one byte at a time: replaced", reply[3] == want)

    ok, forms = True, 0
    for url in (False, True):
        for pad in (True, False):
            for lead in (0, 1, 2):
                for tail in (0, 1, 2, 5):
                    inner = os.urandom(lead) + VAL + os.urandom(tail)
                    text = b'{"blob":"' + b64(inner, url, pad) + b'"}'
                    reply, cut, facts = fetch("b64", b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(text) + text)
                    got = reply[3][len(b'{"blob":"'):-2]
                    import base64 as b64mod
                    dec = (b64mod.urlsafe_b64decode if url else b64mod.b64decode)(got + b"=" * (-len(got) % 4))
                    forms += 1
                    ok = ok and dec == inner.replace(VAL, PH) and len(reply[3]) == len(text)
    R.check("the value inside base64, in both alphabets, padded or not, at each alignment (%d cases): what decodes is the placeholder" % forms, ok)

    part = VAL[10:30]
    text = b'{"hint":"' + part + b'","short":"' + VAL[10:21] + b'"}'
    reply, cut, facts = fetch("run", b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(text) + text)
    R.check("20 characters in a row of the value are replaced; 11 in a row are left", reply[3] == b'{"hint":"' + PH[10:30] + b'","short":"' + VAL[10:21] + b'"}', reply[3])

    reply, cut, facts = fetch("header", b"HTTP/1.1 200 OK\r\nX-Echo-Token: " + VAL + b"\r\nSet-Cookie: sid=" + VAL + b"; Path=/\r\nContent-Length: 2\r\n\r\nok")
    R.check("the value in two headers of a reply: replaced in both", reply[1].get("x-echo-token", "").encode() == PH and PH in reply[1].get("set-cookie", "").encode() and clean(reply), reply[1])

    reply, cut, facts = fetch("close", b"HTTP/1.1 200 OK\r\n\r\n" + plain)
    R.check("the value in a reply that ends when the host closes: replaced, and the end of the reply arrives", reply[3] == want)

    trailer = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Token: " + VAL + b"\r\n\r\n"
    reply, cut, facts = fetch("trailer", trailer)
    s = L.tls("echo.example")
    s.sendall(post("echo.example", b"/reply/trailer", method=b"GET"))
    raw_reply = read_all(s)
    s.close()
    R.check("the value in a trailer after a chunked body: replaced", VAL not in raw_reply and b"X-Token: " + PH in raw_reply, raw_reply[-120:])

    sse = b"".join(b"event: e\ndata: {\"n\":%d,\"text\":\"%s\"}\n\n" % (i, filler(40)) for i in range(20))
    sse += b"data: {\"leak\":\"" + VAL + b"\"}\n\n" + b"data: {\"n\":99}\n\n"
    reply, cut, facts = fetch("sse", b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(sse, [37]))
    R.check("the value in one event of a stream: replaced, the other events as they were", reply[3] == sse.replace(VAL, PH))

    # Compressed replies. A short one with its length is held whole and written again; a stream is cut.
    def packers():
        yield "gzip", gzip.compress
        yield "deflate", zlib.compress
        if zstd:
            yield "zstd", zstd.compress
        if os.path.exists("/opt/homebrew/bin/brotli"):
            yield "br", lambda data: subprocess.run(["/opt/homebrew/bin/brotli", "-c"], input=data, capture_output=True, check=True).stdout

    def unpack(coding, data):
        if coding == "gzip":
            return gzip.decompress(data)
        if coding == "deflate":
            return zlib.decompress(data)
        if coding == "zstd":
            return zstd.decompress(data)
        return subprocess.run(["/opt/homebrew/bin/brotli", "-d", "-c"], input=data, capture_output=True, check=True).stdout

    for coding, pack in packers():
        packed = pack(plain)
        head = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: " + coding.encode() + b"\r\n"
        reply, cut, facts = fetch("held", head + b"Content-Length: %d\r\n\r\n" % len(packed) + packed)
        rewritten = [f for f in facts if f["kind"] == "reply-rewritten"]
        try:
            ok = unpack(coding, reply[3]) == want and len(rewritten) == 1 and int(reply[1]["content-length"]) == len(reply[3])
        except Exception as e:
            ok = False
            facts = (e, reply[3][:40])
        R.check(coding + ", short and with its length: held whole, the value replaced, written again in the same coding, recorded as rewritten", ok, facts)

        clean_packed = pack(want)
        reply, cut, facts = fetch("held", head + b"Content-Length: %d\r\n\r\n" % len(clean_packed) + clean_packed)
        R.check(coding + ", with no value in it: forwarded as the host sent it, byte for byte", reply[3] == clean_packed and not any(f["kind"] == "reply-rewritten" for f in facts))

        stream = head + b"Transfer-Encoding: chunked\r\n\r\n" + chunked(packed, [50])
        reply, cut, facts = fetch("stream", stream, cuts=[len(stream) // 3, 2 * len(stream) // 3], pause=0.03)
        cuts = [f for f in facts if f["kind"] == "reply-cut"]
        got_plain = b""
        try:
            got_plain = unpack(coding, reply[3])
        except Exception:
            pass
        R.check(coding + ", as a stream with the value in it: cut before the value, and the record says so",
                cut and cuts and cuts[0]["why"] == "value-in-a-compressed-reply" and clean(reply) and VAL[:12] not in got_plain, (cut, cuts))

        stream = head + b"Transfer-Encoding: chunked\r\n\r\n" + chunked(clean_packed, [50])
        reply, cut, facts = fetch("stream", stream, cuts=[len(stream) // 3, 2 * len(stream) // 3], pause=0.03)
        R.check(coding + ", as a stream with no value in it: forwarded byte for byte", not cut and reply[3] == clean_packed)

    reply, cut, facts = fetch("unknown", b"HTTP/1.1 200 OK\r\nContent-Encoding: compress\r\nContent-Length: 4\r\n\r\nabcd")
    cuts = [f for f in facts if f["kind"] == "reply-cut"]
    R.check("a reply in a coding the boundary does not read, from a host that got a secret: cut", cut and cuts and cuts[0]["why"] == "coding-not-read", cuts)
    reply, cut, facts = fetch("lies", b"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(plain, [100]))
    cuts = [f for f in facts if f["kind"] == "reply-cut"]
    R.check("a reply that says gzip and is not, with the value in it: cut before any of it goes on", cut and clean(reply) and cuts and cuts[0]["why"] == "not-what-its-coding-says", cuts)

    # A bomb: a few kilobytes that unpack to a gigabyte and a half. Memory stays where it was.
    if zstd:
        bomb = zstd.compress(b"\0" * (1 << 20)) * 1500
        stream = b"HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(bomb, [4096])
        rss_before = rss_kb(L.boundary.pid)
        t0 = time.monotonic()
        reply, cut, facts = fetch("bomb", stream)
        took = time.monotonic() - t0
        rss_after = rss_kb(L.boundary.pid)
        cuts = [f for f in facts if f["kind"] == "reply-cut"]
        R.check("%d bytes of zstd that unpack to 1.5 GiB: cut at the limit, and the boundary's memory grew by %d KiB in %.1f s" % (len(bomb), rss_after - rss_before, took),
                cut and cuts and cuts[0]["why"] == "unpacks-past-the-limit" and rss_after - rss_before < 64 * 1024, (cuts, rss_before, rss_after))
    return R.done()


def rss_kb(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(out or 0)


def record_group(L):
    R = Results("record")
    data = L.record_bytes()
    values = [s["value"].encode() for s in lab.SECRETS if s["value"]]
    found = [v for v in values if any(v[i:i + 12] in data for i in range(len(v) - 11))]
    R.check("no line of the record holds 12 bytes in a row of any value (%d lines, %d bytes)" % (data.count(b"\n"), len(data)), not found, found)
    for v in values:
        for enc in (b64(v), b64(v, url=True)):
            found = found or (enc[4:-4] in data)
    R.check("nor a value in base64", not found)
    return R.done()


def sse(docs, done=False):
    out = b"".join(b"event: message\ndata: " + d + b"\n\n" for d in docs)
    return out + (b"data: [DONE]\n\n" if done else b"")


MODEL_CASES = [
    ("api.anthropic.com", b"/v1/messages", "anthropic-messages",
     b'{"model":"claude-fable-5-2","max_tokens":1024,"stream":true,"output_config":{"effort":"high"},"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_0","content":"ok"}]}]}',
     sse([b'{"type":"message_start","message":{"id":"msg_1","model":"claude-fable-5-2-20261101","usage":{"input_tokens":25,"cache_read_input_tokens":9000,"cache_creation_input_tokens":120,"output_tokens":1}}}',
          b'{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"bash","input":{}}}',
          b'{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"command\\":\\"ls\\"}"}}',
          b'{"type":"content_block_stop","index":0}',
          b'{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":64}}']),
     ["model_asked=claude-fable-5-2", "effort=high", "tool_result id=toolu_0 bytes=2"],
     ["model_answered=claude-fable-5-2-20261101", "tokens.input=25", "tokens.cache_read=9000", "tokens.cache_write=120", "tokens.output=64",
      "tool_call index=0 kind=tool_use id=toolu_1 name=bash", "stop=tool_use"]),
    ("api.openai.com", b"/v1/responses", "openai-responses",
     b'{"model":"gpt-6.2-sol","stream":true,"reasoning":{"effort":"medium"},"previous_response_id":"resp_0","input":[{"type":"function_call_output","call_id":"call_0","output":"done"}]}',
     sse([b'{"type":"response.created","response":{"id":"resp_1","status":"in_progress","model":"gpt-6.2-sol-2026-10-01"}}',
          b'{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"shell","arguments":"{\\"cmd\\":\\"ls\\"}"}}',
          b'{"type":"response.completed","response":{"id":"resp_1","status":"completed","model":"gpt-6.2-sol-2026-10-01","usage":{"input_tokens":1200,"input_tokens_details":{"cached_tokens":1024},"output_tokens":30,"output_tokens_details":{"reasoning_tokens":12},"total_tokens":1230}}}']),
     ["model_asked=gpt-6.2-sol", "effort=medium", "previous_reply=resp_0", "tool_result id=call_0 bytes=4"],
     ["reply_id=resp_1", "model_answered=gpt-6.2-sol-2026-10-01", "tool_call index=0 kind=function_call id=call_1 name=shell", "stop=completed",
      "tokens.input=1200", "tokens.cache_read=1024", "tokens.output=30", "tokens.reasoning=12"]),
    ("api.openai.com", b"/v1/chat/completions", "openai-chat",
     b'{"model":"gpt-6.1-terra","stream":true,"reasoning_effort":"low","messages":[{"role":"tool","tool_call_id":"call_0","content":"ok"}]}',
     sse([b'{"id":"chatcmpl-1","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read","arguments":""}}]},"finish_reason":null}]}',
          b'{"id":"chatcmpl-1","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"p\\":1}"}}]},"finish_reason":null}]}',
          b'{"id":"chatcmpl-1","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}',
          b'{"id":"chatcmpl-1","model":"gpt-6.1-terra-2026-09-12","choices":[],"usage":{"prompt_tokens":900,"completion_tokens":40,"total_tokens":940,"prompt_tokens_details":{"cached_tokens":768}}}'], done=True),
     ["model_asked=gpt-6.1-terra", "effort=low", "tool_result id=call_0 bytes=2"],
     ["model_answered=gpt-6.1-terra-2026-09-12", "tool_call index=0 kind=function id=call_1 name=read", "stop=tool_calls", "tokens.input=900", "tokens.cache_read=768", "tokens.output=40"]),
    ("generativelanguage.googleapis.com", b"/v1beta/models/gemini-3.8-flash:streamGenerateContent", "gemini",
     b'{"contents":[{"role":"user","parts":[{"functionResponse":{"name":"ls","response":{"output":"a"}}}]}],"generationConfig":{"thinkingConfig":{"thinkingBudget":2048}}}',
     sse([b'{"candidates":[{"content":{"parts":[{"thought":true,"text":"thinking"},{"functionCall":{"name":"ls","args":{"path":"."}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":500,"candidatesTokenCount":20,"cachedContentTokenCount":256,"thoughtsTokenCount":8,"totalTokenCount":528},"modelVersion":"gemini-3.8-flash","responseId":"r1"}']),
     ["model_asked=gemini-3.8-flash", "thinking_budget=2048", "tool_result id=ls bytes=14"],
     ["tool_call index=0 kind=functionCall id= name=ls", "stop=STOP", "tokens.input=500", "tokens.output=20", "tokens.cache_read=256", "tokens.reasoning=8",
      "model_answered=gemini-3.8-flash", "reasoning_bytes=8"]),
]


def models(L):
    R = Results("models")
    L.record()
    for host, path, fmt, request, stream, want_request, want_reply in MODEL_CASES:
        for coding in ("identity", "gzip"):
            body = stream if coding == "identity" else gzip.compress(stream)
            head = b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nanthropic-ratelimit-unified-5h-utilization: 0.42\r\nx-ratelimit-remaining-tokens: 149000\r\n"
            if coding != "identity":
                head += b"Content-Encoding: gzip\r\n"
            L.reply("model", head + b"Transfer-Encoding: chunked\r\n\r\n" + chunked(body, [97]))
            with open(L.path("replies", "paths.txt"), "w") as f:
                f.write("%s model\n" % path.decode())
            s = L.tls(host)
            req = post(host, path + b"?alt=sse", [b"Content-Type: application/json", b"Authorization: Bearer program-own-token"], request)
            s.sendall(req)
            reply = read_reply(s)
            s.close()
            facts = L.record(0.2)
            got_request = [f["fact"] for f in facts if f["kind"] == "model" and f.get("side") == "request" and "fact" in f]
            got_reply = [f["fact"] for f in facts if f["kind"] == "model" and f.get("side") == "reply" and "fact" in f]
            limits = [f["header"] for f in facts if f["kind"] == "model" and "header" in f]
            formats = [f["format"] for f in facts if f["kind"] == "request"]
            ok = formats == [fmt] and all(w in got_request for w in want_request) and all(w in got_reply for w in want_reply)
            ok = ok and reply[3] == body and L.requests()[-1] == req and len(limits) == 2
            R.check("%s, %s: the request and the reply pass byte for byte, and the record holds the call's facts and the provider's limit headers" % (fmt, coding), ok, (formats, got_request, got_reply, limits))
    os.remove(L.path("replies", "paths.txt"))
    return R.done()


def modes(_):
    """The two other ways to search a reply, each with a boundary of its own: only whole values,
    and runs of 12 that leave out the prefix every key of the kind starts with."""
    R = Results("modes")
    hint = b'{"hint":"' + VAL[:16] + b'","whole":"' + VAL + b'"}'

    def fetch(L, raw):
        L.reply("m", raw)
        s = L.tls("echo.example")
        s.sendall(post("echo.example", b"/reply/m", method=b"GET"))
        try:
            return read_reply(s)[3], False
        except EOFError as e:
            return e.args[0], True
        finally:
            s.close()

    L = Lab("e2e-whole", removal="whole")
    try:
        got, cut = fetch(L, b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(hint) + hint)
        R.check("whole values only: the whole value is replaced, 16 characters of it are left as they came", got == b'{"hint":"' + VAL[:16] + b'","whole":"' + PH + b'"}', got)
        ok = True
        for k in range(1, len(VAL)):
            raw = b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(VAL) + VAL
            L.reply("m", raw, cuts=[len(raw) - len(VAL) + k], pause=0.02)
            s = L.tls("echo.example")
            s.sendall(post("echo.example", b"/reply/m", method=b"GET"))
            ok = ok and read_reply(s)[3] == PH
            s.close()
        R.check("whole values only: the value delivered in two parts, cut at each of its %d inner positions, is replaced" % (len(VAL) - 1), ok)
        packed = gzip.compress(b'{"whole":"' + VAL + b'"}' + os.urandom(3000))
        got, cut = fetch(L, b"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(packed, [64]))
        R.check("whole values only: a compressed stream with the value in it is cut", cut and VAL not in got)
    finally:
        L.stop()

    secrets = [dict(s, known_prefix=5) if s["name"] == "echo" else s for s in lab.SECRETS]
    L = Lab("e2e-prefix", extra={"secrets": secrets})
    try:
        got, cut = fetch(L, b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(hint) + hint)
        R.check("runs of 12 outside the public prefix: a hint of the prefix and 11 characters is left, the whole value is replaced", got == b'{"hint":"' + VAL[:16] + b'","whole":"' + PH + b'"}', got)
        longer = b'{"hint":"' + VAL[:17] + b'"}'
        got, cut = fetch(L, b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(longer) + longer)
        R.check("runs of 12 outside the public prefix: the prefix and 12 characters: the 12 are replaced, the prefix stays", got == b'{"hint":"' + VAL[:5] + PH[5:17] + b'"}', got)
    finally:
        L.stop()
    return R.done()


GROUPS = {"exchange": exchange, "places": places, "refusals": refusals, "tls": tls_group, "removal": removal, "models": models, "record": record_group, "modes": modes}


def main():
    wanted = sys.argv[1:] or list(GROUPS)
    L = Lab("e2e")
    ok = True
    try:
        print("boundary: %s; python %s, %s" % (L.record()[0]["tls"], sys.version.split()[0], ssl.OPENSSL_VERSION), flush=True)
        for name in wanted:
            ok = GROUPS[name](L) and ok
    finally:
        L.stop()
    print("ALL HELD" if ok else "SOMETHING DID NOT HOLD")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
