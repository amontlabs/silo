#!/usr/bin/env python3
"""The benchmark's numbers from runs.jsonl: per workload and arm, the distribution of wall time
(median, p95, p99, max over every run), the overhead of each arm against recording off, the host
CPU of the computer's process, the observer's own CPU and the hook's time.

    analyze.py runs.jsonl [boots.jsonl]

The overhead is the difference of medians over the median of `off`, with a 95% interval from
10,000 bootstrap resamples of each arm's runs. Percentiles are nearest-rank: with n runs, p99 is
the largest value whenever n < 100, and p95 is when n < 20.
"""
import json, math, random, sys
from collections import defaultdict

def pct(xs, p):
    xs = sorted(xs)
    k = max(0, min(len(xs) - 1, math.ceil(p / 100 * len(xs)) - 1))
    return xs[k]

def med(xs):
    xs = sorted(xs)
    n = len(xs)
    return xs[n // 2] if n % 2 else (xs[n // 2 - 1] + xs[n // 2]) / 2

def boot_ci(a, b, n=10000, seed=1):
    rnd = random.Random(seed)
    out = []
    for _ in range(n):
        ra = [rnd.choice(a) for _ in a]
        rb = [rnd.choice(b) for _ in b]
        out.append((med(rb) - med(ra)) / med(ra) * 100)
    out.sort()
    return out[int(0.025 * n)], out[int(0.975 * n)]

runs = [json.loads(l) for l in open(sys.argv[1])]
runs = [r for r in runs if r["elapsed"] == r["elapsed"]]
by = defaultdict(list)
for r in runs:
    by[(r["workload"], r["arm"])].append(r)
W = ["build", "checkout", "npmci", "docker", "smallfiles"]
A = ["off", "marks", "tap"]
print(f"{len(runs)} runs, rounds {sorted({r['round'] for r in runs})}")
loads = [r["load0"] for r in runs]
print(f"host load average (1 min) at the start of each run: median {med(loads):.2f}, min {min(loads):.2f}, max {max(loads):.2f}")
print()
print("Wall time in seconds (all runs; nearest-rank percentiles)")
print(f"{'workload':<11}{'arm':<6}{'n':>4}{'median':>9}{'p95':>9}{'p99':>9}{'max':>9}{'overhead':>11}  95% interval")
summary = {}
for w in W:
    base = [r["elapsed"] for r in by[(w, "off")]]
    for a in A:
        xs = [r["elapsed"] for r in by[(w, a)]]
        if not xs:
            continue
        ov, ci = "", ""
        if a != "off" and base:
            o = (med(xs) - med(base)) / med(base) * 100
            lo, hi = boot_ci(base, xs)
            ov, ci = f"{o:+.1f}%", f"[{lo:+.1f}%, {hi:+.1f}%]"
            summary[(w, a)] = (o, lo, hi)
        print(f"{w:<11}{a:<6}{len(xs):>4}{med(xs):>9.3f}{pct(xs, 95):>9.3f}{pct(xs, 99):>9.3f}{max(xs):>9.3f}{ov:>11}  {ci}")
print()
print("Paired by round: in each round the three boots ran back to back, so the load of the Mac is")
print("closest within a round. Per round, the median of an arm's runs over the median of off's; then")
print("the median of those ratios over the rounds, with a 95% interval from resampling the rounds.")
rounds = sorted({r["round"] for r in runs})
def paired(w, a):
    rat = []
    for rd in rounds:
        o = [r["elapsed"] for r in by[(w, "off")] if r["round"] == rd]
        x = [r["elapsed"] for r in by[(w, a)] if r["round"] == rd]
        if o and x:
            rat.append(med(x) / med(o) - 1)
    return rat
def boot_med(xs, n=10000, seed=2):
    rnd = random.Random(seed)
    out = sorted(med([rnd.choice(xs) for _ in xs]) for _ in range(n))
    return out[int(0.025 * n)], out[int(0.975 * n)]
print(f"{'workload':<11}{'arm':<6}{'rounds':>7}{'overhead':>10}  95% interval")
for w in W + ["all five"]:
    for a in ("marks", "tap"):
        if w == "all five":
            # Per round and rep: the sum of the five workloads' times.
            rat = []
            for rd in rounds:
                tot = {}
                for arm in ("off", a):
                    reps = defaultdict(float)
                    for r in runs:
                        if r["round"] == rd and r["arm"] == arm:
                            reps[r["rep"]] += r["elapsed"]
                    tot[arm] = med(list(reps.values())) if reps else None
                if tot["off"] and tot[a]:
                    rat.append(tot[a] / tot["off"] - 1)
        else:
            rat = paired(w, a)
        if not rat:
            continue
        lo, hi = boot_med(rat)
        print(f"{w:<11}{a:<6}{len(rat):>7}{med(rat) * 100:>+9.1f}%  [{lo * 100:+.1f}%, {hi * 100:+.1f}%]")
print()
print("Host CPU of the computer's process during each run (user + system, seconds; median)")
print(f"{'workload':<11}" + "".join(f"{a:>10}" for a in A) + f"{'marks-off':>11}{'tap-off':>10}")
for w in W:
    c = {a: med([(r["utime_us"] + r["stime_us"]) / 1e6 for r in by[(w, a)]]) for a in A if by[(w, a)]}
    print(f"{w:<11}" + "".join(f"{c.get(a, float('nan')):>10.2f}" for a in A)
          + f"{c['marks'] - c['off']:>+11.2f}{c['tap'] - c['off']:>+10.2f}")
print()
print("The observer's own work during each run (medians): its thread's CPU, the hook's time on the")
print("block thread (before_write + written), journal blocks copied, bytes read back from the disk")
print(f"{'workload':<11}{'arm':<6}{'proc CPU ms':>12}{'hook ms':>9}{'written ms':>11}{'hook calls':>11}{'ns/call':>9}{'payload blk':>12}{'read MiB':>9}{'CoW blk':>8}{'txns':>6}{'gaps':>5}")
for w in W:
    for a in ("marks", "tap"):
        rs = by[(w, a)]
        if not rs:
            continue
        g = lambda k: med([r.get(k, 0) for r in rs])
        calls = g("hook_calls")
        hook_total = med([r.get("hook_ns", 0) + r.get("written_ns", 0) for r in rs])
        print(f"{w:<11}{a:<6}{g('proc_cpu_ns') / 1e6:>12.1f}{g('hook_ns') / 1e6:>9.2f}{g('written_ns') / 1e6:>11.2f}{calls:>11.0f}"
              f"{(hook_total / calls if calls else 0):>9.0f}{g('payload_blocks'):>12.0f}{g('bytes_read') / 2**20:>9.1f}{g('cow_blocks'):>8.0f}{g('txns'):>6.0f}{sum(r.get('gaps', 0) for r in rs):>5}")
if len(sys.argv) > 2:
    print()
    print("Per boot, at the end (all workloads, REPS times): observer thread CPU, hook time, gaps, rebuilds")
    for l in open(sys.argv[2]):
        b = json.loads(l)
        p = b["final"].get("proc")
        if not isinstance(p, dict):
            continue
        print(f"round {b['round']} {b['arm']:<6} proc CPU {p['proc_cpu_ns'] / 1e9:6.2f} s  hook {(p['hook_ns'] + p['written_ns']) / 1e9:6.3f} s  "
              f"txns {p['txns']:5}  gaps {p['gaps']}  rebuilds {len(p.get('rebuilds', []))}  facts {p['fact_lines']:8}  "
              f"unowned {p['unowned_blocks']}  transient {p.get('transient_blocks', 0)}  ring high {p['ring_high']}  drops {p['ring_drops']}")
json.dump({f"{w}/{a}": v for (w, a), v in summary.items()}, open("/dev/null", "w"))
