#!/usr/bin/env python3
"""The workload benchmark's numbers from runs.jsonl (the kernel benchmark's analyze.py, cut to
what this folder compares).

    analyze.py runs.jsonl ARM BASELINE

- Wall time per workload and arm: median and max over every run.
- The overhead of ARM against BASELINE, paired by round: per round, the median of ARM's runs over
  the median of BASELINE's; the median of those ratios over the rounds, with a 95% interval from
  10,000 resamples of the rounds. Also for the five workloads summed per run.
- The host CPU of the whole computer per run, paired the same way: it counts the work done, and
  not the time a processor waited for the host, which this Mac's load made long and uneven.
- The rings per workload run on ARM: records per ring, records per second, coalesced, drops, gaps,
  the host's peak fill, the drain thread's CPU; and the kinds of the reports.
"""
import json, math, random, sys
from collections import defaultdict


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
A, BASE = sys.argv[2], sys.argv[3]
W = ["build", "checkout", "npmci", "docker", "smallfiles"]
by = defaultdict(list)
for r in runs:
    by[(r["arm"], r["workload"])].append(r)
print("wall time, s: median (max), runs")
for w in W:
    print("  %-10s" % w, "  ".join("%s %.3f (%.3f) n=%d" % (a, med([r["elapsed"] for r in by[(a, w)]]),
                                                         max(r["elapsed"] for r in by[(a, w)]), len(by[(a, w)]))
                                 for a in (BASE, A) if by[(a, w)]))
loads = [r["load0"] for r in runs]
print("host load average at the start of a run: median %.1f, %.1f to %.1f" % (med(loads), min(loads), max(loads)))
print("\n%s against %s, paired by round: median ratio [95%% interval]" % (A, BASE))
rounds = sorted({r["round"] for r in runs})


def paired(get):
    ratios = []
    for rd in rounds:
        a, b = get(A, rd), get(BASE, rd)
        if a and b:
            ratios.append(med(a) / med(b) - 1)
    lo, hi = boot_med(ratios)
    return med(ratios), lo, hi, len(ratios)


for w in W:
    m, lo, hi, n = paired(lambda arm, rd: [r["elapsed"] for r in by[(arm, w)] if r["round"] == rd])
    print("  %-10s %+.2f%% [%+.2f%%, %+.2f%%] (%d rounds)" % (w, 100 * m, 100 * lo, 100 * hi, n))
sums = defaultdict(list)
for (arm, w), rs in by.items():
    for r in rs:
        sums[(arm, r["round"], r["rep"])].append(r["elapsed"])
m, lo, hi, n = paired(lambda arm, rd: [sum(v) for (a, r_, _), v in sums.items() if a == arm and r_ == rd and len(v) == 5])
print("  %-10s %+.2f%% [%+.2f%%, %+.2f%%] (%d rounds)" % ("the five", 100 * m, 100 * lo, 100 * hi, n))
print("\nthe host CPU of the whole computer (its processors, libkrun, the drain thread), the same way:")
for w in W:
    cpu = lambda arm: med([(r["utime_us"] + r["stime_us"]) / 1e6 for r in by[(arm, w)]])
    if by[(A, w)] and by[(BASE, w)]:
        m, lo, hi, n = paired(lambda arm, rd: [(r["utime_us"] + r["stime_us"]) / 1e6 for r in by[(arm, w)] if r["round"] == rd])
        print("  %-10s %.2f s against %.2f s: %+.2f%% [%+.2f%%, %+.2f%%]" % (w, cpu(A), cpu(BASE), 100 * m, 100 * lo, 100 * hi))
print("\nthe rings on %s, per workload run: medians (peak over runs)" % A)
for w in W:
    rs = [r for r in by[(A, w)] if "rings" in r]
    if not rs:
        continue
    p = [r["rings"][0]["records"] for r in rs]
    f = [r["rings"][1]["records"] for r in rs]
    dur = [max(r["elapsed"], 1e-3) for r in rs]
    print("  %-10s process %d, file %d slots (records and their pieces); %d/s; coalesced %d; dropped %d; gaps %d; peak fill %d / %d; drain CPU %.1f ms" % (
        w, med(p), med(f), med([(a + b) / d for a, b, d in zip(p, f, dur)]), med([r["coalesced"] for r in rs]),
        sum(sum(r["drops_total"]) for r in rs), sum(x["gaps"] for r in rs for x in r["rings"]),
        max(r["rings"][0]["host_max_fill"] for r in rs), max(r["rings"][1]["host_max_fill"] for r in rs),
        med([r["drain_cpu_ns"] for r in rs]) / 1e6))
    kinds = defaultdict(list)
    for r in rs:
        per_run = defaultdict(int)  # both rings' counts of a kind, for this run
        for x in r["rings"]:
            for k, v in x["kinds"].items():
                per_run[k] += v
        for k, v in per_run.items():
            kinds[k].append(v)
    print("             " + ", ".join("%s %d" % (k, med(v)) for k, v in sorted(kinds.items(), key=lambda kv: -med(kv[1]))))
