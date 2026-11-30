#!/usr/bin/env python3
"""Reads the records silo-boot saved from Silo's ring (ring.bin, 64 bytes each).

    ring.py summary RING.BIN               counts by kind, gaps, sequence check
    ring.py dump RING.BIN [T0 T1]          one JSON line per record (between two CLOCK_MONOTONIC ns)
"""
import json, struct, sys

KINDS = ["?", "fork", "exec", "exit", "create", "link", "unlink", "rename", "rename_over", "write", "mmap_write",
         "mmap_shared", "tmpfile", "setattr", "connect"]
REC = struct.Struct("<QQHHIIIQIIIIQ")
assert REC.size == 64


def records(path):
    with open(path, "rb") as f:
        while True:
            b = f.read(64)
            if len(b) < 64:
                return
            c, ts, kind, flags, drops, pid, tgid, ino, gen, tid, dev, aux32, aux = REC.unpack(b)
            d = {"seq": c - 1, "ts": ts, "kind": KINDS[kind] if kind < len(KINDS) else kind, "flags": flags,
                 "pid": pid, "tgid": tgid}
            if drops:
                d["drops"] = drops
            if d["kind"] == "connect":
                fam, port = aux32 >> 16, aux32 & 0xffff
                if fam == 2:
                    d["addr"] = ".".join(str((aux >> (8 * i)) & 0xff) for i in range(4)) + f":{port}"
                else:
                    raw = struct.pack("<QQ", ino, aux)
                    d["addr"] = "[" + ":".join(raw[i:i + 2].hex() for i in range(0, 16, 2)) + f"]:{port}"
            elif d["kind"] in ("fork", "exit"):
                d["aux32"] = aux32
                if d["kind"] == "fork":
                    d["parent_pid"] = aux
            else:
                d.update(ino=ino, gen=gen, tid=tid, dev=dev, aux32=aux32, dir=aux)
            yield d


def main():
    cmd, path = sys.argv[1], sys.argv[2]
    if cmd == "dump":
        t0 = int(sys.argv[3]) if len(sys.argv) > 3 else 0
        t1 = int(sys.argv[4]) if len(sys.argv) > 4 else 1 << 64
        for d in records(path):
            if t0 <= d["ts"] <= t1:
                print(json.dumps(d))
    elif cmd == "summary":
        n, by, gaps, dropped, breaks, last = 0, {}, 0, 0, 0, None
        for d in records(path):
            n += 1
            by[d["kind"]] = by.get(d["kind"], 0) + 1
            if d.get("drops"):
                gaps += 1
                dropped += d["drops"]
            if last is not None and d["seq"] != last + 1:
                breaks += 1
            last = d["seq"]
        print(json.dumps({"records": n, "kinds": by, "gaps": gaps, "dropped": dropped, "sequence_breaks": breaks,
                          "last_seq": last}))


if __name__ == "__main__":
    main()
