#!/usr/bin/env python3
"""One line of runs.jsonl from bench.sh: a workload run's elapsed time, the host's load average
before and after, silo-boot's process CPU over the run, and the ring's counters over the run
(null on arms without a ring).

    record.py ROUND ARM REP WORKLOAD ELAPSED LOAD0 LOAD1 BOOT STATS_BEFORE STATS_AFTER [U0 U1]

U0 and U1 are the guest's /proc/uptime before and after the run: its monotonic clock, in seconds.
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
    for k in ("records", "bytes", "gaps", "dropped", "bad", "waits", "drain_cpu_ns"):
        d[k] = g1.get(k, 0) - g0.get(k, 0)
    d["kinds"] = {k: v - (g0.get("kinds") or {}).get(k, 0) for k, v in (g1.get("kinds") or {}).items()}
    h0, h1 = g0.get("header") or {}, g1.get("header") or {}
    d["coalesced"] = h1.get("coalesced", 0) - h0.get("coalesced", 0)
    d["drops_total"] = h1.get("drops_total", 0) - h0.get("drops_total", 0)
    d["host_max_fill"] = g1.get("host_max_fill")
    d["guest_max_fill"] = h1.get("guest_max_fill")
print(json.dumps(d))
