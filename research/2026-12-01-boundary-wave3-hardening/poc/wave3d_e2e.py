"""End-to-end reproducers of Wave 3D: the prototype's own boundary binary, real TLS on the
loopback, and its stand-in host (`../../2026-11-30-boundary-tls-parsers-secrets/scripts/`).

A check that prints FAIL is the property broken. Run against the prototype as it is, against
Track 5's fix of finding 1 alone, and against the patch series of this folder:

    SILO_SCRATCH=<dir> SILO_BOUNDARY=<build>/bin/silo-boundary-proto python3.14 wave3d_e2e.py [section...]

Nothing here is a real secret.
"""
import os
import random
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
PROTO = os.environ.get("SILO_PROTO", os.path.join(os.path.dirname(os.path.dirname(HERE)), "2026-11-30-boundary-tls-parsers-secrets"))
sys.path.insert(0, os.path.join(PROTO, "scripts"))
sys.path.insert(0, HERE)
from lab import Lab, Results, secret  # noqa: E402
import w3codecs  # noqa: E402

V = secret("echo")["value"].encode()
PH = secret("echo")["placeholder"].encode()


def request(path, extra=b"", host=b"echo.example"):
    return b"GET " + path + b" HTTP/1.1\r\nHost: " + host + b"\r\nx-token: " + PH + b"\r\n" + extra + b"\r\n"


def recv_for(sock, seconds, until=None):
    sock.settimeout(0.2)
    data = b""
    end = time.time() + seconds
    while time.time() < end:
        try:
            chunk = sock.recv(65536)
        except (socket.timeout, TimeoutError):
            continue
        except (OSError, ssl.SSLError):
            break
        if not chunk:
            break
        data += chunk
        if until and until in data:
            break
    return data


def runs_in(data, value=V, w=12):
    covered = set()
    for i in range(len(value) - w + 1):
        if value[i:i + w] in data:
            covered.update(range(i, i + w))
    return len(covered)


def swapped_upstream(lb):
    reqs = lb.requests()
    return bool(reqs) and V in reqs[-1] and PH not in reqs[-1]


def fetch(lb, name, reply, extra=b"", seconds=5, until=None):
    lb.reply(name, reply)
    lb.record(0.05)
    s = lb.tls("echo.example")
    s.sendall(request(b"/reply/" + name.encode(), extra))
    got = recv_for(s, seconds, until=until)
    s.close()
    return got, lb.record(0.3)


def noted(rec):
    return [(x.get("kind"), x.get("why") or x.get("form")) for x in rec if x.get("kind") in ("reply-cut", "secret-removed", "reply-rewritten")]


def chunked(coded, step=4096):
    out = b""
    for i in range(0, len(coded), step):
        piece = coded[i:i + step]
        out += b"%x\r\n" % len(piece) + piece + b"\r\n"
    return out + b"0\r\n\r\n"


def held_check(r, label, got, rec, swapped):
    print("    %s: the program got %d bytes, %d of the value's %d bytes in runs of 12, whole value %s; record %s"
          % (label, len(got), runs_in(got), len(V), "present" if V in got else "absent", noted(rec)))
    r.check("swap happened on the way out (%s)" % label, swapped)
    r.check("secret-value-never-inside: %s" % label, runs_in(got) == 0, "%d bytes of the value reached the program" % runs_in(got))


# --- zstd: a frame cut short, skippable frames, frames in a row, block edges -------------------

def zstd_truncated(lb, r):
    """A zstd reply that ends, with the connection, in the middle of its last block. The block's
    literals hold the value as it is; no decoder ever decodes them, so the guard never searches
    them. Track 5's walker holds them until the body ends, then lets everything go."""
    from compression import zstd
    noise = random.Random(31).randbytes(24 * 1024)
    body = b'{"token":"' + V + b'","blob":"' + noise * 3 + b'"}\n'
    coded = zstd.compress(body, level=3)
    cut = coded[:len(coded) - 2000]
    print("    zstd frame of %d bytes, cut to %d: the value stored as it is at byte %d" % (len(coded), len(cut), cut.find(V)))
    head_close = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: zstd\r\nConnection: close\r\n\r\n"
    got, rec = fetch(lb, "ztrunc-close", head_close + cut, b"Accept-Encoding: zstd\r\n")
    held_check(r, "a zstd frame cut short by the host's close", got, rec, swapped_upstream(lb))
    head_chunked = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: zstd\r\nTransfer-Encoding: chunked\r\n\r\n"
    got, rec = fetch(lb, "ztrunc-chunked", head_chunked + chunked(cut), b"Accept-Encoding: zstd\r\n")
    held_check(r, "a zstd frame cut short inside a whole chunked body", got, rec, swapped_upstream(lb))


