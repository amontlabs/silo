"""Matches Silo's kernel reports to the facts seen from outside, by the rules of
plan/record/decisions/matching-reports-to-facts.json, and attributes each fact to a run or says why
it cannot.

Inputs, from one launcher out/ folder (launcher/src/main.rs):
  ring0.bin, ring1.bin, ring-header.json   the kernel's two report rings (version 2)
  facts.jsonl, commits.tsv, shadow-start.tsv, partition.txt
                                           the jbd2 tap's file facts of the root disk
  boundary.jsonl                           the boundary's first packets of connections
  marks.jsonl                              the marks: what each source had delivered, by host time
  guest.json                               written by the harness: the root filesystem's st_dev

    python3 -I match.py OUT [--inject FILE] [--json RESULT]

--inject adds hostile reports, as a compromised kernel would write them (inject.py).

What it does, rule by rule (the decision's words in quotes):
- Keys are exact: a file is (dev, inode, generation) in this boot's count; a name is (parent
  inode, entry name); a process is its serial number; a TCP connection is (ISN, remote address,
  remote port). Nothing is matched by time, path or host name.
- Name and attribute reports carry the ext4 transaction they joined. "Once the disk source passes
  that transaction", a file's reports in it are folded: from the names the disk showed before the
  commit, each create, link, unlink, rename_over and rename (old name out, new name in) gives the
  names the reports leave, which must be the names the disk shows after it; an attribute change
  must leave the mode and size it reported. "Matched if the disk shows the result, mismatch if it
  shows something else, and no opinion if they cancel out" (created and left with no name).
- Content writes are matched when the disk shows the file's content change, and are a mismatch
  "only if the kernel also reported a sync of that file that returned and the disk source passed
  that sync's transaction" with no content change since the writes' transaction. The sync's report
  names the first transaction to commit after it, which is where it is compared, and the file
  ring's head when the fsync began: only writes reported below it are settled by it.
- Raw block device writes carry their byte range; a fact of blocks no file owns is matched to the
  writes whose ranges cover it.
- No opinion: tmpfs and every filesystem the tap does not read, a disk gap, a transaction whose
  reports a kernel gap may have cut, a transaction not committed before the computer stopped.
- Connections: the boundary's device report (egress) joins the boundary's line by ISN, remote
  address and port (UDP: the four addresses and ports), and the socket's report (tcp_syn) joins
  the egress by the same key, across Docker's address translation. Only an egress report can be a
  mismatch: when the boundary passed the mark after the one that drained it without the packet.
  UDP joins a process when exactly one process asked to connect to that address and port.
- Runs: a process belongs to a run when the walk up its creators reaches a run's launch (here: an
  exec of /usr/local/bin/silo-run NAME). A walk that ends in a process outside every run, or in a
  serial number with no fork report while the process ring had a gap, belongs to no run.
- Facts: attributed to a run (unverified) when matched reports of that run's processes, and of no
  other run, account for it; otherwise unattributed with the reason. A write's report accounts for
  its file's facts in the transaction it names and the one before (a write that began before a
  commit started can touch both). A fact is never shared out.
"""

import json
import os
import struct
import sys
from collections import defaultdict

KINDS = {1: "fork", 2: "exec", 3: "exit", 4: "create", 5: "link", 6: "unlink", 7: "rename",
         8: "rename_over", 9: "write", 10: "mmap_write", 11: "mmap_shared", 12: "tmpfile",
         13: "setattr", 14: "connect", 16: "cgroup", 17: "sync", 18: "tcp_syn", 19: "egress",
         20: "blkwrite", 31: "piece"}
F_THREAD, F_DIR, F_TRUNC, F_FAULT, F_DATASYNC, F_V6, F_UDP = 1, 2, 4, 8, 16, 32, 64
NAME_KINDS = {"create", "link", "unlink", "rename", "rename_over", "tmpfile", "setattr"}
CONTENT_KINDS = {"write", "mmap_write"}
CONTENT_FACT = {"create", "write"}
ATTR_MODE, ATTR_UID, ATTR_GID, ATTR_SIZE, ATTR_MTIME = 1, 2, 4, 8, 32
BS = 4096


