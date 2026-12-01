"""After flood.sh: the rate each ring was offered, what each dropped, whether each gap a record
carried equals the kernel's own drop counter, and whether every exec of the spawn loops is in the
process ring with its arguments.

    python3 -I check-flood.py OUT RESULTS
"""
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "matcher"))
import match  # noqa: E402

out, res = sys.argv[1], sys.argv[2]
r0, bad0 = match.read_ring(os.path.join(out, "ring0.bin"), 0)
r1, bad1 = match.read_ring(os.path.join(out, "ring1.bin"), 1)
for phase in ("drain", "stop"):
    a = json.load(open(os.path.join(res, "flood-%s-before.json" % phase)))
    d = json.load(open(os.path.join(res, "flood-%s-during.json" % phase)))
    z = json.load(open(os.path.join(res, "flood-%s-after.json" % phase)))
    secs = 10 if phase == "drain" else 5
    for i, name in ((0, "process"), (1, "file")):
        h0, h1 = a["header"]["rings"][i], z["header"]["rings"][i]
        emitted = h1["head"] - h0["head"]
        dropped = h1["drops_total"] - h0["drops_total"]
        carried = z["rings"][i]["dropped"] - a["rings"][i]["dropped"]
        gaps = z["rings"][i]["gaps"] - a["rings"][i]["gaps"]
        print("%-5s %-7s ring: %9d records written, %9d dropped (%d gaps carrying %d), offered %.2f million/s; peak fill %d of %d" % (
            phase, name, emitted, dropped, gaps, carried, (emitted + dropped) / secs / 1e6,
            d["rings"][i]["host_max_fill"], h1["slots"]))
    flood = open(os.path.join(res, "flood-%s.txt" % phase)).read().split()
    print("%-5s flood: %s operations in %s s, %s per second; the host's load %s" % (phase, flood[1], flood[3], flood[5], flood[-1]))
    if flood[1] == "0":
        print("%-5s flood: FAILED, no operation" % phase)
    ex = [r for r in r0 if r["kind"] == "exec" and r["text"].startswith(b"/bin/true\0%s-" % phase.encode())]
    full = [r for r in ex if r["text"].split(b"\0")[2:5] == [b"x", b"y", b"z"]]
    print("%-5s spawn loop: %d of 2000 execs in the process ring, %d with all their arguments" % (phase, len(ex), len(full)))
sizes = [os.path.getsize(os.path.join(out, "ring%d.bin" % i)) // 64 for i in (0, 1)]
slots = lambda ring: sum(1 + -(-len(r["text"]) // 48) for r in ring)  # a record and its pieces
print("saved: process ring %d records in %d of %d slots, in order (bad: %s); file ring %d records in %d of %d slots (bad: %s)" % (
    len(r0), slots(r0), sizes[0], bad0 or "none", len(r1), slots(r1), sizes[1], bad1 or "none"))
z = json.load(open(os.path.join(res, "flood-stop-after.json")))
for i, (name, ring) in enumerate((("process", r0), ("file", r1))):
    carried = [(r["seq"], r["drops"]) for r in ring if r["drops"]]
    print("%s ring over the boot: gaps %s, dropped by the kernel's count %d" % (
        name, carried or "none", z["header"]["rings"][i]["drops_total"]))