def zstd_skippable(lb, r):
    """A skippable frame carries the value as it is; every zstd decoder steps over it, so the
    guard never searches it, and the walker lets it go once it is whole."""
    from compression import zstd
    clean = zstd.compress(b'{"ok":true,"items":[1,2,3]}\n' * 20)
    for low in (0x0, 0xF):
        coded = w3codecs.zstd_skippable(b"token=" + V, low) + clean
        for framing, name in (("length", "zskip-len-%x" % low), ("chunked", "zskip-chunk-%x" % low)):
            if framing == "length":
                reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nContent-Length: %d\r\n\r\n" % len(coded) + coded
            else:
                reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(coded)
            got, rec = fetch(lb, name, reply, b"Accept-Encoding: zstd\r\n", until=b"\r\n0\r\n\r\n" if framing == "chunked" else clean[-8:])
            held_check(r, "a skippable frame 0x184D2A5%X carrying the value (%s)" % (low, framing), got, rec, swapped_upstream(lb))
    # A skippable frame that says it is 4 GiB long: held, never forwarded whole, and the reply ends.
    huge = struct.pack("<II", 0x184D2A50, 0xFFFFFFFF) + b"x" * 200000
    reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(huge)[:-5]
    got, rec = fetch(lb, "zskip-huge", reply, b"Accept-Encoding: zstd\r\n", seconds=3)
    body = got.partition(b"\r\n\r\n")[2]
    print("    skippable frame of 4 GiB announced, 200 000 bytes sent: the program got %d bytes of body; record %s" % (len(body), noted(rec)))


def zstd_concatenated(lb, r):
    """Two frames in a row, the value split across them: the decoder decodes both, and the guard
    must hold the end of the first while it could be the start of the value."""
    from compression import zstd
    half = len(V) // 2
    for level in (1, 19):
        a = zstd.compress(b'{"token":"' + V[:half], level=level)
        b = zstd.compress(V[half:] + b'"}\n', level=level)
        coded = a + b
        reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(a, 1 << 20)[:-5] + chunked(b, 1 << 20)
        got, rec = fetch(lb, "zcat-%d" % level, reply, b"Accept-Encoding: zstd\r\n")
        held_check(r, "two zstd frames, the value split across them (level %d, chunked)" % level, got, rec, swapped_upstream(lb))
        reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nContent-Length: %d\r\n\r\n" % len(coded) + coded
        got, rec = fetch(lb, "zcatl-%d" % level, reply, b"Accept-Encoding: zstd\r\n")
        held_check(r, "two zstd frames, the value split across them (level %d, held whole)" % level, got, rec, swapped_upstream(lb))


def zstd_edges(lb, r):
    """Raw blocks carrying the value, then a block of the reserved type, a wrong checksum, a
    content size that lies, and a block header split across two TLS records."""
    cases = [
        ("raw blocks, value in the second", w3codecs.zstd_raw_frame([b'{"a":"', b'token=' + V, b'"}'])),
        ("raw block then reserved block type 3", w3codecs.zstd_raw_frame([b'token=' + V, b"zz"], last_type=3)),
        ("raw blocks and a wrong checksum", w3codecs.zstd_raw_frame([b'token=' + V], checksum=True)),
        ("content size says 4, blocks hold more", w3codecs.zstd_raw_frame([b'token=' + V], content_size=4)),
    ]
    for label, coded in cases:
        # One byte per chunk around the block header: headers split across the host's writes.
        reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(coded, 1)
        got, rec = fetch(lb, "zedge", reply, b"Accept-Encoding: zstd\r\n")
        held_check(r, "zstd " + label, got, rec, swapped_upstream(lb))


# --- gzip and brotli: bytes the decoder steps over ---------------------------------------------

def skipped_bytes(lb, r):
    body = b'{"ok":true,"items":[1,2,3]}\n' * 20
    cases = [
        ("gzip", "a gzip file name (FNAME)", w3codecs.gzip_with_header(body, name=b"export-" + V + b".json")),
        ("gzip", "a gzip comment (FCOMMENT)", w3codecs.gzip_with_header(body, comment=b"token=" + V)),
        ("gzip", "a gzip extra field (FEXTRA)", w3codecs.gzip_with_header(body, extra=b"SV" + struct.pack("<H", len(V) + 6) + b"token=" + V)),
        ("br", "a brotli metadata block", w3codecs.brotli_with_metadata(body, b"token=" + V)),
    ]
    for coding, label, coded in cases:
        for framing in ("length", "chunked"):
            if framing == "length":
                reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: " + coding.encode() + b"\r\nContent-Length: %d\r\n\r\n" % len(coded) + coded
                until = coded[-8:]
            else:
                reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: " + coding.encode() + b"\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(coded)
                until = b"\r\n0\r\n\r\n"
            got, rec = fetch(lb, "skipped", reply, b"Accept-Encoding: gzip, br\r\n", until=until)
            held_check(r, "the value in %s (%s)" % (label, framing), got, rec, swapped_upstream(lb))