def ip4(b):
    return ".".join(str(x) for x in b)


def ip6(b):
    import ipaddress
    return str(ipaddress.IPv6Address(bytes(b)))


# --- the kernel's rings ------------------------------------------------------------------------

def read_ring(path, ring):
    """Records of one ring in order, with their pieces' text joined. A record whose number is not
    the next one, or a piece with no record, is counted as bad and ends the read."""
    data = open(path, "rb").read() if os.path.exists(path) else b""
    out, bad, i, seq = [], [], 0, 0
    while i + 64 <= len(data):
        commit, kind, flags, drops = struct.unpack_from("<QHHI", data, i)
        if commit != seq + 1 or kind not in KINDS or kind == 31:
            bad.append({"seq": seq, "commit": commit, "kind": kind})
            break
        ts, pid, pser, ino, gen, tid, dev, aux32, aux = struct.unpack_from("<QIIQIIIIQ", data, i + 16)
        n = 0 if kind == 31 else (flags >> 8) & 0xff
        text = b""
        for p in range(n):
            j = i + 64 * (p + 1)
            if j + 64 > len(data):
                break
            pc, pk, pf, _ = struct.unpack_from("<QHHI", data, j)
            if pk != 31 or pc != seq + 2 + p or (pf & 0xff) != p:
                bad.append({"seq": seq + 1 + p, "piece": p})
                break
            text += data[j + 16:j + 16 + min(48, pf >> 8)]
        out.append({"ring": ring, "seq": seq, "kind": KINDS[kind], "flags": flags & 0xff, "drops": drops,
                    "ts": ts, "pid": pid, "pser": pser, "ino": ino, "gen": gen, "tid": tid, "dev": dev,
                    "aux32": aux32, "aux": aux, "text": text, "raw": data[i + 16:i + 64]})
        i += 64 * (1 + n)
        seq += 1 + n
    return out, bad


def decode_net(r):
    """The addresses, ports and ISN of a connect, tcp_syn or egress report."""
    raw = r["raw"]  # bytes 16..63 of the record: ts 0, pid 8, pser 12, ino 16, gen 24, tid 28, dev 32, aux32 36, aux 40
    k = r["kind"]
    if k == "connect":
        fam, port = r["aux32"] >> 16, r["aux32"] & 0xffff
        if r["flags"] & F_V6:
            addr = ip6(raw[16:24] + raw[40:48])
        else:
            addr = ip4(raw[16:20])
        return {"proto": "udp" if r["dev"] == 2 else "tcp" if r["dev"] == 1 else "sock%d" % r["dev"],
                "dst": addr, "dport": port, "netns": r["gen"]}
    sport, dport = r["gen"] & 0xffff, r["gen"] >> 16
    d = {"sport": sport, "dport": dport, "isn": r["tid"]}
    if r["flags"] & F_V6:
        d["dst"] = ip6(raw[16:24] + raw[40:48])
        d["src"] = None
    else:
        d["src"], d["dst"] = ip4(raw[16:20]), ip4(raw[20:24])
    if k == "tcp_syn":
        d["proto"], d["netns"] = "tcp", r["dev"]
    else:
        d["proto"] = "udp" if r["flags"] & F_UDP else "tcp"
        d["ifindex"] = r["dev"]
        if r["flags"] & F_UDP:
            d["osrc"], d["osport"] = ip4(raw[40:44]), struct.unpack_from("<I", raw, 44)[0] & 0xffff
    return d


# --- the processes and the runs ----------------------------------------------------------------

