"""Prints the report's tables from the raw results.

    python3 -I analyze.py memory raw/memory     samples.jsonl
    python3 -I analyze.py disk raw/disk         runs.jsonl
    python3 -I analyze.py fork raw/fork [FILE]  forks.jsonl, or FILE in that folder

Percentiles are nearest-rank: with n runs, p95 is the value at rank ceil(0.95 n), so with fewer
than 20 runs p95 and p99 can both be the slowest run.
"""
import collections, json, math, os, statistics, sys

what, d = sys.argv[1], sys.argv[2]


def rows(name):
    with open(os.path.join(d, name)) as f:
        return [json.loads(l) for l in f if l.strip()]


def pct(xs, p):
    xs = sorted(xs)
    return xs[max(0, math.ceil(p / 100 * len(xs)) - 1)]


def stats(xs):
    return {"n": len(xs), "median": statistics.median(xs), "p95": pct(xs, 95), "p99": pct(xs, 99), "max": max(xs), "min": min(xs)}


if what == "memory":
    S = rows("samples.jsonl")
    arms = [a for a in ("off", "default", "replace", "avf", "avfballoon") if any(s["arm"] == a for s in S)]
    by = collections.defaultdict(list)
    for s in S:
        by[(s["arm"], s["scenario"], s["phase"], s["offset_s"])].append(s)

    def med(arm, sc, ph, off, key="footprint_mib"):
        v = [s["mac"][key] for s in by.get((arm, sc, ph, off), [])]
        return statistics.median(v) if v else None

    def f(x):
        return "—" if x is None else "%.0f" % x

    rounds = sorted({s["round"] for s in S})
    print("Rounds: %s. Medians over rounds; MiB of the helper's phys_footprint (ps RSS in brackets)." % rounds)
    for sc, offs in (("touch", (5, 30, 60, 180)), ("touchdrop", (5, 30, 60, 180))):
        print("\n%s: 4 GiB touched then freed%s" % (sc, " (drop_caches right after the free)" if sc == "touchdrop" else ""))
        print("| arm | idle | peak | " + " | ".join("%d s after free" % o for o in offs) + " | given back at 60 s | at 180 s |")
        print("|---" * (5 + len(offs)) + "|")
        for a in arms:
            pk = med(a, sc, "peak", 0)
            cells = [f(med(a, sc, "idle", 0)), f(pk)]
            cells += ["%s [%s]" % (f(med(a, sc, "freed", o)), f(med(a, sc, "freed", o, "rss_mib"))) for o in offs]
            g60 = pk - med(a, sc, "freed", 60) if pk and med(a, sc, "freed", 60) is not None else None
            g180 = pk - med(a, sc, "freed", 180) if pk and med(a, sc, "freed", 180) is not None else None
            print("| %s | %s | %s | %s |" % (a, " | ".join(cells), f(g60), f(g180)))
    offs = (0, 10, 30, 60, 180, 300)
    print("\nwork: Git make -j8 then npm ci --offline, then idle with no drop_caches; then drop_caches")
    print("| arm | idle before | peak during | " + " | ".join("%d s" % o for o in offs) + " | 60 s after drop_caches | build s | npm ci s |")
    print("|---" * (5 + len(offs)) + "|")
    for a in arms:
        pk = [s["peak"]["footprint_mib"] for s in S if s["arm"] == a and s["scenario"] == "work" and s.get("peak")]
        cells = [f(med(a, "work", "idle", 0)), f(statistics.median(pk) if pk else None)]
        cells += [f(med(a, "work", "end", 0))] + [f(med(a, "work", "idle", o)) for o in offs[1:]]
        cells.append(f(med(a, "work", "dropped", 60)))
        e = [s for s in S if s["arm"] == a and s["scenario"] == "work" and s["phase"] == "end"]
        bs = [s["build_s"] for s in e if s.get("build_s")]
        ns = [s["npmci_s"] for s in e if s.get("npmci_s")]
        cells += ["%.1f" % statistics.median(bs) if bs else "—", "%.1f" % statistics.median(ns) if ns else "—"]
        print("| %s | %s |" % (a, " | ".join(cells)))
    loads = [s["load"] for s in S]
    print("\nload average over all samples: median %.1f, min %.1f, max %.1f" % (statistics.median(loads), min(loads), max(loads)))
    print("\nEvery sample, by round:")
    for r in rounds:
        for a in arms:
            for sc in ("touch", "touchdrop", "work"):
                xs = [s for s in S if s["round"] == r and s["arm"] == a and s["scenario"] == sc]
                if xs:
                    print("r%d %-10s %-9s %s" % (r, a, sc, "  ".join("%s%s:%.0f" % (s["phase"][0], s["offset_s"], s["mac"]["footprint_mib"]) for s in xs)))

