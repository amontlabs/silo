#!/usr/bin/env python3
"""One table of every case of raw/hostile/<mode>.txt, modes as columns (markdown).
usage: hostile-summary.py [raw/hostile] [modes...]"""
import os
import sys

d = sys.argv[1] if len(sys.argv) > 1 else "raw/hostile"
modes = sys.argv[2:] or "stock stocknow onmain sealed sealednow sealed-dnsup closed handoff boundary-down".split()
modes = [m for m in modes if os.path.exists(f"{d}/{m}.txt")]
rows, order = {}, []
for m in modes:
    sec = ""
    for l in open(f"{d}/{m}.txt"):
        l = l.rstrip("\n")
        if l.startswith("## "):
            sec = l[3:]
            continue
        if l.startswith("#") or l.startswith(" ") or not l.strip() or l.startswith("killed"):
            continue
        f = l.split(" ", 2)
        k, v = f[0], (f[1] if len(f) > 1 else "")
        if k == "outside-exfil-name-seen-by":
            v = " ".join(f[1:]).strip() or "nobody"
        if k.startswith("outside-sentinel-log"):
            v = f[1] + " events"
        if sec == "fail-closed":
            k = "after-kill: " + k
        if k not in order:
            order.append(k)
        rows.setdefault(k, {})[m] = v
    log = f"{d}/{m}.gvproxy.log"
    n = sum(1 for l in open(log) if "Failed to receive ICMP echo reply" in l) if os.path.exists(log) else "?"
    rows.setdefault("gvproxy-log-pings-forwarded-unanswered", {})[m] = str(n)
if "gvproxy-log-pings-forwarded-unanswered" not in order:
    order.append("gvproxy-log-pings-forwarded-unanswered")
print("| Case | " + " | ".join(modes) + " |")
print("|---|" + "---|" * len(modes))
for k in order:
    print(f"| {k} | " + " | ".join(rows[k].get(m, "–") for m in modes) + " |")
