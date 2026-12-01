#!/usr/bin/env python3
"""The cold boot's numbers from boot-bench.py's boots.jsonl: per kernel, the median and range of
each moment; then paired by round, the difference of the first `ssh true` between two kernels
(median of the per-round differences, 95% interval from 10,000 resamples of the rounds).

    boot-analyze.py boots.jsonl PAIR...      (a pair is A:B, A's time minus B's)
"""
import json, random, re, sys
from collections import defaultdict


def med(xs):
    xs = sorted(xs)
    n = len(xs)
    return xs[n // 2] if n % 2 else (xs[n // 2 - 1] + xs[n // 2]) / 2


def boot_med(xs, n=10000, seed=2):
    rnd = random.Random(seed)
    out = sorted(med([rnd.choice(xs) for _ in xs]) for _ in range(n))
    return out[int(0.025 * n)], out[int(0.975 * n)]


boots = [json.loads(l) for l in open(sys.argv[1])]
ok = [b for b in boots if "ssh" in b]
print("%d boots, %d reached ssh; states: %s; failed units: %s" % (
    len(boots), len(ok), sorted({b.get("state") for b in ok}), sorted({u for b in ok for u in b.get("failed", [])}) or "none"))
by = defaultdict(list)
for b in ok:
    by[b["arm"]].append(b)
print("medians in ms (range): machine built, banner, first ssh true, is-system-running; power-off s; kernel phase s")
for arm, bs in by.items():
    def m(k):
        xs = [b[k] * 1000 for b in bs if b.get(k) is not None]
        return "%5.0f (%5.0f to %5.0f)" % (med(xs), min(xs), max(xs))
    kern = [float(re.search(r"in ([\d.]+)(m?s) \(kernel\)", b["analyze"]).group(1)) / (1000 if "ms (kernel)" in b["analyze"] else 1)
            for b in bs if "(kernel)" in b.get("analyze", "")]
    print("  %-10s built %s  banner %s  ssh %s  running %s  off %.2f  kernel %.3f  n=%d" % (
        arm, m("built"), m("banner"), m("ssh"), m("running"), med([b["off"] for b in bs if b.get("off")]), med(kern), len(bs)))
loads = [b["load0"] for b in boots]
print("host load average at each boot's start: median %.1f, %.1f to %.1f" % (med(loads), min(loads), max(loads)))
for pair in sys.argv[2:]:
    a, b = pair.split(":")
    d = []
    for r in sorted({x["round"] for x in ok}):
        xa = [x["ssh"] for x in by[a] if x["round"] == r]
        xb = [x["ssh"] for x in by[b] if x["round"] == r]
        if xa and xb:
            d.append((xa[0] - xb[0]) * 1000)
    lo, hi = boot_med(d)
    print("  %s minus %s, first ssh true: %+.0f ms [%+.0f, %+.0f] over %d rounds" % (a, b, med(d), lo, hi, len(d)))
