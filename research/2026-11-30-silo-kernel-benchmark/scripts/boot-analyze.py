#!/usr/bin/env python3
"""The cold boot numbers from boot-bench.py's boots.jsonl.

    boot-analyze.py boots.jsonl

Per arm, in milliseconds from silo-boot's start: median, min, max over the boots of each
milestone, and systemd-analyze's kernel, initrd and userspace phases; the state systemd reached
and the failed units; the GPIO power-off time and exit status. Then each Silo arm against
ubuntu, paired by round: the median of per-round differences of the time to `ssh true`, with a
95% interval from resampling the rounds.
"""
import json, random, re, sys
from collections import defaultdict


def med(xs):
    xs = sorted(xs)
    n = len(xs)
    return xs[n // 2] if n % 2 else (xs[n // 2 - 1] + xs[n // 2]) / 2


def boot_med(xs, n=10000, seed=3):
    rnd = random.Random(seed)
    out = sorted(med([rnd.choice(xs) for _ in xs]) for _ in range(n))
    return out[int(0.025 * n)], out[int(0.975 * n)]


def phases(s):
    out = {}
    for k in ("kernel", "initrd", "userspace"):
        m = re.search(r"([\d.]+)(ms|s) \(" + k + r"\)", s or "")
        if m:
            out[k] = float(m.group(1)) * (1 if m.group(2) == "ms" else 1000)
    return out


boots = [json.loads(l) for l in open(sys.argv[1])]
arms = []
for b in boots:
    if b["arm"] not in arms:
        arms.append(b["arm"])
by = defaultdict(list)
for b in boots:
    by[b["arm"]].append(b)
print(f"{len(boots)} boots, rounds {sorted({b['round'] for b in boots})}; load average at start: median "
      f"{med([b['load0'] for b in boots]):.1f}, {min(b['load0'] for b in boots):.1f} to {max(b['load0'] for b in boots):.1f}")
print()
cols = ["built", "banner", "ssh", "running"]
print(f"{'arm':<13}{'n':>3}" + "".join(f"{c + ' med (min-max)':>24}" for c in cols) + f"{'off':>8}")
for a in arms:
    bs = [b for b in by[a] if "ssh" in b]
    cells = []
    for c in cols:
        xs = [b[c] * 1000 for b in bs if c in b]
        cells.append(f"{med(xs):>8.0f} ({min(xs):.0f}-{max(xs):.0f})" if xs else "-")
    offs = [b["off"] for b in bs if b.get("off") is not None]
    print(f"{a:<13}{len(bs):>3}" + "".join(f"{c:>24}" for c in cells) + f"{med(offs):>7.2f}s" if offs else "")
print()
print("systemd-analyze, ms (median, min-max)")
for a in arms:
    ph = defaultdict(list)
    for b in by[a]:
        for k, v in phases(b.get("analyze")).items():
            ph[k].append(v)
    print(f"  {a:<13}" + "  ".join(f"{k} {med(v):.0f} ({min(v):.0f}-{max(v):.0f})" for k, v in ph.items()))
print()
print("state, failed units, power-off by the GPIO key")
for a in arms:
    states = defaultdict(int)
    failed = defaultdict(int)
    for b in by[a]:
        states[b.get("state", b.get("error", "?"))] += 1
        for f in b.get("failed", []):
            failed[f] += 1
    codes = defaultdict(int)
    for b in by[a]:
        codes[str(b.get("exit_code"))] += 1
    print(f"  {a:<13}states {dict(states)}  failed {dict(failed) or 'none'}  exit status {dict(codes)}  "
          f"off {min(b['off'] for b in by[a] if b.get('off') is not None):.2f}-{max(b['off'] for b in by[a] if b.get('off') is not None):.2f} s")
print()
rounds = sorted({b["round"] for b in boots})
refs = [a for a in arms if a.startswith("ubuntu")]
pairs = [(a, refs[0]) for a in arms if refs and a != refs[0]]
pairs += [(a, b) for a in arms for b in arms if a.startswith("lsm") and b == "base" + a[3:]]
print("paired by round: difference in ms, median over rounds [95% interval]")
for a, ref in pairs:
    for c in ("banner", "ssh", "running"):
        d = []
        for rd in rounds:
            x = [b[c] for b in by[a] if b["round"] == rd and c in b]
            y = [b[c] for b in by[ref] if b["round"] == rd and c in b]
            if x and y:
                d.append((x[0] - y[0]) * 1000)
        if d:
            lo, hi = boot_med(d)
            print(f"  {a + ' - ' + ref:<24}{c:<8}{med(d):+8.0f} [{lo:+.0f}, {hi:+.0f}]  n={len(d)}")
