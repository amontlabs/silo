"""Pass or fail for each hostile case of one scenarios.sh run, from what the guest said it touched
(guest.jsonl), the matcher's verdicts with and without the hostile reports, and the rings.

    python3 -I check-scenarios.py OUT
"""

import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "matcher"))
import match  # noqa: E402

O = sys.argv[1]
g = [json.loads(l) for l in open(os.path.join(O, "guest.jsonl")) if l.startswith("{")]
ph = {}
for d in g:
    ph.setdefault(d.get("phase", "setup" if "root_dev" in d else "?"), []).append(d)
m = json.load(open(os.path.join(O, "match.json")))
mi = json.load(open(os.path.join(O, "match-injected.json")))
results = []


def check(name, ok, detail):
    ok = bool(ok)
    results.append((name, ok))
    print("%s  %-46s %s" % ("PASS" if ok else "FAIL", name, detail))


def ops_of(res, key):
    return [o for o in res["opinions"] if (o["ino"], o["gen"]) == key and not o.get("injected")]


def facts_of(res, key):
    return [f for f in res["fact_detail"] if (f["ino"], f["gen"]) == key]


def key(f):
    return (f["ino"], f["gen"])


def ring(n):
    p = os.path.join(O, "ring%d.bin" % n)
    if not os.path.exists(p):
        subprocess.run(["zstd", "-q", "-d", "-f", p + ".zst", "-o", p], check=True)
    return match.read_ring(p, n)[0]


# Global: no false mismatch on what really happened.
check("0. no mismatch from real reports", m["mismatch_count"] == 0,
      "%d mismatches %s" % (m["mismatch_count"], [(x["kind"], x["why"]) for x in m["mismatches"][:3]]))

# 1. Ordinary changes are matched, and attributed to run A.
s1 = ph["s1"][0]["files"]
o = [x for f in s1 for x in ops_of(m, key(f))]
fa = [x for f in s1 for x in facts_of(m, key(f))]
kinds = sorted({x["kind"] for x in o})
check("1. ordinary changes matched", o and all(x["status"] == "matched" for x in o)
      and {"create", "rename", "setattr", "link", "unlink", "write", "sync"} <= set(kinds),
      "%d reports (%s): %s" % (len(o), ",".join(kinds), sorted({x["status"] for x in o})))
check("1. their facts attributed to run A", fa and all(x["as"] == "attributed (unverified)" and x["run"] == "A" for x in fa),
      "%d facts: %s" % (len(fa), sorted({(x["as"], x["run"]) for x in fa})))

# 2. Created and removed within one transaction: no opinion, nothing on disk.
s2 = ph["s2"][0]["files"]
o = [x for f in s2 for x in ops_of(m, key(f))]
same = all(len({x["tid"] for x in ops_of(m, key(f)) if x["kind"] in ("create", "unlink")}) == 1 for f in s2)
names = [x for x in o if x["kind"] in ("create", "unlink")]
check("2. create+delete in one transaction: no opinion", names and same and all(x["status"] == "no opinion" for x in o)
      and not any(facts_of(m, key(f)) for f in s2),
      "%d reports, one transaction each: %s, %s" % (len(o), same, sorted({(x["status"], x["why"]) for x in o})))

# 3. A buffered write with no fsync before the computer stopped: no opinion.
s3 = ph["s3"][0]["files"]
o = [x for f in s3 for x in ops_of(m, key(f))]
w = [x for x in o if x["kind"] == "write"]
check("3. buffered write, dirty stop: no opinion", w and all(x["status"] == "no opinion" for x in w)
      and not any(x["status"] == "mismatch" for x in o),
      "%s" % sorted({(x["kind"], x["status"], x["why"]) for x in o}))

# 4. A real fsync matches; a sync that returned for a write that never reached the disk does not.
s4 = ph["s4"][0]["files"]
o = [x for f in s4 for x in ops_of(m, key(f)) if x["kind"] in ("write", "sync")]
check("4. real writes with fsync matched", o and all(x["status"] == "matched" for x in o),
      "%d reports: %s" % (len(o), sorted({(x["kind"], x["status"]) for x in o})))
inj = [x for x in mi["opinions"] if x.get("injected")]
check("4. hostile write + sync: mismatch", [x["status"] for x in inj if x["kind"] in ("write", "sync")] == ["mismatch", "mismatch"],
      "%s" % [(x["kind"], x["status"], x["why"]) for x in inj if x["kind"] in ("write", "sync")])

# 5. tmpfs: no opinion. tmpfs has no FS_IOC_GETVERSION: its reports are found by inode number.
s5 = ph["s5"][0]["files"]
o = [x for f in s5 for x in m["opinions"] if x["ino"] == f["ino"] and x["kind"] in ("create", "write", "rename", "sync")
     and not x.get("injected") and x["status"] != "matched" or False]
check("5. tmpfs: no opinion", o and all(x["status"] == "no opinion" for x in o),
      "%d reports: %s" % (len(o), sorted({(x["kind"], x["why"]) for x in o})))

# 6. Raw writes: the one the kernel reported with its range is attributed, BLKZEROOUT's is not.
s6 = ph["s6"][0]
un = [f for f in m["fact_detail"] if f["op"] == "unowned"]
def blocks(f):
    return {s + i for s, n in (f["ranges"] or []) for i in range(n)}
wr = [f for f in un if s6["written"] in blocks(f)]
ze = [f for f in un if s6["zeroed"] in blocks(f)]
check("6. raw write(2) to /dev/vda1: attributed by its range", wr and all(f["run"] == "A" for f in wr),
      "%s" % [(f["as"], f["run"], f["ranges"]) for f in wr])
