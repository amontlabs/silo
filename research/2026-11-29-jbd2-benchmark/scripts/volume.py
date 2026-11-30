#!/usr/bin/env python3
"""Record volume: the file facts each workload run wrote, from the facts files of the benchmark's
boots, as lines, raw bytes and zstd bytes; then the same with rebuildable trees folded.

    volume.py FACTS_DIR

FACTS_DIR holds facts-r<round>-<arm>.jsonl.zst. A run's facts are those between its label
("w=<workload> rep=<n>") and the next one. Folding: every fact whose path (or rename source) lies
under a `node_modules` or `target` directory becomes part of one line per tree, per commit (or
mark) and per operation, with a count: {"op":"fold","root":...,"c":...,"what":"create","n":...}.
"""
import json, os, subprocess, sys
from collections import defaultdict

TREES = ("node_modules", "target")

def root_of(path):
    if not path:
        return None
    parts = path.split("/")
    for i, p in enumerate(parts):
        if p in TREES:
            return "/".join(parts[: i + 1])
    return None

def zsize(data, level):
    return len(subprocess.run(["zstd", "-q", f"-{level}", "-c"], input=data, capture_output=True, check=True).stdout)

def fold(lines):
    out, groups = [], defaultdict(int)
    order = []
    for line in lines:
        f = json.loads(line)
        r = root_of(f.get("path")) or root_of(f.get("from"))
        if r is None:
            out.append(line)
            continue
        key = (r, f.get("c", f.get("m")), "c" if "c" in f else "m", f["op"])
        if key not in groups:
            order.append(key)
        groups[key] += 1
    for k in order:
        r, g, gk, op = k
        out.append(json.dumps({"t": 0, gk: g, "op": "fold", "root": r, "what": op, "n": groups[k]}, separators=(",", ":")) + "\n")
    return out

def main():
    d = sys.argv[1]
    acc = defaultdict(lambda: defaultdict(list))
    for name in sorted(os.listdir(d)):
        if not name.endswith(".jsonl.zst"):
            continue
        arm = name.split("-")[2].split(".")[0]
        raw = subprocess.run(["zstd", "-dc", os.path.join(d, name)], capture_output=True, check=True).stdout.decode()
        seg, cur = defaultdict(list), None
        for line in raw.splitlines(keepends=True):
            if '"op":"label"' in line:
                cur = json.loads(line)["text"]
                continue
            if cur:
                seg[cur].append(line)
        for label, lines in seg.items():
            w = label.split()[0][2:]
            data = "".join(lines).encode()
            fl = fold(lines)
            fdata = "".join(fl).encode()
            ops = defaultdict(int)
            for l in lines:
                ops[json.loads(l)["op"]] += 1
            acc[arm][w].append(dict(lines=len(lines), raw=len(data), z3=zsize(data, 3), z19=zsize(data, 19),
                                    flines=len(fl), fraw=len(fdata), fz3=zsize(fdata, 3), fz19=zsize(fdata, 19), ops=dict(ops)))
    for arm in sorted(acc):
        print(f"arm {arm}: per workload run, median over {max(len(v) for v in acc[arm].values())} runs (segments by label; a mark's facts can fall in the next run)")
        tot = sum(r["lines"] for v in acc[arm].values() for r in v)
        print(f"  all segments: {tot} lines, {sum(r['raw'] for v in acc[arm].values() for r in v) / 1e6:.1f} MB raw")
        print(f"{'workload':<11}{'lines':>9}{'raw MB':>9}{'zstd-3 KB':>11}{'zstd-19 KB':>11} | folded: {'lines':>7}{'raw KB':>9}{'zstd-3 KB':>10}{'zstd-19 KB':>11}   ops")
        for w in ["build", "checkout", "npmci", "docker", "smallfiles"]:
            rs = acc[arm].get(w)
            if not rs:
                continue
            m = lambda k: sorted(r[k] for r in rs)[len(rs) // 2]
            ops = defaultdict(list)
            for r in rs:
                for k, v in r["ops"].items():
                    ops[k].append(v)
            ops_s = " ".join(f"{k}={sorted(v)[len(v) // 2]}" for k, v in sorted(ops.items()))
            print(f"{w:<11}{m('lines'):>9}{m('raw') / 1e6:>9.2f}{m('z3') / 1e3:>11.0f}{m('z19') / 1e3:>11.0f} |         {m('flines'):>7}{m('fraw') / 1e3:>9.0f}{m('fz3') / 1e3:>10.1f}{m('fz19') / 1e3:>11.1f}   {ops_s}")
        print()

if __name__ == "__main__":
    main()
