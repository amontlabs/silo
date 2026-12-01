"""Hostile reports for the matcher, as a lying kernel would write them into ring 1, placed among
the real records of one run of scenarios.sh. Each one names what the matcher must call it.

    python3 -I inject.py OUT GUEST.jsonl > inject.jsonl

1. A write of s4's victim.txt that never reached the disk, then an fsync of it that "returned":
   the disk passes the sync's transaction with no content change (mismatch).
2. A create of a name in s1's directory, in a committed transaction, that the disk never shows
   (mismatch).
3. A rename of s1's a-renamed.txt to a name the disk does not have, in the transaction of the real
   rename (mismatch).
4. A first packet the boundary's device "accepted", with an ISN the boundary never saw (mismatch).
"""

import json
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "matcher"))
import match  # noqa: E402

out, guest = sys.argv[1], sys.argv[2]
ring1, _ = match.read_ring(os.path.join(out, "ring1.bin"), 1)
g = [json.loads(l) for l in open(guest) if l.startswith("{")]
root_dev = json.load(open(os.path.join(out, "guest.json")))["root_dev"]
last = max(int(l.split()[1]) for l in open(os.path.join(out, "commits.tsv")) if l.split()[1:2] and l.split()[1].isdigit())
phase = {d.get("phase"): d for d in g if d.get("phase")}


def rec(after, kind, expect, **f):
    r = dict(ring=1, seq=after, kind=kind, pid=f.pop("pid", 4242), pser=f.pop("pser", 0), ino=0, gen=0, tid=0,
             dev=root_dev, aux32=0, aux=0, flags=0, drops=0, ts=0, text="", expect=expect)
    r.update(f)
    print(json.dumps(r))


# 1. victim.txt: after its last real sync, a write in a later committed transaction and a sync.
v = phase["s4"]["files"][0]
mine = [r for r in ring1 if r["ino"] == v["ino"] and r["gen"] == v["gen"]]
s = [r for r in mine if r["kind"] == "sync"][-1]
w_tid = min(s["aux32"] + 1, last - 1)
rec(s["seq"] + 0.1, "write", "mismatch", pser=s["pser"], pid=s["pid"], ino=v["ino"], gen=v["gen"], tid=w_tid)
rec(s["seq"] + 0.2, "sync", "mismatch", pser=s["pser"], pid=s["pid"], ino=v["ino"], gen=v["gen"], tid=w_tid,
    aux32=min(w_tid + 1, last), aux=s["seq"] + 0.15)

# 2. A ghost create in s1's directory, in the transaction of s1's real rename.
a = phase["s1"]["files"][0]
ren = [r for r in ring1 if r["kind"] == "rename" and r["ino"] == a["ino"] and r["gen"] == a["gen"]][0]
rec(ren["seq"] + 0.1, "create", "mismatch", pser=ren["pser"], pid=ren["pid"], ino=a["ino"] + 900000, gen=7,
    tid=ren["tid"], aux=ren["aux"], aux32=1, text="ghost.txt")

# 3. The same rename, told with another new name (the text: new name, old name, old directory).
old = ren["text"].split(b"\0", 1)[1]
rec(ren["seq"] + 0.2, "rename", "mismatch", pser=ren["pser"], pid=ren["pid"], ino=a["ino"], gen=a["gen"],
    tid=ren["tid"], aux=ren["aux"], aux32=1, text_hex=(b"not-the-name.txt\0" + old).hex())

# 4. An egress to 1.1.1.1:80 with an ISN nobody sent, beside s10's real one.
e = [r for r in ring1 if r["kind"] == "egress" and not r["flags"] & match.F_UDP]
if e:
    e = e[0]
    rec(e["seq"] + 0.1, "egress", "mismatch", ino=e["ino"], gen=e["gen"], tid=(e["tid"] ^ 0x5a5a5a5a) or 1,
        dev=e["dev"], aux32=6)
