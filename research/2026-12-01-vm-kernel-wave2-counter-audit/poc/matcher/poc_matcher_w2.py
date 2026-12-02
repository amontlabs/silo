"""Synthetic runs against three matchers: match.py of 2026-11-30-kernel-ring-v2-and-matching as
written (orig), with Track 7's fix-bounded-write-account.diff (t7), and with fix-matcher-w2.diff on
top of that (w2). Each case builds a launcher out/ folder in the kernel's v2 record format and prints
every matcher's verdict on the facts or connections it is about, and what the rules of
matching-reports-to-facts expect.

    python3 -I poc_matcher_w2.py ORIG_MATCH_PY T7_MATCH_PY W2_MATCH_PY WORKDIR

Two runs in every case: pser 100 launches run A, pser 200 launches run B. For w2 the launches carry
the run's value from runs.json (the helper's, written outside the computer); for orig and t7, the
ring study's stand-in launch. Records of kinds orig and t7 do not know (udp_send) are left out of
their folders, since their ring reader stops at an unknown kind.
"""
import importlib.util
import json
import os
import struct
import sys

ROOT_DEV, VDA = 0xFD00001, 0xFD00000
PART_OFF = 1048576
F_UDP = 64
TOK = {"A": "a" * 32, "B": "b" * 32}


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


MATCHERS = [("orig", load("m_orig", sys.argv[1])), ("t7", load("m_t7", sys.argv[2])), ("w2", load("m_w2", sys.argv[3]))]
WORK = sys.argv[4]


class Ring:
    def __init__(self, w2):
        self.data, self.seq, self.w2 = b"", 0, w2

    def rec(self, kind, pid=0, pser=0, ino=0, gen=0, tid=0, dev=0, aux32=0, aux=0, flags=0, text=b"", ts=0):
        if kind == 21 and not self.w2:
            return self.seq
        n = (len(text) + 47) // 48
        self.data += struct.pack("<QHHI", self.seq + 1, kind, flags | n << 8, 0)
        self.data += struct.pack("<QIIQIIIIQ", ts, pid, pser, ino, gen, tid, dev, aux32, aux)
        for i in range(n):
            chunk = text[i * 48:(i + 1) * 48]
            self.data += struct.pack("<QHHI", self.seq + 2 + i, 31, i | len(chunk) << 8, 0) + chunk.ljust(48, b"\0")
        start = self.seq
        self.seq += 1 + n
        return start


def ip4le(*o):
    return int.from_bytes(bytes(o), "little")


def launch(r0, w2, pid, pser, run, ts=1):
    r0.rec(1, pid=pid, pser=pser, tid=1, dev=1, ts=ts)
    argv = ["/usr/local/bin/silo-run"] + (["--token", TOK[run]] if w2 else []) + [run, "sh"]
    r0.rec(2, pid=pid, pser=pser, text=("\0".join(argv) + "\0").encode(), ts=ts)


SHADOW = ("500\t1\tdir\t4096\t755\t/home/a\n600\t1\tdir\t4096\t755\t/home/b\n"
          "1000\t7\tfile\t8192\t644\t/home/a/notes.txt\n")


def folder(name, r0, r1, facts, boundary=(), marks=()):
    d = os.path.join(WORK, name)
    os.makedirs(d, exist_ok=True)
    open(os.path.join(d, "ring0.bin"), "wb").write(r0.data)
    open(os.path.join(d, "ring1.bin"), "wb").write(r1.data)
    with open(os.path.join(d, "facts.jsonl"), "w") as f:
        for x in facts:
            f.write(json.dumps(x) + "\n")
    with open(os.path.join(d, "commits.tsv"), "w") as f:
        for c in sorted({x["c"] for x in facts} | {1}):
            f.write("1\t%d\t0.0\t0\t1\t0\n" % c)
    open(os.path.join(d, "shadow-start.tsv"), "w").write(SHADOW)
    open(os.path.join(d, "partition.txt"), "w").write("%d\n" % PART_OFF)
    json.dump({"root_dev": ROOT_DEV}, open(os.path.join(d, "guest.json"), "w"))
    if r0.w2:
        json.dump(TOK, open(os.path.join(d, "runs.json"), "w"))
    for fn, rows in (("boundary.jsonl", boundary), ("marks.jsonl", marks)):
        with open(os.path.join(d, fn), "w") as f:
            for x in rows:
                f.write(json.dumps(x) + "\n")
    return d


def raw(r1, block, pid=600, pser=200, ts=0):
    """A write through /dev/vda of one block of the partition."""
    r1.rec(20, pid=pid, pser=pser, ino=PART_OFF + block * 4096, aux=4096, dev=VDA, ts=ts)


