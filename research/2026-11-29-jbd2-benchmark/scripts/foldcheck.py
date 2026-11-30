#!/usr/bin/env python3
"""Zero drift: the file facts written between two checkpoints, folded onto the first checkpoint's
reference walk, must give exactly the second checkpoint's reference walk.

    foldcheck.py BEFORE.txt AFTER.txt FACTS.jsonl FROM_LABEL TO_LABEL

BEFORE and AFTER are `ckptread.py walk` outputs of disk clones taken at the two checkpoints
(ino, gen, kind, size, mode, path per line). The facts are those after the line labelled
FROM_LABEL and before the one labelled TO_LABEL, grouped by their commit or mark id: within one
group every removal applies before every addition, since a transaction changes all at once.
A directory renamed takes its whole subtree along. Directory sizes are left out of the comparison:
no fact carries them. Prints the differences and exits 1 if there are any.
"""
import json, sys
from collections import OrderedDict


def load(path):
    st = {}
    for line in open(path, encoding="utf-8", errors="surrogateescape"):
        ino, gen, kind, size, mode, p = line.rstrip("\n").split("\t", 5)
        st[p] = (int(ino), int(gen) if gen != "?" else -1, kind, int(size), mode)
    return st


def key(st):
    out = set()
    for p, (ino, gen, kind, size, mode) in st.items():
        out.add((p, ino, gen, kind, -1 if kind == "dir" else size, mode))
    return out


def facts_between(path, a, b):
    on, out = False, []
    for line in open(path, encoding="utf-8", errors="surrogateescape"):
        f = json.loads(line)
        if f.get("op") == "label":
            if f["text"] == a:
                on = True
            elif f["text"] == b:
                break
            continue
        if on:
            out.append(f)
    return out


def group(facts):
    g = OrderedDict()
    for f in facts:
        # A transaction's facts change all at once: group by commit, else by mark or checkpoint.
        src = ("c", f["c"]) if "c" in f else ("m", f["m"]) if "m" in f else ("k", f.get("k"))
        g.setdefault(src, []).append(f)
    return g


def parent(p):
    return p.rsplit("/", 1)[0] or "/"


class State:
    """Paths to records, with each identity's paths and each directory's children kept alongside."""

    def __init__(self, st):
        self.st = {}
        self.ids = {}
        self.kids = {}
        for p, r in st.items():
            self.put(p, r)

    def put(self, p, r):
        old = self.st.get(p)
        if old is not None:
            self.ids.get((old[0], old[1]), set()).discard(p)
        self.st[p] = r
        self.ids.setdefault((r[0], r[1]), set()).add(p)
        self.kids.setdefault(parent(p), set()).add(p)

    def pop(self, p):
        r = self.st.pop(p)
        self.ids.get((r[0], r[1]), set()).discard(p)
        self.kids.get(parent(p), set()).discard(p)
        return r

    def subtree(self, p):
        out, stack = [], [p]
        while stack:
            d = stack.pop()
            for q in self.kids.get(d, ()):
                out.append(q)
                stack.append(q)
        return out


def apply(S, facts, problems):
    removals, additions, moved = [], [], {}
    for f in facts:
        op = f["op"]
        ident = (f.get("ino"), f.get("gen"))
        if op in ("delete", "unlink"):
            removals.append((f["path"], ident, False))
        elif op == "rename":
            removals.append((f["from"], ident, True))
            additions.append(("rename", f))
        elif op in ("create", "link"):
            additions.append((op, f))
    # Removals first; a renamed directory's subtree is lifted out with it, after the deletes and
    # the deeper renames, whose paths are the ones before the transaction.
    removals.sort(key=lambda x: (x[2], -x[0].count("/")))
    for p, ident, is_rename in removals:
        cur = S.st.get(p)
        if cur is None or (cur[0], cur[1]) != ident:
            problems.append(f"remove of {p} {ident}: holds {cur}")
            continue
        sub = {q[len(p):]: S.pop(q) for q in S.subtree(p)} if is_rename else {}
        moved[ident] = (S.pop(p), sub)
    for op, f in additions:
        ident = (f["ino"], f["gen"])
        p = f["path"]
        if op == "rename":
            if ident not in moved:
                problems.append(f"rename of {f['from']} -> {p}: source not removed")
                continue
            rec, sub = moved.pop(ident)
            S.put(p, rec)
            for rest, r in sub.items():
                S.put(p + rest, r)
        elif op == "create":
            S.put(p, (ident[0], ident[1], f["kind"], f["size"], f["mode"]))
        elif op == "link":
            names = S.ids.get(ident)
            if not names:
                problems.append(f"link {p}: no other name of {ident}")
                continue
            S.put(p, S.st[next(iter(names))])
    for f in facts:
        if f["op"] == "change":
            ident = (f["ino"], f["gen"])
            for p in list(S.ids.get(ident, ())):
                r = S.st[p]
                S.put(p, (r[0], r[1], f["kind"], f["size"], f["mode"]))


def main():
    before, after, facts, a, b = sys.argv[1:6]
    S = State(load(before))
    want = load(after)
    fs = facts_between(facts, a, b)
    problems = []
    groups = group(fs)
    for src, g in groups.items():
        apply(S, g, problems)
    st = S.st
    have, need = key(st), key(want)
    extra, missing = sorted(have - need), sorted(need - have)
    ops = {}
    for f in fs:
        ops[f["op"]] = ops.get(f["op"], 0) + 1
    print(f"facts {len(fs)} in {len(groups)} commits {json.dumps(ops, sort_keys=True)}")
    print(f"folded {len(st)} paths, reference {len(want)}: {len(missing)} missing, {len(extra)} extra, {len(problems)} fold problems")
    for x in missing[:10]:
        print("  missing", x)
    for x in extra[:10]:
        print("  extra  ", x)
    for x in problems[:10]:
        print("  problem", x)
    sys.exit(1 if extra or missing or problems else 0)


if __name__ == "__main__":
    main()
