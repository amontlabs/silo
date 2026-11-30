#!/usr/bin/env python3
"""Prints the bench's tables (markdown) from raw/<dir>/runs.jsonl.
usage: analyze.py [raw/bench]"""
import collections
import json
import statistics
import sys

d = sys.argv[1] if len(sys.argv) > 1 else "raw/bench"
runs = [json.loads(l) for l in open(f"{d}/runs.jsonl") if l.strip()]
by = collections.defaultdict(list)
for r in runs:
    by[(r["cell"], r["name"])].append(r)
order = ["native", "A-stock-1500", "A-stock-65520", "A-1500", "A-4096", "A-9000", "A-16384", "A-65520",
         "T-65520", "F-65520", "B-1500", "B-65520", "C-1500", "C-65520", "D"]
cells = [c for c in order if any(k[0] == c for k in by)] + sorted({k[0] for k in by} - set(order))


def pct(xs, p):
    xs = sorted(xs)
    if not xs:
        return float("nan")
    i = max(0, min(len(xs) - 1, int(round(p / 100 * len(xs) + 0.5)) - 1))
    return xs[i]


def med(xs):
    xs = [x for x in xs if x is not None]
    return statistics.median(xs) if xs else float("nan")


def f(x, n=2):
    return "–" if x != x else f"{x:.{n}f}"


def vals(c, name, key):
    return [r.get(key) for r in by.get((c, name), []) if r.get(key) is not None and "error" not in r]


def errs(c, name):
    return [r for r in by.get((c, name), []) if "error" in r]


print(f"Runs: {len(runs)} lines, {len(cells)} cells, rounds per cell: "
      + ", ".join(f"{c} {len(by.get((c, 'bulk-up'), []))}" for c in cells) + "\n")

print("### Bulk TCP, one stream (Gbit/s)\n")
print("| Cell | up: median [min–max] | up: 0.5 s intervals p5 / p50 / p95 | down: median [min–max] | down: 0.5 s intervals p5 / p50 / p95 | CPU s per GB, gvproxy / VMM (up; down) | load (median) |")
print("|---|---|---|---|---|---|---|")
for c in cells:
    row = [c]
    cpu = []
    for name in ("bulk-up", "bulk-down"):
        g = vals(c, name, "gbps")
        iv = [x for r in by.get((c, name), []) for x in (r.get("intervals") or [])[1:]]
        row.append(f"{f(med(g))} [{f(min(g) if g else float('nan'))}–{f(max(g) if g else float('nan'))}]" + (f" ({len(errs(c, name))} failed)" if errs(c, name) else ""))
        row.append(f"{f(pct(iv, 5))} / {f(pct(iv, 50))} / {f(pct(iv, 95))}" if iv else "–")
        gb = [r["bytes"] / 1e9 for r in by.get((c, name), []) if r.get("bytes")]
        gc = [r["gvproxy_cpu_s"] / (r["bytes"] / 1e9) for r in by.get((c, name), []) if r.get("bytes")]
        vc = [r["vmm_cpu_s"] / (r["bytes"] / 1e9) for r in by.get((c, name), []) if r.get("bytes")]
        cpu.append(f"{f(med(gc))} / {f(med(vc))}" if gb and c != "native" else "–")
    row.append("; ".join(cpu))
    row.append(f(med([r.get("load_before") for k, rs in by.items() if k[0] == c for r in rs]), 1))
    print("| " + " | ".join(row) + " |")

print("\n### Round trips (ms): 1-byte TCP ping-pong and HTTP keep-alive request\n")
print("| Cell | TCP p50 | TCP p95 | TCP p99 | TCP max | HTTP p50 | HTTP p95 | HTTP p99 | HTTP max |")
print("|---|---|---|---|---|---|---|---|---|")
for c in cells:
    row = [c]
    for name in ("rr", "httprr"):
        row += [f(med(vals(c, name, "p50_ms")), 3), f(med(vals(c, name, "p95_ms")), 3), f(med(vals(c, name, "p99_ms")), 3),
                f(max(vals(c, name, "max_ms") or [float("nan")]), 2)]
    print("| " + " | ".join(row) + " |")

print("\n### New connections\n")
print("| Cell | one after the other: per s (median) | connect p50 / p99 ms | failed (5 s timeout), all rounds | burst of 2,000 by 200: per s (median) | burst: failed, all rounds | burst: over 1 s / over 5 s | burst wall s (median) |")
print("|---|---|---|---|---|---|---|---|")
for c in cells:
    cn = by.get((c, "conn"), [])
    bu = by.get((c, "burst"), [])
    print("| " + " | ".join([
        c, f(med(vals(c, "conn", "per_s")), 0),
        f"{f(med(vals(c, 'conn', 'p50_ms')), 3)} / {f(med(vals(c, 'conn', 'p99_ms')), 3)}",
        f"{sum(r.get('errors', 0) or 0 for r in cn)} of {sum((r.get('n', 0) or 0) + (r.get('errors', 0) or 0) for r in cn)}",
        f(med(vals(c, "burst", "per_s")), 0),
        f"{sum(r.get('errors', 0) or 0 for r in bu)} of {2000 * len(bu)}",
        f"{sum(r.get('over_1s', 0) or 0 for r in bu)} / {sum(r.get('over_5s', 0) or 0 for r in bu)}",
        f(med(vals(c, "burst", "secs")), 2)]) + " |")

print("\n### Workload: a 100 MB download, then 500 fetches of 16 KB (16 at a time)\n")
print("| Cell | 100 MB: s (median [max]) | 500 fetches, 16 kept-alive connections: s (median [max]) | 500 fetches, a new connection each: s (median [max]) | fetch p99 ms (kept-alive / new) | failed fetches, all rounds |")
print("|---|---|---|---|---|---|")
for c in cells:
    w = [r for r in by.get((c, "workload"), []) if "error" not in r]
    def mm(k):
        xs = [r.get(k) for r in w if r.get(k) is not None]
        return f"{f(med(xs), 3)} [{f(max(xs) if xs else float('nan'), 3)}]"
    print("| " + " | ".join([c, mm("big_secs"), mm("keepalive_secs"), mm("fresh_secs"),
                             f"{f(med([r.get('keepalive_p99_ms') for r in w]), 1)} / {f(med([r.get('fresh_p99_ms') for r in w]), 1)}",
                             str(sum((r.get('keepalive_errors') or 0) + (r.get('fresh_errors') or 0) for r in w))]) + " |")

bad = [r for r in runs if "error" in r]
if bad:
    print(f"\n### Failed runs ({len(bad)})\n")
    for r in bad:
        print(f"- {r.get('cell')} round {r.get('round')} {r.get('name')}: {str(r.get('error'))[:160]}")