def wfact(c, ino, gen, block, path):
    return {"t": c, "c": c, "op": "write", "ino": ino, "gen": gen, "blocks": 1, "ranges": [[block, 1]], "path": path}


def show(title, expect, build, pick=None):
    print("== " + title)
    for vname, m in MATCHERS:
        w2 = vname == "w2"
        r0, r1 = Ring(w2), Ring(w2)
        launch(r0, w2, 500, 100, "A")
        launch(r0, w2, 600, 200, "B")
        args = build(r0, r1, w2)
        res = m.match(folder("%s-%s" % (title.split()[0], vname), r0, r1, *args))
        if pick == "conn":
            out = ["%s -> %s %s" % (c["boundary"]["sport"], c["as"], c.get("run") or "") for c in res["connections"]]
        else:
            out = ["c%s %s %s %s" % (d["c"], d["op"], d["as"], d.get("run") or "") for d in res["fact_detail"]
                   if pick is None or d["c"] in pick]
        print("  %-4s %s" % (vname, " | ".join(x.strip() for x in out)))
    print("  expect " + expect)


def m1(r0, r1, w2):
    r1.rec(9, pid=500, pser=100, ino=1000, gen=7, tid=10, dev=ROOT_DEV)
    raw(r1, 5000)
    return ([wfact(10, 1000, 7, 5000, "/home/a/notes.txt"), wfact(50, 1000, 7, 5000, "/home/a/notes.txt")],)


show("M1 (Track 7's P1) A wrote notes.txt once; much later B writes its block through /dev/vda",
     "c50 is B's raw write: B, or unattributed; never A", m1, pick={50})


def m2(r0, r1, w2):
    r1.rec(4, pid=500, pser=100, ino=2000, gen=9, tid=10, dev=ROOT_DEV, aux=500, text=b"new.bin")
    r1.rec(9, pid=500, pser=100, ino=2000, gen=9, tid=10, dev=ROOT_DEV)
    raw(r1, 6000)
    return ([{"t": 10, "c": 10, "op": "create", "ino": 2000, "gen": 9, "kind": "file", "size": 0, "mode": "644", "path": "/home/a/new.bin"},
             {"t": 11, "c": 11, "op": "change", "ino": 2000, "gen": 9, "kind": "file", "size": 4096, "mode": "644", "what": "size,blocks", "path": "/home/a/new.bin"},
             wfact(50, 2000, 9, 6000, "/home/a/new.bin")],)


show("M2 A creates and writes new.bin (its data lands as a change of blocks, no write fact); much later B writes its block through /dev/vda",
     "c10, c11 A; c50 B or unattributed, never A (t7 bounds A's account at the first write fact, which is B's)", m2)


def m3(r0, r1, w2):
    r1.rec(9, pid=500, pser=100, ino=1000, gen=7, tid=10, dev=ROOT_DEV)
    raw(r1, 5000)
    return ([{"t": 10, "c": 10, "op": "change", "ino": 1000, "gen": 7, "kind": "file", "size": 8192, "mode": "644", "what": "mtime", "path": "/home/a/notes.txt"},
             wfact(11, 1000, 7, 5000, "/home/a/notes.txt"), wfact(16, 1000, 7, 5001, "/home/a/notes.txt")],)


show("M3 A writes notes.txt in place; before its writeback, B writes another of its blocks through /dev/vda",
     "c11 (B's block) B or unattributed, never A; c16 (A's writeback) A", m3, pick={11, 16})


def m4(r0, r1, w2):
    r1.rec(9, pid=500, pser=100, ino=1000, gen=7, tid=10, dev=ROOT_DEV)
    return ([{"t": 10, "c": 10, "op": "change", "ino": 1000, "gen": 7, "kind": "file", "size": 12288, "mode": "644", "what": "size,mtime", "path": "/home/a/notes.txt"},
             wfact(16, 1000, 7, 5002, "/home/a/notes.txt")],)


show("M4 (Track 7's honest case) A appends; its data reaches the disk at a later writeback commit", "both A", m4)


def m6(r0, r1, w2):
    r1.rec(4, pid=600, pser=200, ino=3000, gen=4, tid=20, dev=ROOT_DEV, aux=600, text=b"copied.bin")
    r1.rec(13, pid=600, pser=200, ino=3000, gen=4, tid=20, dev=ROOT_DEV, aux32=1, aux=0o600 | 0 << 16)
    return ([{"t": 20, "c": 20, "op": "create", "ino": 3000, "gen": 4, "kind": "file", "size": 0, "mode": "600", "path": "/home/b/copied.bin"},
             {"t": 21, "c": 21, "op": "change", "ino": 3000, "gen": 4, "kind": "file", "size": 100000, "mode": "600", "what": "size,blocks", "path": "/home/b/copied.bin"}],)