class Procs:
    def __init__(self, ring0):
        self.p = {}         # pser -> process
        self.roots = {}     # pser -> run name
        self.first = None   # the first serial number given while the rings ran
        self.gaps = [r for r in ring0 if r["drops"]]
        for r in ring0:
            if r["kind"] == "fork" and not r["flags"] & F_THREAD:
                if self.first is None:
                    self.first = r["pser"]
                self.p[r["pser"]] = {"pser": r["pser"], "pid": r["pid"], "tgid": r["gen"], "cpser": r["tid"],
                                     "cpid": r["dev"], "start": r["ino"], "cgroup": r["aux"], "argv": None,
                                     "moves": [], "exit": None}
            elif r["kind"] == "exec":
                argv = [a.decode("utf-8", "replace") for a in r["text"].split(b"\0") if a]
                p = self.p.setdefault(r["pser"], {"pser": r["pser"], "pid": r["pid"], "cpser": None, "argv": None,
                                                  "moves": [], "exit": None})
                p["argv"] = argv
                for i, a in enumerate(argv[:-1]):
                    if a.endswith("/silo-run"):
                        self.roots[r["pser"]] = argv[i + 1]
            elif r["kind"] == "cgroup" and r["pser"] in self.p:
                self.p[r["pser"]]["moves"].append((r["ino"], r["aux"], r["dev"]))
            elif r["kind"] == "exit" and r["pser"] in self.p and not r["flags"] & F_THREAD:
                self.p[r["pser"]]["exit"] = r["aux32"]
        self.memo = {}

    def name(self, pser):
        p = self.p.get(pser)
        if not p:
            return "serial %d" % pser
        return "pid %s (%s)" % (p.get("pid"), " ".join((p.get("argv") or ["?"])[:3])[:60])

    def run_of(self, pser):
        """(run, None) or (None, why)."""
        if pser in self.memo:
            return self.memo[pser]
        chain, cur, res = [], pser, None
        while True:
            if cur in self.roots:
                res = (self.roots[cur], None)
                break
            if cur in self.memo:
                res = self.memo[cur]
                break
            chain.append(cur)
            p = self.p.get(cur)
            if p is None or p.get("cpser") is None:
                if self.first is not None and cur >= self.first and self.gaps:
                    res = (None, "kernel gap: no fork report for serial %d" % cur)
                else:
                    res = (None, "outside every run")
                break
            if p["cpser"] == cur or len(chain) > 100000:
                res = (None, "outside every run")
                break
            cur = p["cpser"]
        for c in chain:
            self.memo[c] = res
        return res


# --- the disk's facts --------------------------------------------------------------------------

