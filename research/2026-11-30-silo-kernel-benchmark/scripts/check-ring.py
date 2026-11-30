#!/usr/bin/env python3
"""Compares the ring's records with what guest-ring-ops.py did.

    check-ring.py OPS.JSON RING.BIN

For each operation: the records of its process that name its inode (number, generation and
device), by kind. For every ext4 record of the run: its jbd2 transaction T must be one that the
commit tracepoints show, T - 1 must have started committing before the record (so T was the
running transaction), and T must have finished committing after it.
"""
import json, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ring import records  # noqa: E402

ops = json.load(open(sys.argv[1]))
recs = [r for r in records(sys.argv[2]) if ops["t_start"] <= r["ts"] <= ops["t_end"]]
pid = ops["pid"]
mine = [r for r in recs if r["tgid"] == pid]
EXT4_DEV = None
ok = True


def kinds(rs):
    out = {}
    for r in rs:
        out[r["kind"]] = out.get(r["kind"], 0) + 1
    return out


def about(o, rs=None):
    rs = mine if rs is None else rs
    # tmpfs has no FS_IOC_GETVERSION: there the generation is not known from inside, and only the
    # inode number and device are compared.
    return [r for r in rs if r.get("ino") == o["ino"] and r.get("dev") == o["dev"] and
            (o["gen"] is None or r.get("gen") == o["gen"])]


print(f"records in the window: {len(recs)}, of the test process: {len(mine)}, all kinds {kinds(recs)}")
for o in ops["ops"]:
    name = f"{o['op']} ({o.get('fs', '')})"
    if "ino" in o:
        if o.get("fs") == "ext4":
            EXT4_DEV = o["dev"]
        got = about(o)
        line = f"{name:52} ino {o['ino']} gen {o['gen']}: {kinds(got)}"
        if o["op"] == "rename_over":
            v = o["victim"]
            line += f"; the inode it replaced: {kinds(about(v))}"
        if o["op"] in ("create_and_1000_writes", "slow_writes_12s"):
            tids = sorted({r['tid'] for r in got if r['kind'] == 'write'})
            line += f"; write reports in {len(tids)} transaction(s) {tids[:6]}"
        print(line)
    elif o["op"] == "connect":
        got = [r for r in mine if r["kind"] == "connect" and o["addr"].split(":")[0] in r.get("addr", "") or
               (r["kind"] == "connect" and o["addr"] == "2001:db8::7" and r.get("addr", "").startswith("[2001:0db8"))]
        print(f"{'connect ' + o['addr']:52} {[r['addr'] for r in got]}")
    elif o["op"] == "fork_exec_exit7":
        forks = [r for r in recs if r["kind"] == "fork" and r["aux32"] == pid]
        kids = {r["tgid"] for r in forks}
        execs = [r for r in recs if r["kind"] == "exec" and r["tgid"] in kids]
        exits = [r for r in recs if r["kind"] == "exit" and r["tgid"] in kids]
        print(f"{'fork, exec /bin/sh, exit 7':52} forks {len(forks)} execs {len(execs)} exits "
              f"{[(r['aux32'] >> 8, r['flags']) for r in exits]} (status >> 8, flags)")

# Transactions.
starts, ends = {}, {}
for c in ops["commits"]:
    (starts if c["ev"] == "start" else ends).setdefault(c["tid"], c["ts"])
# An exec or a mapping changes nothing: its transaction is the program's or file's last change.
CHANGES = {"create", "link", "unlink", "rename", "rename_over", "write", "mmap_write", "setattr", "tmpfile"}
ext4 = [r for r in recs if r.get("dev") == EXT4_DEV and r.get("tid") and r["kind"] in CHANGES]
bad_order, unknown, checked = [], 0, 0
for r in ext4:
    t = r["tid"]
    if t not in ends:
        unknown += 1
        print(f"  transaction {t} not committed within the trace: {r['kind']} by {r['tgid']} at {r['ts']}")
        continue
    checked += 1
    s_prev = starts.get(t - 1)
    if (s_prev is not None and s_prev > r["ts"]) or ends[t] < r["ts"]:
        bad_order.append((r["kind"], t, r["ts"], s_prev, ends[t]))
print(f"ext4 records with a transaction: {len(ext4)}; checked against the commit trace: {checked}; "
      f"transaction never committed in the trace: {unknown}; out of order: {len(bad_order)}")
for b in bad_order[:5]:
    print("  out of order:", b)
print(f"transactions committed during the run: {len(ends)} ({min(ends) if ends else '-'} to {max(ends) if ends else '-'})")
