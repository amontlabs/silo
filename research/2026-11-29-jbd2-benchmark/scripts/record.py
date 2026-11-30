#!/usr/bin/env python3
"""One line of runs.jsonl from bench.sh: a workload run's elapsed time, the host's load average
before and after, and the deltas of silo-observe's stats over the run. `proc` is null when the arm
has no observer.

    record.py ROUND ARM REP WORKLOAD ELAPSED LOAD0 LOAD1 BOOT STATS_BEFORE STATS_AFTER
"""
import json, sys
r, arm, rep, w, e, l0, l1, boot = sys.argv[1:9]
s0, s1 = json.loads(sys.argv[9] or "{}"), json.loads(sys.argv[10] or "{}")
d = {"round": int(r), "arm": arm, "rep": int(rep), "workload": w, "elapsed": float(e or "nan"),
     "load0": float(l0), "load1": float(l1), "boot_s": float(boot)}
ru0, ru1 = s0.get("rusage") or {}, s1.get("rusage") or {}
for k in ("utime_us", "stime_us"):
    d[k] = ru1.get(k, 0) - ru0.get(k, 0)
p0, p1 = s0.get("proc") or {}, s1.get("proc") or {}
for k in ("proc_cpu_ns", "work_ns", "hook_calls", "hook_ns", "hook_bytes", "written_calls", "written_ns", "payload_blocks",
          "ring_drops", "ring_high", "fact_lines", "fact_bytes", "bytes_read", "view_reads", "cow_blocks", "txns",
          "blocks_applied", "gaps", "unowned_blocks", "transient_blocks", "file_blocks", "discard_blocks"):
    if k in p1:
        d[k] = p1[k] - p0.get(k, 0) if k != "ring_high" else p1[k]
print(json.dumps(d))
