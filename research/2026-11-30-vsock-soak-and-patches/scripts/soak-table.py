#!/usr/bin/env python3
"""The soak's tables, from soak-all.sh's output: soak-table.py OUT [BUILD...] (default stock silo).

Prints Markdown: for each build, the raw connections by concurrency, the SSH connections by
concurrency, the forks, and the helper's open descriptors and footprint over each phase.
Latencies are milliseconds from the connect to the connection's end; p95 and p99 are nearest
rank."""
import json, os, sys


def pct(xs, p):
    xs = sorted(xs)
    if not xs:
        return None
    return xs[min(len(xs) - 1, max(0, int(round(p / 100 * len(xs) + 0.5)) - 1))]


def load(path):
    return [json.loads(l) for l in open(path)] if os.path.exists(path) else []


def fmt(x):
    return "–" if x is None else ("%.1f" % x if x < 100 else "%.0f" % x)


def errors(rs):
    e = {}
    for r in rs:
        if not r.get("ok") and not r.get("hang"):
            k = (r.get("err") or r.get("got") or "wrong answer")[:40]
            e[k] = e.get(k, 0) + 1
    return ", ".join("%d %s" % (v, k) for k, v in sorted(e.items(), key=lambda kv: -kv[1])) or "0"


def main():
    out = sys.argv[1]
    builds = sys.argv[2:] or ["stock", "silo"]
    print("### Raw connections (all kinds; echo latency, ms)\n")
    print("| Build | Concurrency | Connections | Stalled | Errors | echo p50 | p95 | p99 | max |")
    print("|---|---|---|---|---|---|---|---|---|")
    for b in builds:
        rs = load("%s/%s/raw/conns.jsonl" % (out, b))
        for c in sorted({r.get("conc") for r in rs if r.get("conc")}):
            cr = [r for r in rs if r.get("conc") == c]
            ms = [r["ms"] for r in cr if r["k"] == "echo" and r.get("ok")]
            print("| %s | %d | %d | %d | %s | %s | %s | %s | %s |" % (
                b, c, len(cr), sum(1 for r in cr if r.get("hang")), errors(cr),
                fmt(pct(ms, 50)), fmt(pct(ms, 95)), fmt(pct(ms, 99)), fmt(max(ms) if ms else None)))
    print("\n### SSH connections (`ssh … echo ok` through `nc -U`, ms)\n")
    print("| Build | Concurrency | Connections | Stalled | Errors | p50 | p95 | p99 | max |")
    print("|---|---|---|---|---|---|---|---|---|")
    for b in builds:
        rs = [r for r in load("%s/%s/ssh/conns.jsonl" % (out, b)) if r["k"] == "ssh"]
        for c in sorted({r.get("conc") for r in rs if r.get("conc")}):
            cr = [r for r in rs if r.get("conc") == c]
            ms = [r["ms"] for r in cr if r.get("ok")]
            print("| %s | %d | %d | %d | %s | %s | %s | %s | %s |" % (
                b, c, len(cr), sum(1 for r in cr if r.get("hang")), errors(cr),
                fmt(pct(ms, 50)), fmt(pct(ms, 95)), fmt(pct(ms, 99)), fmt(max(ms) if ms else None)))
    print("\n### Cold forks of a running source\n")
    print("| Build | Forks | Banner, median ms | First command, median ms | SSH connections | Stalled | Raw connections | Stalled | Errors |")
    print("|---|---|---|---|---|---|---|---|---|")
    for b in builds:
        boots = load("%s/%s/forks/boots.jsonl" % (out, b))
        rs = load("%s/%s/forks/conns.jsonl" % (out, b))
        sshs = [r for r in rs if r["k"].startswith("ssh-") or r["k"] == "ready"]
        sshs = [r for r in sshs if r["k"] != "ssh-writer"]
        raws = [r for r in rs if r["k"] in ("echo", "banner", "gclose", "bulk", "abort", "abortrx", "slow", "sshbanner")]
        print("| %s | %d | %s | %s | %d | %d | %d | %d | %s |" % (
            b, len(boots), fmt(pct([x["banner_ms"] for x in boots if x.get("banner_ms")], 50)),
            fmt(pct([x["ready_ms"] for x in boots if x.get("ready_ms")], 50)),
            len(sshs), sum(1 for r in sshs if r.get("hang")), len(raws), sum(1 for r in raws if r.get("hang")),
            errors(raws)))
    print("\n### The helper over each phase\n")
    print("| Build | Phase | Open descriptors: start → end | phys_footprint MiB: start → end |")
    print("|---|---|---|---|")
    for b in builds:
        for ph in ("raw", "ssh"):
            ss = load("%s/%s/%s/helper-samples.jsonl" % (out, b, ph))
            if ss:
                print("| %s | %s | %s | %s |" % (b, ph, " → ".join(str(s["fds"]) for s in ss),
                                                 " → ".join("%.0f" % s["footprint_mib"] for s in ss)))


main()