class Disk:
    """The tap's facts in order, each file's names commit by commit, and each inode's state."""

    def __init__(self, out):
        self.facts = []
        self.labels = []
        self.gaps = []
        self.commits = {}
        self.last = 0
        self.part_off = int(open(os.path.join(out, "partition.txt")).read().strip())
        self.path_id = {"/": (2, 0)}
        self.id_paths = defaultdict(set)
        self.state = {}
        for line in open(os.path.join(out, "shadow-start.tsv"), "rb"):
            # ino, generation, kind, size, mode (octal), path: Shadow::export's line.
            f = line.rstrip(b"\n").split(b"\t", 5)
            if len(f) < 6 or f[1] == b"?":
                continue
            key, path = (int(f[0]), int(f[1])), f[5].decode("utf-8", "replace")
            self.path_id[path] = key
            self.id_paths[key].add(path)
            self.state[key] = (int(f[4], 8), int(f[3]))
        for line in open(os.path.join(out, "commits.tsv")):
            f = line.split()
            if len(f) >= 5 and f[1].isdigit():
                self.commits[int(f[1])] = int(f[4])
                self.last = max(self.last, int(f[1]))
        for line in open(os.path.join(out, "facts.jsonl")):
            d = json.loads(line)
            if d["op"] == "label":
                self.labels.append((len(self.facts), d["t"], d["text"]))
                continue
            d["i"] = len(self.facts)
            if d["op"] == "gap":
                self.gaps.append(d)
            self.facts.append(d)
        self.by_id_c = defaultdict(list)
        self.by_id = defaultdict(list)
        self.hist = {}
        for d in self.facts:
            if "ino" in d:
                key = (d["ino"], d["gen"])
                self.by_id_c[(key, d.get("c"))].append(d)
                self.by_id[key].append(d)
            if d["op"] == "change":
                d["state"] = (int(d.get("mode", "0"), 8), d.get("size", 0))
            elif d["op"] == "create":
                d["state"] = (int(d.get("mode", "0"), 8), d.get("size", 0))
        # Replay commit by commit: the names a commit removes are read before it, the names it
        # gives after it; a directory renamed carries its subtree.
        i = 0
        while i < len(self.facts):
            c = self.facts[i].get("c")
            j = i
            while j < len(self.facts) and self.facts[j].get("c") == c:
                j += 1
            group = [d for d in self.facts[i:j] if d["op"] in ("create", "link", "rename", "delete", "unlink")]
            i = j
            touched = {(d["ino"], d["gen"]) for d in group}
            for d in group:
                if d["op"] in ("delete", "unlink", "rename"):
                    p = d["from"] if d["op"] == "rename" else d["path"]
                    for x in (p,) + tuple(q for q in self.id_paths.get((d["ino"], d["gen"]), ()) if q.startswith(p + "/")):
                        touched.add(self.path_id.get(x, (None,)))
            for k in touched:
                if k not in self.hist:
                    self.hist[k] = [(-1, self.names(k))]
            moving = []
            for d in group:
                key = (d["ino"], d["gen"])
                if d["op"] in ("delete", "unlink"):
                    self.drop(d["path"])
                elif d["op"] == "rename":
                    old = d["from"]
                    sub = [(p[len(old):], self.path_id[p]) for p in list(self.path_id)
                           if p.startswith(old + "/")] if d.get("kind") == "dir" else []
                    self.drop(old)
                    for rel, _ in sub:
                        self.drop(old + rel)
                    moving.append((d["path"], key, sub))
            for d in group:
                key = (d["ino"], d["gen"])
                if d["op"] in ("create", "link"):
                    self.add(d["path"], key)
                    if d["op"] == "create":
                        self.state[key] = d["state"]
            for path, key, sub in moving:
                self.add(path, key)
                for rel, k in sub:
                    self.add(path + rel, k)
            for k in touched:
                if k[0] is not None:
                    self.hist.setdefault(k, []).append((c, self.names(k)))
        for d in self.facts:
            if d["op"] == "change":
                self.state[(d["ino"], d["gen"])] = d["state"]

    def add(self, path, key):
        self.path_id[path] = key
        self.id_paths[key].add(path)

    def drop(self, path):
        key = self.path_id.pop(path, None)
        if key is not None:
            self.id_paths[key].discard(path)

    def names(self, key):
        """The inode's names as (parent inode, entry name), whatever its ancestors are called."""
        return frozenset((self.path_id.get(os.path.dirname(p), (None,))[0], os.path.basename(p))
                         for p in self.id_paths.get(key, ()))

    def names_at(self, key, c):
        """The inode's names once commit c was applied."""
        h = self.hist.get(key)
        if not h:
            return self.names(key)
        best = h[0][1]
        for cc, n in h:
            if cc is not None and cc <= c:
                best = n
        return best

    def content(self, key, lo, hi):
        """Facts that show the file's content changed in commits lo to hi."""
        return [d for d in self.by_id.get(key, []) if lo <= d.get("c", -1) <= hi and
                (d["op"] in CONTENT_FACT or (d["op"] == "change" and
                                             ({"size", "blocks"} & set(d.get("what", "").split(",")))))]

    def in_gap(self, c):
        return any(abs(g.get("c", -10) - c) <= 1 for g in self.gaps)


# --- the matcher -------------------------------------------------------------------------------

