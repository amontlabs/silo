#!/usr/bin/env python3
"""One line of runs.jsonl from bench.sh: a workload run's elapsed time, the host's load average
before and after, silo-boot's process CPU over the run, and both rings' counters over the run
(absent on kernels without the rings).

    record.py ROUND ARM REP WORKLOAD ELAPSED LOAD0 LOAD1 BOOT STATS_BEFORE STATS_AFTER [U0 U1]
"""
import json, sys

r, arm, rep, w, e, l0, l1, boot = sys.argv[1:9]


def load(s):
    try:
        return json.loads(s or "{}")
    except ValueError:
        return {}


s0, s1 = load(sys.argv[9]), load(sys.argv[10])
d = {"round": int(r), "arm": arm, "rep": int(rep), "workload": w, "elapsed": float(e or "nan"),
     "load0": float(l0), "load1": float(l1), "boot_s": float(boot or "nan")}
if len(sys.argv) > 12:
    d["u0"], d["u1"] = float(sys.argv[11]), float(sys.argv[12])
ru0, ru1 = s0.get("rusage") or {}, s1.get("rusage") or {}
for k in ("utime_us", "stime_us"):
    d[k] = ru1.get(k, 0) - ru0.get(k, 0)
g0, g1 = s0.get("ring") or {}, s1.get("ring") or {}
if g1:
    rings = []
    for i, x1 in enumerate(g1["rings"]):
        x0 = g0["rings"][i]
        kinds = {k: v - x0["kinds"].get(k, 0) for k, v in x1["kinds"].items() if v - x0["kinds"].get(k, 0)}
        rings.append({"records": x1["records"] - x0["records"], "gaps": x1["gaps"] - x0["gaps"],
                      "dropped": x1["dropped"] - x0["dropped"], "host_max_fill": x1["host_max_fill"], "kinds": kinds})
    d["rings"] = rings
    d["records"] = [x["records"] for x in rings]
    d["drain_cpu_ns"] = g1["drain_cpu_ns"] - g0["drain_cpu_ns"]
    h0, h1 = g0["header"], g1["header"]
    d["coalesced"] = h1["coalesced"] - h0["coalesced"]
    d["drops_total"] = [b["drops_total"] - a["drops_total"] for a, b in zip(h0["rings"], h1["rings"])]
print(json.dumps(d))