elif what == "disk":
    X = rows("runs.jsonl")
    key = {"seq-direct": "MBps", "seq-nocache-fsync": "MBps", "seq-nocache-fullfsync": "MBps",
           "rand4k-dsync": "wps", "rand4k-fsync": "wps", "rand4k-fullfsync": "wps"}

    def val(x):
        k = key.get(x["bench"], "s")
        v = x["res"].get(k)
        return v

    by = collections.defaultdict(list)
    loads = collections.defaultdict(list)
    for x in X:
        v = val(x)
        if v is not None:
            by[(x["bench"], x["arm"])].append(v)
            loads[x["arm"]].append(x["load"])
    benches = ["seq-direct", "seq-nocache-fsync", "seq-nocache-fullfsync", "rand4k-dsync", "rand4k-fsync", "rand4k-fullfsync",
               "build", "checkout", "npmci", "smallfiles", "docker"]
    print("Rounds: %s" % sorted({x["round"] for x in X}))
    print("| bench | arm | unit | n | median | p95 | p99 | max (worst) | min |")
    print("|---|---|---|---|---|---|---|---|---|")
    for b in benches:
        for a in ("full", "relaxed", "none", "host"):
            xs = by.get((b, a))
            if not xs:
                continue
            u = key.get(b, "s")
            st = stats(xs)
            worst = st["min"] if u != "s" else st["max"]
            best = st["max"] if u != "s" else st["min"]
            # For throughput, the worst run is the lowest; p95/p99 are taken on the slow side.
            p95 = pct(xs, 5) if u != "s" else st["p95"]
            p99 = pct(xs, 1) if u != "s" else st["p99"]
            print("| %s | %s | %s | %d | %.3f | %.3f | %.3f | %.3f | %.3f |" % (b, a, u, st["n"], st["median"], p95, p99, worst, best))
    print("\nComputer against the Mac (median over median; for seconds, above 1 is slower; for MB/s and writes/s, below 1 is slower):")
    pairs = [("seq-direct", "seq-nocache-fullfsync"), ("seq-direct", "seq-nocache-fsync"), ("rand4k-dsync", "rand4k-fullfsync"),
             ("rand4k-dsync", "rand4k-fsync"), ("build", "build"), ("checkout", "checkout"), ("npmci", "npmci"), ("smallfiles", "smallfiles")]
    print("| computer bench | Mac bench | full | relaxed | none |")
    print("|---|---|---|---|---|")
    for g, h in pairs:
        hm = by.get((h, "host"))
        if not hm:
            continue
        hmed = statistics.median(hm)
        cells = []
        for a in ("full", "relaxed", "none"):
            gm = by.get((g, a))
            cells.append("%.2f" % (statistics.median(gm) / hmed) if gm else "—")
        print("| %s | %s | %s |" % (g, h, " | ".join(cells)))
    print("\nLoad average (1 min) before each run:")
    for a, ls in loads.items():
        print("  %s: median %.1f, min %.1f, max %.1f over %d runs" % (a, statistics.median(ls), min(ls), max(ls), len(ls)))

elif what == "fork":
    F = rows(sys.argv[3] if len(sys.argv) > 3 else "forks.jsonl")
    print("| mode | n | ok | step | median ms | p95 | p99 | max |")
    print("|---|---|---|---|---|---|---|---|")
    for m in ("live", "paused"):
        xs = [x for x in F if x["mode"] == m]
        if not xs:
            continue
        ok = sum(1 for x in xs if x["ok"])
        for k in ("settle_ms", "clone_ms", "source_paused_ms", "spawn_ms", "banner_ms", "ssh_cmd_ms", "ssh_exit_ms"):
            v = [x[k] for x in xs if x.get(k) is not None]
            if v:
                st = stats(v)
                print("| %s | %d | %d | %s | %.1f | %.1f | %.1f | %.1f |" % (m, len(xs), ok, k, st["median"], st["p95"], st["p99"], st["max"]))
    print()
    for k in ("machine_id_new", "hostname_new", "mac_new", "hostkey_new", "marker_found"):
        print("%s: %d of %d" % (k, sum(1 for x in F if x.get(k)), len(F)))
    print("systemd states: %s" % dict(collections.Counter(x.get("systemd") for x in F)))
    print("forks whose kernel log mentions ext4 recovery: %d of %d" % (sum(1 for x in F if x.get("ext4_recovery_lines") not in (None, "0")), len(F)))
    ls = [x["load"] for x in F]
    print("load average: median %.1f, min %.1f, max %.1f" % (statistics.median(ls), min(ls), max(ls)))
