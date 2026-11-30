#!/usr/bin/env python3
"""How big the ring must be: from the records of the lsm boots and the guest-clock window of each
workload run, the most records written within any window of W milliseconds, for W from 1 ms to
1 s. A host that drains every W ms needs at least that many slots to drop nothing; with 64-byte
records, the bytes follow. Also the repeats a further coalescing would remove.

    ring-windows.py runs.jsonl RINGS_DIR [ARM]

RINGS_DIR holds rR-ARM.bin.zst, the records saved by bench.sh.
"""
import json, os, subprocess, sys
from collections import defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ring import REC, KINDS  # noqa: E402

runs = [json.loads(l) for l in open(sys.argv[1])]
d, arm = sys.argv[2], (sys.argv[3] if len(sys.argv) > 3 else "lsm")
WINS = [1, 10, 100, 1000]
W = ["build", "checkout", "npmci", "docker", "smallfiles"]
peak = defaultdict(list)
repeats = defaultdict(list)
for rd in sorted({r["round"] for r in runs if r["arm"] == arm}):
    path = f"{d}/r{rd}-{arm}.bin.zst"
    if not os.path.exists(path):
        continue
    raw = subprocess.run(["zstd", "-qdc", path], capture_output=True, check=True).stdout
    recs = [REC.unpack_from(raw, i) for i in range(0, len(raw) - len(raw) % 64, 64)]
    ts = [x[1] for x in recs]
    for r in runs:
        if r["arm"] != arm or r["round"] != rd or "u0" not in r:
            continue
        t0, t1 = int(r["u0"] * 1e9) - 10_000_000, int(r["u1"] * 1e9) + 10_000_000
        sel = [x for x in recs if t0 <= x[1] <= t1]
        st = sorted(x[1] for x in sel)
        for wms in WINS:
            w, j, best = wms * 1_000_000, 0, 0
            for i in range(len(st)):
                while st[i] - st[j] > w:
                    j += 1
                best = max(best, i - j + 1)
            peak[(r["workload"], wms)].append(best)
        # Reports that a key of (kind, task, inode, transaction) has already given in this run.
        seen, rep = set(), defaultdict(int)
        for x in sel:
            kind = KINDS[x[2]] if x[2] < len(KINDS) else "?"
            if kind in ("write", "mmap_write", "setattr"):
                key = (x[2], x[5], x[7], x[8], x[9], x[10])
                if key in seen:
                    rep[kind] += 1
                seen.add(key)
        repeats[r["workload"]].append(dict(rep))
print(f"Most records within any window, per workload run (max over runs; arm {arm})")
print(f"{'workload':<11}" + "".join(f"{str(w) + ' ms':>10}" for w in WINS) + "   slots for a 100 ms drain (x2 margin)")
for w in W:
    if (w, 1) not in peak:
        continue
    row = [max(peak[(w, wms)]) for wms in WINS]
    print(f"{w:<11}" + "".join(f"{v:>10}" for v in row) + f"   {2 * row[2]:>8} = {2 * row[2] * 64 / 1024:.0f} KiB")
print()
print("Repeats left after coalescing: a write, page made writable or attribute change whose")
print("(kind, task, inode, generation, transaction, device) an earlier report of the run had (max over runs)")
for w in W:
    rs = repeats.get(w) or []
    tot = defaultdict(int)
    for x in rs:
        for k, v in x.items():
            tot[k] = max(tot[k], v)
    print(f"  {w:<11}{dict(tot)}")
