#!/usr/bin/env python3
"""The facts the cases of guest-ops.sh must give, between two labels of FACTS.jsonl.

    expect.py FACTS.jsonl FROM_LABEL TO_LABEL files|raw [free-block big-block]
"""
import json, sys

def between(path, a, b):
    on, out = False, []
    for line in open(path):
        f = json.loads(line)
        if f.get("op") == "label":
            if f["text"] == a: on = True
            elif f["text"] == b: break
            continue
        if on: out.append(f)
    return out

facts = between(*sys.argv[1:4])
E = "/home/silo/eq/"
def has(pred): return any(pred(f) for f in facts)
def ren(a, b, kind=None):
    return has(lambda f: f["op"] == "rename" and f["from"] == E + a and f["path"] == E + b and (kind is None or f["kind"] == kind))
def op(o, p, **kw):
    return has(lambda f: f["op"] == o and f.get("path") == E + p and all(f.get(k) == v for k, v in kw.items()))
checks = []
if sys.argv[4] == "files":
    ids = {}
    for f in facts:
        if f["op"] == "create": ids[f["path"]] = (f["ino"], f["gen"])
    checks = [
        ("rename in place, exact", ren("a/f1", "a/f1-renamed")),
        ("rename across directories", ren("a/f2", "b/f2-moved")),
        ("rename over a file", ren("a/f3", "b/victim")),
        ("the file it replaced is deleted", op("delete", "b/victim")),
        ("directory renamed once, not its contents", ren("a/sub", "c/sub-moved", "dir")
            and not has(lambda f: f["op"] == "rename" and "sub/deep" in f.get("from", ""))),
        ("swap in one commit: both renames", ren("a/f4", "a/f5") and ren("a/f5", "a/f4")),
        ("hard link", op("link", "b/f6-hardlink")),
        ("symlink", op("create", "b/f7-symlink", kind="link")),
        ("chmod", op("change", "a/f8", what="mode", mode="600")),
        ("same-size overwrite, time put back: a write (or, at mark grain, its create in the same mark)",
            op("write", "a/f9") or any(f["op"] == "create" and f["path"] == E + "a/f9" and "m" in f for f in facts)),
        ("... and no change of size or time", not has(lambda f: f["op"] == "change" and f["path"] == E + "a/f9")),
        ("truncate", has(lambda f: f["op"] == "change" and f["path"] == E + "a/f10" and "size" in f["what"] and f["size"] == 0)),
        ("delete", op("delete", "a/f11")),
        ("made and gone within one commit: not seen", not has(lambda f: "c/brief" in f.get("path", ""))),
        ("gone and new under one name: delete + create, two identities",
            op("delete", "a/f12") and op("create", "a/f12")
            and len({(f["ino"], f["gen"]) for f in facts if f.get("path") == E + "a/f12" and f["op"] in ("create", "delete")}) == 2),
        ("64 MiB file: created, its content said", has(lambda f: f.get("path") == E + "c/big" and (f["op"] == "write" or (f["op"] in ("create", "change") and f.get("size") == 64 << 20)))),
        ("no unowned blocks, no gap", not has(lambda f: f["op"] in ("unowned", "gap"))),
    ]
else:
    free, big = int(sys.argv[5]), int(sys.argv[6])
    unowned = [f for f in facts if f["op"] == "unowned"]
    checks = [
        ("raw write to a free block: unowned, that block", any(any(s <= free < s + l for s, l in f["ranges"]) for f in unowned)),
        ("raw write into a file's block: a write to that file", op("write", "c/big")),
        ("... and no change of the file", not has(lambda f: f["op"] == "change" and f["path"] == E + "c/big")),
        ("nothing else unowned", sum(f["blocks"] for f in unowned) == 1),
    ]
ok = True
for name, good in checks:
    print(("PASS " if good else "FAIL ") + name)
    ok &= bool(good)
sys.exit(0 if ok else 1)