def match(out, inject=None):
    ring0, bad0 = read_ring(os.path.join(out, "ring0.bin"), 0)
    ring1, bad1 = read_ring(os.path.join(out, "ring1.bin"), 1)
    if inject:
        for line in open(inject):
            r = json.loads(line)
            r.setdefault("flags", 0), r.setdefault("drops", 0), r.setdefault("text", b"")
            r.setdefault("ts", 0), r.setdefault("aux32", 0), r.setdefault("aux", 0)
            r["text"] = bytes.fromhex(r["text_hex"]) if "text_hex" in r else r["text"].encode()
            r["injected"] = True
            r["raw"] = struct.pack("<QIIQIIIIQ", r["ts"], r["pid"], r["pser"], r["ino"], r["gen"], r["tid"],
                                   r["dev"], r["aux32"], int(r["aux"]) if float(r["aux"]).is_integer() else 0)
            (ring1 if r.get("ring", 1) == 1 else ring0).append(r)
        ring0.sort(key=lambda r: r["seq"])
        ring1.sort(key=lambda r: r["seq"])
    guest = json.load(open(os.path.join(out, "guest.json"))) if os.path.exists(os.path.join(out, "guest.json")) else {}
    root_dev = guest.get("root_dev")
    have_kernel = os.path.exists(os.path.join(out, "ring1.bin"))
    procs = Procs(ring0)
    disk = Disk(out) if os.path.exists(os.path.join(out, "facts.jsonl")) else None
    res = {"rings": {}, "reports": defaultdict(lambda: defaultdict(int)), "mismatch": [], "opinions": [],
           "facts": defaultdict(lambda: defaultdict(int)), "fact_detail": [], "connections": [], "runs": {}}
    for name, ring, bad in (("process", ring0, bad0), ("file", ring1, bad1)):
        res["rings"][name] = {"records": len(ring), "gaps": sum(1 for r in ring if r["drops"]),
                              "dropped": sum(r["drops"] for r in ring), "bad": bad[:3]}

    # Which ring 1 gaps could have held a report of transaction T: the transactions running
    # between the last root disk report before each gap and the first one after it.
    roots = [r for r in ring1 if r["dev"] == root_dev and r["tid"]]
    gap_brackets = []
    for g in (r for r in ring1 if r["drops"]):
        before = [r["tid"] for r in roots if r["seq"] < g["seq"]][-50:]
        after = [r["tid"] for r in roots if r["seq"] >= g["seq"]][:50]
        gap_brackets.append((g["seq"], g["drops"], max(before or [0]), min(after or [1 << 32])))

    def kernel_gap_covers(c):
        return any(lo <= c <= hi for _, _, lo, hi in gap_brackets)

    def opinion(r, status, why=None, **kw):
        res["reports"][r["kind"]][status if not why else status + ": " + why] += 1
        rec = {"seq": r["seq"], "kind": r["kind"], "expect": r.get("expect"), "pser": r["pser"], "ino": r.get("ino"), "gen": r.get("gen"),
               "tid": r.get("tid"), "status": status, "why": why, "injected": r.get("injected", False)}
        rec.update(kw)
        res["opinions"].append(rec)
        if status == "mismatch":
            res["mismatch"].append(rec)
        r["status"] = status

    # Reports that account for each fact, filled as reports match.
    accounts = defaultdict(list)

    # 1. Names and attributes: once the disk passed a transaction, a file's reports in it are
    # folded into the names they leave it, from the names the disk showed before, and compared
    # with the names the disk shows after; an attribute change is compared by the mode and size
    # it left. A file created in the transaction and left with no name: no opinion.
    groups = defaultdict(list)
    for r in ring1:
        if r["kind"] in NAME_KINDS:
            if r["dev"] != root_dev or disk is None:
                opinion(r, "no opinion", "not a filesystem read from outside" if disk else "no disk source")
                continue
            groups[((r["ino"], r["gen"]), r["tid"])].append(r)
    for (key, t), rs in groups.items():
        why = None
        if t > disk.last:
            why = "transaction %d not committed before the stop" % t
        elif disk.in_gap(t):
            why = "disk gap"
        elif kernel_gap_covers(t):
            why = "kernel gap: the transaction's reports may be incomplete"
        if why:
            for r in rs:
                opinion(r, "no opinion", why)
            continue
        facts = disk.by_id_c.get((key, t), [])
        names, created = set(disk.names_at(key, t - 1)), False
        for r in rs:
            k = r["kind"]
            if k in ("create", "tmpfile"):
                created = True
            if k == "rename":
                new, old, od = rename_text(r["text"])
                names.discard((od, old))
                names.add((r["aux"], new))
            elif k in ("create", "link"):
                names.add((r["aux"], show(r["text"])))
            elif k in ("unlink", "rename_over"):
                names.discard((r["aux"], show(r["text"])))
        on_disk = set(disk.names_at(key, t))
        verdict, why = "matched", None
        if created and not names and not on_disk:
            verdict, why = "no opinion", "created and removed, or never named, within one transaction"
        elif names != on_disk:
            verdict, why = "mismatch", "names %s reported, %s on disk" % (sorted(names, key=str)[:3], sorted(on_disk, key=str)[:3])
        else:
            attrs = [r for r in rs if r["kind"] == "setattr"]
            if attrs and on_disk:
                r = attrs[-1]
                mode, size = r["aux"] & 0o7777, r["aux"] >> 16
                later_writes = any(w["seq"] > r["seq"] and w["tid"] == t and (w["ino"], w["gen"]) == key
                                   for w in ring1 if w["kind"] in CONTENT_KINDS)
                st = state_after(disk, key, t)
                if st is not None and r["aux32"] & ATTR_MODE and (st[0] & 0o7777) != mode:
                    verdict, why = "mismatch", "mode %o reported, %o on disk" % (mode, st[0] & 0o7777)
                elif st is not None and r["aux32"] & ATTR_SIZE and not later_writes and st[1] != size:
                    verdict, why = "mismatch", "size %d reported, %d on disk" % (size, st[1])
        for r in rs:
            opinion(r, verdict, why)
            if verdict == "matched":
                for d in facts:
                    accounts[d["i"]].append(r)

    # 2. Content writes: matched when the disk shows the content change, a mismatch only after a
    # sync that returned and a disk past its next transaction with no content change.
    pending = defaultdict(list)
    content_used = set()
    for r in ring1:
        k = r["kind"]
        if k in CONTENT_KINDS:
            if r["dev"] != root_dev or disk is None:
                opinion(r, "no opinion", "not a filesystem read from outside" if disk else "no disk source")
                continue
            pending[(r["ino"], r["gen"])].append(r)
        elif k == "sync":
            if r["dev"] != root_dev or disk is None:
                opinion(r, "no opinion", "not a filesystem read from outside")
                continue
            key, n_tid, head = (r["ino"], r["gen"]), r["aux32"], r["aux"]
            settled = [w for w in pending[key] if w["seq"] < head]
            if not settled:
                opinion(r, "no opinion", "no write reported before it")
                continue
            if n_tid > disk.last:
                for w in settled:
                    opinion(w, "no opinion", "sync's transaction %d not committed before the stop" % n_tid)
                opinion(r, "no opinion", "transaction %d not committed before the stop" % n_tid)
            else:
                lo = min(w["tid"] for w in settled) - 1
                shown = disk.content(key, lo, n_tid)
                if shown:
                    for w in settled:
                        opinion(w, "matched", None, by="sync")
                        for d in shown:
                            accounts[d["i"]].append(w)
                            content_used.add(d["i"])
                    opinion(r, "matched")
                else:
                    for w in settled:
                        opinion(w, "mismatch", "the sync returned and the disk passed transaction %d with no content change" % n_tid)
                    opinion(r, "mismatch", "no content change by transaction %d" % n_tid)
            pending[key] = [w for w in pending[key] if w["seq"] >= head]
    for key, ws in pending.items():
        for w in ws:
            if disk is None:
                continue
            shown = disk.content(key, w["tid"] - 1, 1 << 40)
            if shown:
                opinion(w, "matched")
                for d in shown:
                    accounts[d["i"]].append(w)
            else:
                opinion(w, "no opinion", "no sync, and the disk shows no content change yet")

    # A write's report names the transaction its last change of time or size joined: it accounts
    # for its file's facts of that transaction, and of the one before, which a write that began
    # before a commit started can have touched too (a change of mtime alone is no content change).
    if disk:
        for r in ring1:
            if r["kind"] in CONTENT_KINDS and r["dev"] == root_dev:
                for t in (r["tid"] - 1, r["tid"]):
                    for d in disk.by_id_c.get(((r["ino"], r["gen"]), t), []):
                        if d["op"] in ("change", "write") and r not in accounts[d["i"]]:
                            accounts[d["i"]].append(r)

    # 3. Raw block device writes against the blocks no file owns.
    raws = [r for r in ring1 if r["kind"] == "blkwrite"]
    if disk:
        for d in disk.facts:
            if d["op"] != "unowned":
                continue
            covered = []
            for s, n in d.get("ranges", []):
                lo, hi = disk.part_off + s * BS, disk.part_off + (s + n) * BS
                covered.append([r for r in raws if r["ino"] <= lo and hi <= r["ino"] + r["aux"]])
            if covered and all(covered):
                for c in covered:
                    for r in c:
                        accounts[d["i"]].append(r)
    for r in raws:
        hit = [i for i, rs in accounts.items() if r in rs]
        opinion(r, "matched" if hit else "no opinion", None if hit else "the tap names no range for these blocks")

    # 4. Connections.
    boundary = []
    bpath = os.path.join(out, "boundary.jsonl")
    if os.path.exists(bpath):
        boundary = [json.loads(l) for l in open(bpath)]
    marks = [json.loads(l) for l in open(os.path.join(out, "marks.jsonl"))] if os.path.exists(os.path.join(out, "marks.jsonl")) else []
    socks = [dict(decode_net(r), report=r) for r in ring1 if r["kind"] == "tcp_syn"]
    connects = [dict(decode_net(r), report=r) for r in ring1 if r["kind"] == "connect"]
    egress = [dict(decode_net(r), report=r) for r in ring1 if r["kind"] == "egress"]
    for e in egress:
        r = e["report"]
        if e["proto"] == "tcp":
            hit = [b for b in boundary if b["proto"] == "tcp" and b.get("isn") == e["isn"] and b["dst"] == e["dst"]
                   and b["dport"] == e["dport"]]
        else:
            hit = [b for b in boundary if b["proto"] == "udp" and b["src"] == e["src"] and b["sport"] == e["sport"]
                   and b["dst"] == e["dst"] and b["dport"] == e["dport"]]
        m1 = next((m for m in marks if m.get("ring") and m["ring"][1] > r["seq"]), None)
        m2 = next((m for m in marks if m1 and m["m"] == m1["m"] + 1), None)
        if hit and (m2 is None or hit[0]["n"] <= m2["boundary"]):
            opinion(r, "matched", None, boundary=hit[0]["n"])
            e["boundary"] = hit[0]
        elif m2 is None:
            opinion(r, "no opinion", "the computer stopped before the next mark")
        else:
            opinion(r, "mismatch", "the boundary passed mark %d without the packet" % m2["m"])
    for s in socks:
        j = [e for e in egress if e["proto"] == "tcp" and e["isn"] == s["isn"] and e["dst"] == s["dst"] and e["dport"] == s["dport"]]
        opinion(s["report"], "matched" if j else "no opinion", None if j else "no egress report: loopback, local or dropped")
        for e in j:
            e.setdefault("sockets", []).append(s)
    # When each ring 1 gap could have lost a report, in host time: from the first mark at which
    # the ring's tail stood where it stood before the gap's record was drained, to that drain.
    gap_times = []
    for g in (r for r in ring1 if r["drops"]):
        after = next((m for m in marks if m.get("ring") and m["ring"][1] > g["seq"]), None)
        if after is None:
            gap_times.append((0, 1 << 62))
            continue
        before = [m for m in marks if m["t"] < after["t"] and m.get("ring")]
        tail = before[-1]["ring"][1] if before else 0
        start = next((m["t"] for m in before if m["ring"][1] == tail), before[0]["t"] if before else 0)
        gap_times.append((start - 10 ** 9, after["t"] + 10 ** 9))
    for b in boundary:
        e = [e for e in egress if e.get("boundary") is b]
        who, reason = [], None
        if not e:
            reason = "no kernel source" if not have_kernel else \
                ("kernel gap" if any(lo <= b["t"] <= hi for lo, hi in gap_times) else "no report while the kernel count had no gap")
        else:
            e = e[0]
            if e["proto"] == "tcp":
                who = [s["report"] for s in e.get("sockets", [])]
            else:
                # UDP: the connect report to that address and port, when exactly one process made one.
                c = [c for c in connects if c["dst"] == e["dst"] and c["dport"] == e["dport"]]
                who = [c[0]["report"]] if len({x["report"]["pser"] for x in c}) == 1 else []
                if len(c) > 1 and not who:
                    reason = "several processes connected to %s:%d" % (e["dst"], e["dport"])
            if not who and not reason:
                reason = "no socket report"
        verdict = attribute(procs, who, reason)
        res["facts"]["connection"][verdict["as"]] += 1
        res["connections"].append(dict(boundary=b, egress=bool(e), joined=[procs.name(r["pser"]) for r in who],
                                       **verdict))

    # 5. Attribution of each file fact.
    if disk:
        for d in disk.facts:
            if d["op"] in ("gap",):
                continue
            who = accounts.get(d["i"], [])
            reason = None
            if not who:
                c = d.get("c", 0)
                if not have_kernel:
                    reason = "no kernel source"
                elif kernel_gap_covers(c):
                    reason = "kernel gap"
                else:
                    reason = "no report while the kernel count had no gap"
            verdict = attribute(procs, who, reason)
            res["facts"][d["op"]][verdict["as"]] += 1
            res["fact_detail"].append(dict(i=d["i"], op=d["op"], c=d.get("c"), ino=d.get("ino"), gen=d.get("gen"),
                                           path=d.get("path"), ranges=d.get("ranges"), **verdict))

    # The runs, as the walk up the creators found them.
    runs = defaultdict(list)
    for pser in procs.p:
        run, _ = procs.run_of(pser)
        if run:
            runs[run].append(pser)
    res["runs"] = {k: {"processes": len(v), "roots": [p for p, n in procs.roots.items() if n == k]} for k, v in runs.items()}
    res["procs"] = procs
    return res



