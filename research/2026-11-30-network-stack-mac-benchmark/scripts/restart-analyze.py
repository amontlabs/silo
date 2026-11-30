#!/usr/bin/env python3
"""Per way and per restart: when the computer's new connections stopped and came back, against
the Mac's kill and start times, and what happened to the connection open across the restarts.
usage: restart-analyze.py raw/restart/*.jsonl"""
import json
import sys

print("| Way | Restart | new connections down for (s) | back after the new gvproxy started (s) | long-lived connection | bulk after (up / down Gbit/s) |")
print("|---|---|---|---|---|---|")
for path in sys.argv[1:]:
    way = path.rsplit("/", 1)[-1].removesuffix(".jsonl")
    ev = []
    for l in open(path):
        l = l.strip()
        if l.startswith("{"):
            try:
                ev.append(json.loads(l))
            except json.JSONDecodeError:
                pass
    if any("error" in e for e in ev):
        print(f"| {way} | – | {[e['error'] for e in ev if 'error' in e]} | | | |")
        continue
    kills = [e for e in ev if e.get("kind") == "mac" and e["event"] == "kill"]
    starts = [e for e in ev if e.get("kind") == "mac" and e["event"] == "started"]
    # Where a helper ran, its own log has the exact times it killed and started gvproxy.
    helper = [l.split()[2:4] for l in open(path) if l.startswith("# helper: ")]
    hk = [{"t": float(t)} for t, what in helper if what == "gvproxy-killed"]
    hs = [{"t": float(t)} for t, what in helper if what == "gvproxy-started"][1:]
    if hk:
        kills, starts = hk, hs
    probe = [e for e in ev if e.get("kind") == "probe" and e.get("state") in ("up", "down")]
    longev = [e for e in ev if e.get("kind") == "long"]
    t0 = kills[0]["t"] if kills else 0
    probe_end = max([e["t"] for e in ev if e.get("kind") == "probe"] or [0])
    silent = [e for e in longev if e["event"] == "silent-2s"]
    other = [e for e in longev if e["event"] not in ("open", "silent-2s")]
    parts = []
    if silent:
        parts.append(f"silent from {silent[0]['t'] - t0:+.1f} s ({len(silent)} round trips with no answer in 2 s)")
    parts += [f"{e['event']}{(' ' + e.get('err', '')) if e.get('err') else ''} at {e['t'] - t0:+.1f} s" for e in other]
    longtxt = "; ".join(parts)
    bulk = []
    for e in ev:
        if e.get("kind") == "bulk-after":
            try:
                r = json.loads(e["r"]) if e["r"].startswith("{") else {}
            except json.JSONDecodeError:
                r = {}
            bulk.append(str(r.get("gbps", "failed")))
    for i, k in enumerate(kills):
        st = starts[i]["t"] if i < len(starts) else None
        end = kills[i + 1]["t"] if i + 1 < len(kills) else float("inf")
        downs = [p for p in probe if p["state"] == "down" and k["t"] - 0.4 <= p["t"] < end]
        if not downs:
            last = [p for p in probe if p["t"] < k["t"]]
            still = last and last[-1]["state"] == "down"
            print(f"| {way} | {i + 1} | {'still down from an earlier restart' if still else 'no drop seen'} | | {longtxt if i == 0 else ''} | {' / '.join(bulk) if i == 0 else ''} |")
            continue
        d = downs[0]["t"]
        ups = [p for p in probe if p["state"] == "up" and p["t"] > d and p["t"] < end]
        if ups:
            u = ups[0]["t"]
            print(f"| {way} | {i + 1} | {u - d:.2f} | {u - st:.2f} | {longtxt if i == 0 else ''} | {' / '.join(bulk) if i == 0 else ''} |")
        else:
            print(f"| {way} | {i + 1} | not back by the end of the probe ({probe_end - d:.1f} s and counting) | never | {longtxt if i == 0 else ''} | {' / '.join(bulk) if i == 0 else ''} |")