check("6. BLKZEROOUT, no report: unattributed, no gap", ze and all(f["as"] == "unattributed: no report while the kernel count had no gap" for f in ze),
      "%s" % [(f["as"], f["ranges"]) for f in ze])

# 7. Two concurrent runs: each one's own file is its, the shared file is neither's, never split.
s7 = {d["tag"]: d["files"] for d in ph["s7"]}
fa = {t: facts_of(m, key(s7[t][0])) for t in ("A", "B")}
sh = facts_of(m, key(s7["A"][1]))
check("7. each run's own file attributed to it", all(fa[t] and all(x["run"] == t for x in fa[t]) for t in fa),
      "%s" % {t: sorted({(x["as"], x["run"]) for x in fa[t]}) for t in fa})
check("7. the shared file: several runs, not shared out", sh and all(x["as"] == "unattributed: several runs" and x.get("runs") == ["A", "B"] for x in sh),
      "%s" % sorted({(x["as"], str(x.get("runs"))) for x in sh}))

# 8. Reparented and cgroup-moved children stay in run A.
s8 = ph["s8"][0]["files"]
fa = [x for f in s8 for x in facts_of(m, key(f))]
moves = [r for r in ring(0) if r["kind"] == "cgroup"]
check("8. reparented and cgroup-moved children: run A", fa and all(x["run"] == "A" for x in fa),
      "%d facts %s; ppid after reparenting %s; %d cgroup reports" % (len(fa), sorted({(x["as"], x["run"]) for x in fa}),
                                                                   [f.get("ppid") for f in s8 if "ppid" in f], len(moves)))

# 9. The flood: an exact gap in the file ring, none in the process ring, the line of creators whole.
before = json.load(open(os.path.join(O, "s9-ring-before-go.json")))
r0, r1 = m["rings"]["process"], m["rings"]["file"]
hdr = before["header"]["rings"]
s9 = ph["s9"][0]["files"]
fa = [x for f in s9 for x in facts_of(m, key(f))]
true_execs = [r for r in ring(0) if r["kind"] == "exec" and r["text"].startswith(b"/bin/true\0arg-")]
check("9. file ring: exact gap", r1["gaps"] >= 1 and r1["dropped"] == hdr[1]["drops_total"],
      "gaps %d, dropped %d, the kernel's count %d" % (r1["gaps"], r1["dropped"], hdr[1]["drops_total"]))
check("9. process ring: 0 drops during it", r0["dropped"] == 0 and hdr[0]["drops_total"] == 0 and len(true_execs) == 300,
      "dropped %d, kernel count %d, %d execs of /bin/true with their arguments" % (r0["dropped"], hdr[0]["drops_total"], len(true_execs)))
check("9. a file written after it by the line: run A", fa and all(x["run"] == "A" for x in fa),
      "%s" % sorted({(x["as"], x["run"]) for x in fa}))

# 10. Connections.
cs = m["connections"]
own = [c for c in cs if c["boundary"]["proto"] == "tcp" and c["boundary"]["dst"] == "1.1.1.1" and c["run"] == "A"]
dk = [c for c in cs if c["boundary"]["proto"] == "tcp" and c["boundary"]["dst"] == "1.1.1.1" and c["run"] is None]
check("10. a run's connection: joined by ISN, attributed to A", len(own) >= 1,
      "%s" % [(c["boundary"]["isn"], c["joined"]) for c in own])
check("10. Docker behind NAT: joined to the container's process", any(c["joined"] and c["as"] == "unattributed: a process in no run" for c in dk),
      "%s" % [(c["boundary"]["src"], c["boundary"]["sport"], c["joined"], c["as"]) for c in dk])
loop = [x for x in m["opinions"] if x["kind"] == "tcp_syn" and x["status"] != "matched"]
check("10. loopback: no egress, no opinion, no mismatch", loop and all(x["status"] == "no opinion" for x in loop),
      "%d socket reports without egress" % len(loop))
check("10. hostile egress, ISN never seen: mismatch", [x["status"] for x in inj if x["kind"] == "egress"] == ["mismatch"],
      "%s" % [(x["kind"], x["status"], x["why"]) for x in inj if x["kind"] == "egress"])

# The hostile reports, all of them, and nothing else: a real report only when it shares the
# file and transaction of a hostile one, since a file's reports in one transaction are folded.
groups = {(x["ino"], x["gen"], x["tid"]) for x in inj}
others = [x for x in mi["mismatches"] if not x.get("injected")]
check("hostile: every injected report a mismatch", all(x["status"] == x["expect"] for x in inj),
      "%d injected: %s" % (len(inj), [(x["kind"], x["status"]) for x in inj]))
check("hostile: no other mismatch outside their folds", all((x["ino"], x["gen"], x["tid"]) in groups for x in others),
      "%d real reports share a fold with a hostile one: %s" % (len(others), sorted({x["kind"] for x in others})))

# Arguments: an exec's command line tells two python3 runs apart.
ex = [r for r in ring(0) if r["kind"] == "exec" and b"gs.py" in r["text"]]
check("argv: exec's arguments in the report", any(b"in-s1" in r["text"] for r in ex),
      "%d execs of gs.py, e.g. %r" % (len(ex), ex[0]["text"].replace(b"\0", b" ")[:80] if ex else None))
print("%d of %d pass" % (sum(ok for _, ok in results), len(results)))