def show(b):
    """A name as the tap prints it: UTF-8 where it is, \\xNN for bytes that are not."""
    out, i = [], 0
    while i < len(b):
        for n in (4, 3, 2, 1):
            try:
                out.append(b[i:i + n].decode("utf-8"))
                i += n
                break
            except UnicodeDecodeError:
                continue
        else:
            out.append("\\x%02x" % b[i])
            i += 1
    return "".join(out)


def rename_text(t):
    """A rename's text: the new name, the old name, the old directory's inode number."""
    new, rest = t.split(b"\0", 1)
    old, od = rest.split(b"\0", 1)
    return show(new), show(old), int.from_bytes(od[:8], "little")


def state_after(disk, key, t):
    """The inode's (mode, size) after commit t, from the facts up to it."""
    st = None
    for d in disk.by_id.get(key, []):
        if d.get("c", 0) > t:
            break
        if d["op"] == "create":
            st = (int(d.get("mode", "0"), 8), d.get("size", 0))
        elif d["op"] == "change":
            st = d["state"]
    return st if st is not None else disk.state.get(key)


def attribute(procs, who, reason):
    """A fact's verdict from the reports that account for it. Never shared out."""
    if reason:
        return {"as": "unattributed: " + reason, "run": None}
    runs, outside = set(), []
    for r in who:
        run, why = procs.run_of(r["pser"])
        if run:
            runs.add(run)
        else:
            outside.append((r["pser"], why))
    if outside:
        why = outside[0][1]
        if why.startswith("kernel gap"):
            return {"as": "unattributed: kernel gap", "run": None, "who": procs.name(outside[0][0])}
        return {"as": "unattributed: a process in no run", "run": None, "who": procs.name(outside[0][0])}
    if len(runs) > 1:
        return {"as": "unattributed: several runs", "run": None, "runs": sorted(runs)}
    run = runs.pop()
    return {"as": "attributed (unverified)", "run": run}


def summary(res):
    s = {"rings": res["rings"], "runs": res["runs"],
         "reports": {k: dict(v) for k, v in res["reports"].items()},
         "facts": {k: dict(v) for k, v in res["facts"].items()},
         "mismatches": res["mismatch"][:50], "mismatch_count": len(res["mismatch"])}
    return s


def main():
    out = sys.argv[1]
    inject = sys.argv[sys.argv.index("--inject") + 1] if "--inject" in sys.argv else None
    res = match(out, inject)
    s = summary(res)
    if "--json" in sys.argv:
        p = sys.argv[sys.argv.index("--json") + 1]
        full = dict(s, opinions=res["opinions"], fact_detail=res["fact_detail"],
                    connections=[{k: v for k, v in c.items()} for c in res["connections"]])
        json.dump(full, open(p, "w"), default=str)
    json.dump(s, sys.stdout, indent=1, default=str)
    print()


if __name__ == "__main__":
    main()