# --- decompression bombs, every coding -----------------------------------------------------------

def rss_kib(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(out) if out else 0


def bomb_of(coding, mib):
    zeros = b"\0" * (1 << 20)
    if coding == "zstd":
        from compression import zstd
        c = zstd.ZstdCompressor(level=3)
        return b"".join(c.compress(zeros) for _ in range(mib)) + c.flush()
    if coding in ("gzip", "deflate"):
        c = zlib.compressobj(9, zlib.DEFLATED, 31 if coding == "gzip" else 15)
        return b"".join(c.compress(zeros) for _ in range(mib)) + c.flush()
    if coding == "br":
        p = subprocess.Popen(["brotli", "-c", "-q", "5", "-w", "24"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        out = []
        t = threading.Thread(target=lambda: out.append(p.stdout.read()))
        t.start()
        for _ in range(mib):
            p.stdin.write(zeros)
        p.stdin.close()
        t.join()
        p.wait()
        return out[0]
    raise ValueError(coding)


def bombs(lb, r):
    pid = lb.boundary.pid
    for coding, mib in (("zstd", 1000), ("gzip", 900), ("deflate", 900), ("br", 1000)):
        coded = bomb_of(coding, mib)
        for framing in ("length", "chunked"):
            if framing == "length":
                reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: " + coding.encode() + b"\r\nContent-Length: %d\r\n\r\n" % len(coded) + coded
                until = coded[-16:]
            else:
                reply = b"HTTP/1.1 200 OK\r\nContent-Encoding: " + coding.encode() + b"\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(coded, 16384)
                until = b"\r\n0\r\n\r\n"
            lb.reply("bomb", reply)
            for clients in (1, 2):
                time.sleep(0.3)
                base = rss_kib(pid)
                peak = [base]
                stop = threading.Event()

                def sample():
                    while not stop.is_set():
                        peak[0] = max(peak[0], rss_kib(pid))
                        time.sleep(0.01)
                th = threading.Thread(target=sample)
                th.start()
                t0 = time.time()
                socks = [lb.tls("echo.example") for _ in range(clients)]
                for s in socks:
                    s.sendall(request(b"/reply/bomb", b"Accept-Encoding: gzip, deflate, br, zstd\r\n"))
                outs = [recv_for(s, 60, until=until) for s in socks]
                for s in socks:
                    s.close()
                took = time.time() - t0
                time.sleep(0.2)
                stop.set()
                th.join()
                grew = (peak[0] - base) / 1024
                whole = all(o.endswith(until) for o in outs)
                print("    %-7s %-7s %d conn: %8d B coded -> %d MiB; RSS %4d -> peak %4d MiB (+%d) in %.1f s; forwarded whole: %s"
                      % (coding, framing, clients, len(coded), mib, base // 1024, peak[0] // 1024, grew, took, whole))
                r.check("a %s bomb of %d B (%s, %d connection(s)) costs the boundary under %d MiB" % (coding, len(coded), framing, clients, 64 * clients),
                        grew < 64 * clients, "+%d MiB" % grew)


# --- 1xx and 101 heads, trailers, WebSocket frames, h2c and h2 -----------------------------------

def ws_frame(payload, opcode=1, fin=True, rsv=0, mask=None):
    b0 = (0x80 if fin else 0) | (rsv << 4) | opcode
    n = len(payload)
    if n < 126:
        head = bytes([b0, (0x80 if mask is not None else 0) | n])
    elif n < 65536:
        head = bytes([b0, (0x80 if mask is not None else 0) | 126]) + struct.pack(">H", n)
    else:
        head = bytes([b0, (0x80 if mask is not None else 0) | 127]) + struct.pack(">Q", n)
    if mask is not None:
        head += mask
        payload = bytes(c ^ mask[i % 4] for i, c in enumerate(payload))
    return head + payload


def ws_messages(data):
    """The messages and control payloads a WebSocket client reads from `data`."""
    msgs, controls, cur, i = [], [], b"", 0
    while i + 2 <= len(data):
        b0, b1 = data[i], data[i + 1]
        n = b1 & 0x7f
        j = i + 2
        if n == 126:
            n = struct.unpack(">H", data[j:j + 2])[0]
            j += 2
        elif n == 127:
            n = struct.unpack(">Q", data[j:j + 8])[0]
            j += 8
        mask = None
        if b1 & 0x80:
            mask = data[j:j + 4]
            j += 4
        payload = data[j:j + n]
        if mask:
            payload = bytes(c ^ mask[k % 4] for k, c in enumerate(payload))
        if b0 & 0x40:
            try:
                payload = zlib.decompressobj(-15).decompress(payload + b"\x00\x00\xff\xff")
            except zlib.error:
                pass
        op = b0 & 0x0f
        if op >= 8:
            controls.append(payload)
        else:
            cur += payload
            if b0 & 0x80:
                msgs.append(cur)
                cur = b""
        i = j + n
    return msgs, controls


WS_HEAD = (b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           b"Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
WS_REQ = (b"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
          b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n")


def websocket_frames(lb, r):
    half = 20
    cases = [
        ("a message in two fragments, a ping between them", ws_frame(b'{"token":"' + V[:half], fin=False) + ws_frame(b"pp", opcode=9) + ws_frame(V[half:] + b'"}', opcode=0)),
        ("a ping whose payload is the value", ws_frame(b"t=" + V, opcode=9) + ws_frame(b'{"ok":1}')),
        ("a close frame whose reason is the value", ws_frame(b"\x03\xe8" + V, opcode=8)),
        ("a binary message of 70 000 bytes, the value at 65 530", ws_frame(b"x" * 65530 + V + b"y" * 4427, opcode=2)),
        ("a frame the host masked", ws_frame(b'{"token":"' + V + b'"}', mask=b"\x00\x00\x00\x00")),
        ("a message compressed with permessage-deflate (RSV1)", ws_frame(zlib.compressobj(6, zlib.DEFLATED, -15).compress(b'{"token":"' + V + b'"}') + b"", rsv=4)),
    ]
    for label, frames in cases:
        if "RSV1" in label:
            c = zlib.compressobj(6, zlib.DEFLATED, -15)
            body = c.compress(b'{"token":"' + V + b'"}') + c.flush(zlib.Z_SYNC_FLUSH)
            frames = ws_frame(body[:-4], rsv=4)
        got, rec = fetch(lb, "wsf", WS_HEAD + frames, WS_REQ, seconds=4)
        head, _, rest = got.partition(b"\r\n\r\n")
        msgs, controls = ws_messages(rest)
        joined = b"".join(msgs) + b"".join(controls)
        print("    %s: %d bytes of frames reached the program; messages %d, controls %d; value in what a client reads: %s; record %s"
              % (label, len(rest), len(msgs), len(controls), V in joined or runs_in(joined) > 0, noted(rec)))
        r.check("secret-value-never-inside: %s" % label, runs_in(joined) == 0 and runs_in(rest) == 0,
                "a WebSocket client reads %d bytes of the value" % max(runs_in(joined), runs_in(rest)))
    upstream = lb.requests()[-1]
    offered = b"sec-websocket-extensions" in upstream.lower()
    print("    the upgrade request as the host got it offers an extension: %s" % offered)
    r.check("a host that gets a value is offered no WebSocket extension (permessage-deflate)", not offered)


def h2c_and_alpn(lb, r):
    # A program asks for h2c; the host switches and speaks HTTP/2, the value in its 101 head, in a
    # header block and in a DATA frame.
    settings = b"\x00\x00\x00\x04\x00\x00\x00\x00\x00"
    name, value = b"x-echo-token", V
    block = b"\x88" + b"\x10" + bytes([len(name)]) + name + bytes([len(value)]) + value
    headers = struct.pack(">I", len(block))[1:] + b"\x01\x04\x00\x00\x00\x01" + block
    data = b'{"token":"' + V + b'"}'
    dataf = struct.pack(">I", len(data))[1:] + b"\x00\x01\x00\x00\x00\x01" + data
    reply = b"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\nX-Echo-Token: " + V + b"\r\n\r\n" + settings + headers + dataf
    got, rec = fetch(lb, "h2c", reply, b"Connection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: AAMAAABkAARAAAAAAAIAAAAA\r\n", seconds=4)
    print("    h2c: the program got %r; record %s" % (got[:120], noted(rec)))
    r.check("secret-value-never-inside: an h2c switch, the value in its head, a header block and DATA", runs_in(got) == 0,
            "%d bytes of the value reached the program" % runs_in(got))
    r.check("no byte the host sent after its 101 to h2c reaches the program", settings not in got and data not in got)
    # A program that offers only h2 in ALPN.
    try:
        s = lb.tls("echo.example", alpn=("h2",))
        chosen = s.selected_alpn_protocol()
        s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + settings)
        answer = recv_for(s, 3)
        s.close()
        outcome = "handshake done, ALPN %r, preface answered %r" % (chosen, answer[:40])
        refused = chosen != "h2" and b" 400 " in answer[:20]
    except (ssl.SSLError, OSError) as e:
        outcome = "refused in the handshake: " + str(e)[:80]
        refused = True
    print("    a program that offers only h2: %s" % outcome)
    r.check("HTTP/2 is never spoken to the program: h2 not selected, the preface refused", refused)


def heads_and_trailers(lb, r):
    early = b"HTTP/1.1 103 Early Hints\r\nLink: </app.css>; rel=preload\r\nX-Echo-Token: " + V + b"\r\n\r\n"
    final = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
    got, rec = fetch(lb, "early2", early + early + b"HTTP/1.1 100 Continue\r\nX-E: " + V + b"\r\n\r\n" + final, until=b"\r\n\r\nok")
    print("    three interim heads: %d bytes of the value reached the program; record %s" % (runs_in(got), noted(rec)))
    r.check("secret-value-never-inside: the value in 103, 103 and 100 heads", runs_in(got) == 0)
    # A value in an interim head where it changes the framing.
    got, rec = fetch(lb, "early3", b"HTTP/1.1 103 Early Hints\r\n" + V + b": 1\r\n\r\n" + final, until=b"\r\n\r\nok", seconds=3)
    print("    a header named with the value in a 103: the program got %r; record %s" % (got[:60], noted(rec)))
    r.check("secret-value-never-inside: a 103 header named by the value", runs_in(got) == 0)
    from compression import zstd
    import gzip as pygzip
    for coding, coded in (("gzip", pygzip.compress(b'{"ok":true}\n', mtime=0)), ("zstd", zstd.compress(b'{"ok":true}\n')),
                          ("br", w3codecs.brotli_with_metadata(b'{"ok":true}\n', b"m"))):
        wire = b"%x\r\n" % len(coded) + coded + b"\r\n0\r\nX-Echo-Token: " + V + b"\r\nX-Other: " + V[:20] + b"\r\n\r\n"
        got, rec = fetch(lb, "tr-" + coding, b"HTTP/1.1 200 OK\r\nContent-Encoding: " + coding.encode() + b"\r\nTransfer-Encoding: chunked\r\nTrailer: X-Echo-Token\r\n\r\n" + wire,
                         b"Accept-Encoding: gzip, br, zstd\r\n", seconds=2.5)
        tail = got[got.rfind(b"0\r\n"):]
        print("    %s chunked reply, trailer as the program got it: %r; record %s" % (coding, tail[:100], noted(rec)))
        r.check("secret-value-never-inside: the value in the trailer of a %s chunked reply" % coding, runs_in(got) == 0)


# --- names that point at the Mac or its networks ---------------------------------------------------

def tls_via_connect(lb, host, target):
    s = socket.create_connection(("127.0.0.1", lb.connect_port), timeout=20)
    s.sendall(b"CONNECT " + target.encode() + b" HTTP/1.1\r\nHost: " + target.encode() + b"\r\n\r\n")
    got = b""
    while b"\r\n\r\n" not in got:
        chunk = s.recv(1)
        if not chunk:
            raise OSError("proxy closed")
        got += chunk
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx.wrap_socket(s, server_hostname=host)


def private_names(r):
    """Names whose answer is the Mac's own loopback, in an open computer (by the network stack's
    handoff and by CONNECT) and in a limited one whose list names the host."""
    from lab import HOSTS_ALLOWED
    for mode, extra in (("open", None), ("limited", {"allow": HOSTS_ALLOWED + ["localhost"]})):
        lb = Lab(name="wave3d-" + mode, mode=mode, extra=extra)
        try:
            for way in ("handoff", "connect"):
                t0 = time.time()
                outcome = "handshake done"
                try:
                    if way == "handoff":
                        s = lb.tls("localhost", dst=("203.0.113.9", 443), verify=False)
                    else:
                        s = tls_via_connect(lb, "localhost", "localhost:443")
                    s.close()
                except (ssl.SSLError, OSError) as e:
                    outcome = type(e).__name__ + ": " + str(e)[:70]
                took = (time.time() - t0) * 1000
                rec = lb.record(0.3)
                lines = [(x.get("host"), x.get("way"), x.get("why")) for x in rec if x.get("kind") == "connection"]
                print("    %s computer, %s, SNI localhost: %.1f ms, %s; record %s" % (mode, way, took, outcome, lines))
                r.check("device-out-of-reach: %s computer, %s: a name that resolves to the loopback is refused before any connection" % (mode, way),
                        any(x[2] == "name-is-a-private-address" for x in lines),
                        "record says %s" % lines)
        finally:
            lb.stop()


# --- model calls made hard to read -------------------------------------------------------------------

def model_calls(lb, r):
    import json as pyjson
    ph = secret("anthropic")["placeholder"].encode()
    tail = b'"max_tokens":64,"tools":[{"name":"bash"}],"messages":[{"role":"user","content":"hi"}]}'
    cases = [
        ("plain", b'{"model":"claude-opus-5-5",' + tail),
        ("a lone UTF-16 half first", b'{"system":"\\ud800","model":"claude-opus-5-5",' + tail),
        ("a lone low half", b'{"system":"\\udc00x","model":"claude-opus-5-5",' + tail),
        ("NaN before the model", b'{"temperature":NaN,"model":"claude-opus-5-5",' + tail),
        ("the model named twice", b'{"model":"claude-haiku-5-5","model":"claude-opus-5-5",' + tail),
    ]
    lb.record(0.2)
    seen = {}
    for label, body in cases:
        try:
            py = pyjson.loads(body)
            py_model = py.get("model")
        except ValueError as e:
            py_model = "refused: %s" % e
        s = lb.tls("api.anthropic.com")
        s.sendall(b"POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: " + ph +
                  b"\r\ncontent-type: application/json\r\ncontent-length: %d\r\n\r\n" % len(body) + body)
        recv_for(s, 3, until=b"}\n")
        s.close()
        rec = lb.record(0.3)
        facts = [x.get("fact") or ("not_read=%s" % x.get("not_read") if "not_read" in x else None) for x in rec
                 if x.get("kind") == "model" and x.get("side") == "request"]
        seen[label] = facts
        print("    %-28s Python's json reads model %r; the record: %s" % (label, py_model, facts))
    full = lambda f: any("model_asked" in (x or "") for x in f) and any("tools=1" in (x or "") for x in f) and any("messages=1" in (x or "") for x in f)
    r.check("model-traffic-read: a call with a lone UTF-16 half is read in full", full(seen["a lone UTF-16 half first"]))
    r.check("model-traffic-read: a call with a lone low half is read in full", full(seen["a lone low half"]))
    nan = seen["NaN before the model"]
    r.check("record-shows-what-was-sent: a call the boundary cannot read (NaN) is marked as not read",
            full(nan) or any("not_read" in (x or "") for x in nan), "the record holds %s" % nan)
    twice = seen["the model named twice"]
    models = [x for x in twice if x and x.startswith("model_asked")]
    r.check("record-shows-what-was-sent: a model named twice is recorded as the provider's reader takes it (the last), or the call is marked",
            (models and models[-1].endswith("claude-opus-5-5")) or any("not_read" in (x or "") for x in twice) or len(models) > 1,
            "the record holds %s" % twice)


# --- the value sent back in another encoding ----------------------------------------------------------

def pct(value, safe=b"", lower=False):
    out = b""
    for c in value:
        ch = bytes([c])
        if ch.isalnum() and c < 128 or ch in b"-._~" or ch in safe:
            out += ch
        else:
            out += (b"%%%02x" if lower else b"%%%02X") % c
    return out


def reader_views(data):
    """What readers of `data` decode: URL, JSON, JavaScript, HTML and event-stream readers."""
    import html
    import re
    import urllib.parse
    t = data.decode("latin-1")
    js = re.sub(r"\\u([0-9a-fA-F]{4})", lambda m: chr(int(m.group(1), 16)), t)
    js = re.sub(r"\\x([0-9a-fA-F]{2})", lambda m: chr(int(m.group(1), 16)), js).replace("\\/", "/").replace('\\"', '"')
    views = [t, urllib.parse.unquote(t), urllib.parse.unquote(urllib.parse.unquote(t)), js, html.unescape(t),
             re.sub(r"\r?\ndata: ?", "", t), re.sub(r"\r?\ndata: ?", "", js), urllib.parse.unquote_plus(t)]
    return [v.encode("latin-1", "replace") for v in views]


def http_content(data):
    """What a program's HTTP client reads from `data`: the head, then the body with its chunks
    joined and its gzip undone, as far as the bytes go."""
    head, sep, body = data.partition(b"\r\n\r\n")
    if not sep:
        return data
    lower = head.lower()
    if b"transfer-encoding: chunked" in lower:
        out, rest = b"", body
        while rest:
            line, sep2, rest = rest.partition(b"\r\n")
            try:
                n = int(line.split(b";")[0], 16)
            except ValueError:
                break
            if n == 0 or not sep2:
                out += rest
                break
            out += rest[:n]
            rest = rest[n + 2:]
        body = out
    if b"content-encoding: gzip" in lower:
        try:
            body = zlib.decompressobj(31).decompress(body)
        except zlib.error:
            pass
    return head + sep + body


def leaked(data, value=V):
    return max(runs_in(v, value) for d in (data, http_content(data)) for v in reader_views(d))


def escapes(lb, r, mode):
    enc = {
        "percent, upper hex (the swap's own)": pct(V),
        "percent, lower hex": pct(V, lower=True),
        "percent, twice": pct(pct(V)),
        "percent, '/' left as it is (Python's quote)": pct(V, safe=b"/"),
        "JSON \\/": V.replace(b"/", b"\\/"),
        "JSON \\u002B (.NET's encoder)": V.replace(b"+", b"\\u002B"),
        "JSON \\u00XX for every symbol": b"".join(bytes([c]) if bytes([c]).isalnum() else b"\\u%04x" % c for c in V),
        "JavaScript \\x2F": b"".join(bytes([c]) if bytes([c]).isalnum() else b"\\x%02X" % c for c in V),
        "HTML &#x2F; and &#43;": V.replace(b"/", b"&#x2F;").replace(b"+", b"&#43;").replace(b"=", b"&#61;"),
    }
    from compression import zstd
    import gzip as pygzip
    for label, form in enc.items():
        bodies = {
            "a header (Location)": b"HTTP/1.1 302 Found\r\nLocation: https://echo.example/next?key=" + form + b"\r\nContent-Length: 0\r\n\r\n",
            "a plain body": b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % (len(form) + 12) + b'{"k":"' + form + b'"} \n',
            "a gzip body held whole": None,
            "a gzip body that streams": None,
        }
        js = b'{"k":"' + form + b'"}\n'
        gz = pygzip.compress(js, mtime=0)
        bodies["a gzip body held whole"] = b"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: %d\r\n\r\n" % len(gz) + gz
        bodies["a gzip body that streams"] = b"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(gz, 7)
        for where, reply in bodies.items():
            got, rec = fetch(lb, "esc", reply, b"Accept-Encoding: gzip\r\n", seconds=2.5)
            n = leaked(got)
            if n:
                print("    [%s] %s in %s: %d bytes of the value readable; record %s" % (mode, label, where, n, noted(rec)))
            r.check("secret-value-never-inside (%s): %s, in %s" % (mode, label, where), n == 0, "%d bytes readable" % n)
    # An event stream that cuts a line in two.
    half = 25
    sse = b"data: {\"k\":\"" + V[:half] + b"\ndata: " + V[half:] + b"\"}\n\n"
    for where, reply in (("an event stream", b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(sse, 5)),
                         ("an event stream, gzip", b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked(pygzip.compress(sse, mtime=0), 9))):
        got, rec = fetch(lb, "sse", reply, b"Accept-Encoding: gzip\r\n", seconds=2.5)
        n = leaked(got)
        if n:
            print("    [%s] the value cut across two data: lines in %s: %d bytes readable; record %s" % (mode, where, n, noted(rec)))
        r.check("secret-value-never-inside (%s): the value cut across two data: lines, %s" % (mode, where), n == 0, "%d bytes readable" % n)
    # A trailer and a WebSocket message.
    form = V.replace(b"/", b"\\/")
    wire = b"%x\r\n" % 12 + b'{"ok":true}\n' + b"\r\n0\r\nX-Echo: " + pct(V) + b"\r\n\r\n"
    got, rec = fetch(lb, "esc-tr", b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" + wire, seconds=2.5)
    r.check("secret-value-never-inside (%s): percent-encoded in a trailer" % mode, leaked(got) == 0)
    got, rec = fetch(lb, "esc-ws", WS_HEAD + ws_frame(b'{"k":"' + form + b'"}'), WS_REQ, seconds=2.5)
    r.check("secret-value-never-inside (%s): JSON-escaped in a WebSocket message" % mode, leaked(got) == 0, "%d bytes readable; record %s" % (leaked(got), noted(rec)))
    # The record, read back as a reader of JSON reads it.
    r.check("secret-never-written-down (%s): no form of the value in the record" % mode, leaked(lb.record_bytes()) == 0)


def escapes_runs(lb, r):
    escapes(lb, r, "runs")


def escapes_whole(r):
    from lab import SECRETS
    pw = "correct horse+battery staple/9"
    extra = {"secrets": SECRETS + [{"name": "pw", "computer": "c1", "placeholder": "silo-pw-placeholder-000000000x", "value": pw,
                                     "hosts": ["echo.example"], "places": ["header:x-pw"]}]}
    lb = Lab(name="wave3d-whole", removal="whole", extra=extra)
    try:
        escapes(lb, r, "whole")
        # A password with spaces, sent back as a form field writes it.
        form = pw.replace(" ", "+").replace("/", "%2F").encode()
        reply = b"HTTP/1.1 200 OK\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\n\r\n" % (len(form) + 9) + b"password=" + form
        lb.reply("pw", reply)
        s = lb.tls("echo.example")
        s.sendall(b"GET /reply/pw HTTP/1.1\r\nHost: echo.example\r\nx-pw: silo-pw-placeholder-000000000x\r\n\r\n")
        got = recv_for(s, 2.5)
        s.close()
        n = leaked(got, pw.encode())
        print("    [whole] a password with spaces, form-encoded: %d bytes readable" % n)
        r.check("secret-value-never-inside (whole): a password with spaces, form-encoded (+ for space)", n == 0)
    finally:
        lb.stop()


# --- what a computer can make its own helper spend ---------------------------------------------------

def threads_of(pid):
    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True).stdout
    return max(0, len(out.strip().splitlines()) - 1)


def limits(lb, r):
    pid = lb.boundary.pid
    before, rss0 = threads_of(pid), rss_kib(pid)
    socks = []
    for _ in range(400):
        try:
            socks.append(lb.handoff(("203.0.113.9", 443)))
        except OSError:
            break
    time.sleep(1.5)
    during, rss1 = threads_of(pid), rss_kib(pid)
    for s in socks:
        s.close()
    print("    400 connections that send no hello: boundary threads %d -> %d, RSS %d -> %d MiB" % (before, during, rss0 // 1024, rss1 // 1024))
    r.check("connections served at once are bounded: 400 idle connections hold under 300 threads", during < 300, "%d threads" % during)
    # A chunk size past a terabyte.
    got, rec = fetch(lb, "bigchunk", b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n10000000001\r\nabc", seconds=2)
    cuts = [x.get("why") for x in rec if x.get("kind") == "reply-cut"]
    print("    a chunk of 2^40 + 1 bytes from the host: record %s" % cuts)
    r.check("a chunk larger than 2^40 bytes is refused", "bad-chunk-size" in cuts, "record %s" % cuts)


# --- event streams: every field, not only data -----------------------------------------------------

def event_stream(lb, r):
    import gzip as pygzip
    lines = [(b"a comment line", b": keep-alive " + V + b"\n\ndata: {}\n\n"),
             (b"an id field", b"id: " + V + b"\ndata: {}\n\n"),
             (b"an event name", b"event: " + V + b"\ndata: {}\n\n"),
             (b"a retry field", b"retry: " + V + b"\ndata: {}\n\n"),
             (b"a value split by a UTF-8 character cut between chunks", b"data: \xc3\xa9" + V + b"\xc3\xa9\n\n")]
    for label, stream in lines:
        for coding in (b"", b"gzip"):
            body = pygzip.compress(stream, mtime=0) if coding else stream
            head = b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" + (b"Content-Encoding: gzip\r\n" if coding else b"") + b"Transfer-Encoding: chunked\r\n\r\n"
            got, rec = fetch(lb, "sse2", head + chunked(body, 7), b"Accept-Encoding: gzip\r\n", seconds=2.5)
            n = leaked(got)
            if n:
                print("    %s (%s): %d bytes readable; record %s" % (label.decode(), coding.decode() or "identity", n, noted(rec)))
            r.check("secret-value-never-inside: the value in %s of an event stream (%s)" % (label.decode(), coding.decode() or "identity"), n == 0)


SECTIONS = [
    ("ztrunc", "zstd: a frame cut short", zstd_truncated),
    ("zskip", "zstd: skippable frames", zstd_skippable),
    ("zcat", "zstd: frames in a row", zstd_concatenated),
    ("zedge", "zstd: raw, reserved, checksum, content size, split headers", zstd_edges),
    ("skipped", "gzip and brotli: header fields and metadata", skipped_bytes),
    ("bombs", "decompression bombs, every coding", bombs),
    ("heads", "1xx heads and trailers of compressed replies", heads_and_trailers),
    ("ws", "WebSocket frames from a host that got a value", websocket_frames),
    ("h2", "h2c and an h2-only program", h2c_and_alpn),
    ("calls", "model calls made hard to read", model_calls),
    ("escapes", "the value sent back in another encoding (runs)", escapes_runs),
    ("limits", "what a computer can make its own helper spend", limits),
    ("sse", "event streams: every field", event_stream),
]

# Sections that start a boundary of their own.
OWN_LAB = [
    ("private", "names that point at the Mac's loopback", private_names),
    ("escapes-whole", "the value sent back in another encoding (whole)", escapes_whole),
]


def main():
    wanted = sys.argv[1:]
    r = Results("wave 3D end to end")
    lb = Lab(name="wave3d")
    try:
        for name, title, run in SECTIONS:
            if wanted and name not in wanted:
                continue
            print("  -- " + title)
            run(lb, r)
    finally:
        lb.stop()
    for name, title, run in OWN_LAB:
        if wanted and name not in wanted:
            continue
        print("  -- " + title)
        run(r)
    return 0 if r.done() else 1


if __name__ == "__main__":
    sys.exit(main())