show("M6 B's chmod copies a 100 KB file up in overlayfs: a create report and a setattr, no write report (Linux 7.0 sends no IN_MODIFY for the copy)",
     "both B", m6)


def m7(r0, r1, w2):
    r1.rec(9, pid=500, pser=100, ino=1000, gen=7, tid=10, dev=ROOT_DEV)
    r1.rec(9, pid=600, pser=200, ino=1000, gen=7, tid=30, dev=ROOT_DEV)
    return ([wfact(10, 1000, 7, 5000, "/home/a/notes.txt"), wfact(32, 1000, 7, 5000, "/home/a/notes.txt")],)


show("M7 B writes notes.txt through a hard link of its own, 20 transactions after A's last write",
     "c10 A; c32 B (keys are inodes: the second name changes nothing)", m7)


def udp(r0, r1, w2, nat):
    r1.rec(14, pid=500, pser=100, ino=ip4le(1, 1, 1, 1), dev=2, aux32=(2 << 16) | 53)
    src, sport = ((172, 17, 0, 2), 5353) if nat else ((192, 168, 127, 2), 41000)
    r0.rec(1, pid=700, pser=300, tid=200, dev=600)
    r1.rec(21, pid=700, pser=300, ino=ip4le(*src) | ip4le(1, 1, 1, 1) << 32, gen=sport | 53 << 16, dev=7)
    e = r1.rec(19, ino=ip4le(192, 168, 127, 2) | ip4le(1, 1, 1, 1) << 32, gen=41000 | 53 << 16, dev=2, aux32=17,
               aux=ip4le(*src) | sport << 32, flags=F_UDP)
    boundary = [{"n": 1, "t": 10, "proto": "udp", "src": "192.168.127.2", "sport": 41000, "dst": "1.1.1.1", "dport": 53}]
    marks = [{"m": 1, "t": 5, "ring": [4, e + 1], "boundary": 0}, {"m": 2, "t": 20, "ring": [4, e + 1], "boundary": 1}]
    return ([], boundary, marks)


show("M8 (Track 7's P2) A connect()s UDP to 1.1.1.1:53; later a process of B sendto()s it from an unconnected socket",
     "B (w2 joins the device report to B's socket by source port; orig and t7 have no such report)",
     lambda r0, r1, w2: udp(r0, r1, w2, False), pick="conn")
show("M9 the same from a Docker container of B: the device sees the translated source port, the socket the original",
     "B, joined by the original source port the device report carries", lambda r0, r1, w2: udp(r0, r1, w2, True), pick="conn")


def m10(r0, r1, w2):
    r1.rec(9, pid=500, pser=100, ino=1000, gen=7, tid=10, dev=ROOT_DEV, ts=50)
    r0.rec(1, pid=700, pser=100, tid=200, dev=600, ts=100)
    r1.rec(9, pid=700, pser=100, ino=1000, gen=7, tid=60, dev=ROOT_DEV, ts=101)
    return ([wfact(10, 1000, 7, 5000, "/home/a/notes.txt"), wfact(60, 1000, 7, 5000, "/home/a/notes.txt")],)


show("M10 (Track 7's P3) the 32-bit serial wraps: a process of B gets serial 100, A's launch's, and writes",
     "c10 A (before the second fork record); c60 B or unattributed, never A", m10)


def m11(r0, r1, w2):
    r0.rec(1, pid=800, pser=300, tid=200, dev=600)
    r0.rec(2, pid=800, pser=300, text=b"/bin/true\0/tmp/silo-run\0A\0")
    r1.rec(9, pid=800, pser=300, ino=1000, gen=7, tid=70, dev=ROOT_DEV)
    return ([wfact(70, 1000, 7, 5000, "/home/a/notes.txt")],)


show("M11 (Track 7's P4) a process of B execs '/bin/true /tmp/silo-run A' and writes", "B", m11)


def m12(r0, r1, w2):
    r0.rec(1, pid=800, pser=300, tid=200, dev=600)
    argv = ["/usr/local/bin/silo-run"] + (["--token", TOK["A"]] if w2 else []) + ["A", "sh"]
    r0.rec(2, pid=800, pser=300, text=("\0".join(argv) + "\0").encode())
    r1.rec(9, pid=800, pser=300, ino=1000, gen=7, tid=70, dev=ROOT_DEV)
    return ([wfact(70, 1000, 7, 5000, "/home/a/notes.txt")],)


show("M12 a process of B reads A's launch from /proc/500/cmdline and execs it again, value included, then writes",
     "B (the first exec carrying A's value is A's launch; later ones start nothing)", m12)
