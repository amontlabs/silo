#!/usr/bin/env python3
"""The workload benchmark's numbers from runs.jsonl.

    analyze.py runs.jsonl

- Wall time per workload and arm over every run: median, p95 and max (nearest rank).
- Overhead, paired by round: per round, the median of one arm's runs over the median of the
  other's; the median of those ratios over the rounds, with a 95% interval from 10,000
  resamples of the rounds. Pairs: lsm against base (the cost of the reports), base against
  ubuntu (Silo's kernel against Ubuntu's), lsm against ubuntu, and lsmnc against lsm when run.
- The ring on the lsm arms, per workload run: records, records and bytes per second, writes
  coalesced, drops and gaps, the host's peak fill, the drain thread's CPU.
- The host CPU of the whole silo-boot process (the computer's processors and libkrun).
"""
import json, math, random, sys
from collections import defaultdict


def pct(xs, p):
    xs = sorted(xs)
    return xs[max(0, min(len(xs) - 1, math.ceil(p / 100 * len(xs)) - 1))]


def med(xs):
    xs = sorted(xs)
    n = len(xs)
    return xs[n // 2] if n % 2 else (xs[n // 2 - 1] + xs[n // 2]) / 2


def boot_med(xs, n=10000, seed=2):
    rnd = random.Random(seed)
    out = sorted(med([rnd.choice(xs) for _ in xs]) for _ in range(n))
    return out[int(0.025 * n)], out[int(0.975 * n)]


runs = [json.loads(l) for l in open(sys.argv[1])]
runs = [r for r in runs if r["elapsed"] == r["elapsed"]]
for r in runs:
    r["cpu"] = (r["utime_us"] + r["stime_us"]) / 1e6
by = defaultdict(list)
for r in runs:
    by[(r["workload"], r["arm"])].append(r)
W = ["build", "checkout", "npmci", "docker", "smallfiles"]
A = [a for a in ["ubuntu", "base", "lsm", "lsmnc", "lsm2"] if any(r["arm"] == a for r in runs)]
rounds = sorted({r["round"] for r in runs})
print(f"{len(runs)} runs, rounds {rounds}, arms {A}")
loads = [r["load0"] for r in runs]
print(f"host load average (1 min) at the start of each run: median {med(loads):.2f}, min {min(loads):.2f}, max {max(loads):.2f}")
print()
print("Wall time in seconds over all runs")
print(f"{'workload':<11}{'arm':<7}{'n':>4}{'median':>9}{'p95':>9}{'max':>9}{'host cpu':>10}")
for w in W:
    for a in A:
        xs = [r["elapsed"] for r in by[(w, a)]]
        if xs:
            print(f"{w:<11}{a:<7}{len(xs):>4}{med(xs):>9.3f}{pct(xs, 95):>9.3f}{max(xs):>9.3f}{med([r['cpu'] for r in by[(w, a)]]):>10.2f}")
print()


def per_round(w, a):
    out = {}
    for rd in rounds:
        if w == "all five":
            tot = defaultdict(float)
            ok = True
            for x in W:
                xs = [r for r in by[(x, a)] if r["round"] == rd]
                if not xs:
                    ok = False
                for r in xs:
                    tot[r["rep"]] += r["elapsed"]
            if ok and tot:
                out[rd] = med(list(tot.values()))
        else:
            xs = [r["elapsed"] for r in by[(w, a)] if r["round"] == rd]
            if xs:
                out[rd] = med(xs)
    return out


PAIRS = [(x, y) for x, y in [("lsm", "base"), ("base", "ubuntu"), ("lsm", "ubuntu"), ("lsmnc", "lsm"), ("lsm2", "lsm")]
         if x in A and y in A]
print("Overhead paired by round (median of per-round ratios, 95% interval over rounds)")
print(f"{'workload':<11}" + "".join(f"{x + ' vs ' + y:>34}" for x, y in PAIRS))
for w in W + ["all five"]:
    cells = []
    for x, y in PAIRS:
        px, py = per_round(w, x), per_round(w, y)
        rat = [px[rd] / py[rd] - 1 for rd in rounds if rd in px and rd in py]
        if rat:
            lo, hi = boot_med(rat)
            cells.append(f"{med(rat) * 100:+.2f}% [{lo * 100:+.2f}, {hi * 100:+.2f}] n={len(rat)}")
        else:
            cells.append("-")
    print(f"{w:<11}" + "".join(f"{c:>34}" for c in cells))
print()
for a in [a for a in A if a.startswith("lsm")]:
    print(f"The ring on {a}, per workload run (medians; max where said)")
    print(f"{'workload':<11}{'records':>9}{'rec/s':>9}{'KB/s':>8}{'coalesced':>10}{'drops':>6}{'gaps':>5}{'peak fill med/max':>19}{'drain cpu ms':>13}")
    for w in W:
        rs = by[(w, a)]
        if not rs:
            continue
        rec = [r.get("records", 0) for r in rs]
        rate = [r.get("records", 0) / r["elapsed"] for r in rs]
        print(f"{w:<11}{med(rec):>9.0f}{med(rate):>9.0f}{med(rate) * 64 / 1000:>8.0f}{med([r.get('coalesced', 0) for r in rs]):>10.0f}"
              f"{sum(r.get('drops_total', 0) for r in rs):>6}{sum(r.get('gaps', 0) for r in rs):>5}"
              f"{med([r.get('host_max_fill') or 0 for r in rs]):>10.0f} / {max(r.get('host_max_fill') or 0 for r in rs):<7}"
              f"{med([r.get('drain_cpu_ns', 0) / 1e6 for r in rs]):>13.1f}")
    kinds = defaultdict(list)
    for w in W:
        for r in by[(w, a)]:
            for k, v in (r.get("kinds") or {}).items():
                kinds[(w, k)].append(v)
    print("records by kind (median per run):")
    for w in W:
        ks = {k: med(v) for (ww, k), v in kinds.items() if ww == w and med(v) > 0}
        print(f"  {w:<11}" + ", ".join(f"{k} {v:.0f}" for k, v in sorted(ks.items(), key=lambda kv: -kv[1])))
    print()
