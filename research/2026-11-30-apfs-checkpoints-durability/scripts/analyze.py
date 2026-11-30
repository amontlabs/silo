"""analyze.py: the tables of the README, from raw/. Prints Markdown."""
import glob
import json
import os
import statistics
import struct
import sys

R = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "raw")


def jl(p):
    return [json.loads(l) for l in open(p) if l.strip()] if os.path.exists(p) else []


def pct(v, q):
    v = sorted(v)
    return v[min(len(v) - 1, int(len(v) * q))] if v else float("nan")


def f(x, d=2):
    if x is None or (isinstance(x, float) and x != x):
        return "–"
    return f"{x:,.{d}f}"


def table(head, rows):
    out = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)


def part1_host():
    print("## Part 1, host: clonefile against a delta, by fragmentation\n")
    ext = {d["level"]: d for d in jl(f"{R}/frag-host/extents.jsonl")}
    rows = []
    for d in jl(f"{R}/frag-host/stall.jsonl"):
        if "failed" in d:
            rows.append([d.get("level"), d["failed"]] + [""] * 8)
            continue
        dur = d["during"] or {}
        a = d["all"]
        if d["action"] == "clone":
            act = f"clonefile p50 {f(pct(d['action_ms'], .5), 1)}, max {f(max(d['action_ms']), 1)}"
            extra = f"unlink of the clone p50 {f(pct(d['delete_ms'], .5), 1)}, max {f(max(d['delete_ms']), 1)}"
        else:
            act = f"moment (swap) max {f(max(d['swap_us'][1:]), 2)} µs"
            r = d.get("restore", {})
            extra = (f"seal (F_FULLFSYNC) p50 {f(pct(d['seal_ms'][1:], .5), 0)}, max {f(max(d['seal_ms'][1:]), 0)} ms; deltas {d['delta_bytes_total'] / 1048576:.0f} MiB; "
                     f"restore ckpt 1 {f(r.get('clone_ms', 0) + r.get('apply_ms', 0), 0)} ms ({r.get('blocks')} blocks), "
                     f"differs from reference: {r.get('mib_differing_from_reference')} MiB")
        sp = d.get("stall_per_checkpoint_ms") or []
        if d["action"] == "delta":
            # The first moment's reference clonefile holds the writer back for a while after it (its
            # first write pays for the clone); moments with no write before the next are left out.
            sp = [x for x in sp[1:] if x > 0]
        stall = (f"{f(pct(sp, .5), 1)} / {f(pct(sp, .95), 1)} / {f(max(sp), 1)} (n={len(sp)})") if sp else "–"
        pieces = ext.get(d["level"], {}).get("extents")
        rows.append([d["level"], f"{pieces:,}" if pieces else "–", f"{d['extents']:,}", d["mode"], d["action"], f(a["p50_ms"], 3), f(a["p99_ms"], 2),
                     f(a["max_ms"], 1), stall, act, extra])
    print(table(["level", "pieces before", "pieces after the run", "writer", "checkpoint", "all writes p50 ms", "p99 ms", "max ms",
                 "stall per checkpoint p50 / p95 / max ms", "checkpoint ms", "other"], rows))
    print()
    for lv in ("10000", "100000", "500000"):
        fr = jl(f"{R}/frag-host/frag-{lv}.jsonl")
        if fr:
            pts = [(x["extents"], x["clone_s"]) for x in fr if "clone_s" in x]
            last = fr[-1]
            print(f"- fragmenting to {lv}: {last.get('rounds')} rounds, {last.get('extents'):,} pieces in {last.get('s')} s; "
                  f"clonefile with no writer at the last points: " + ", ".join(f"{e:,} pieces {c * 1e3:.0f} ms" for e, c in pts[-3:]))
    print()


def lat(p):
    """A writer's latencies in ms; the files are kept gzipped in raw/."""
    import gzip
    b = gzip.open(p + ".gz").read() if not os.path.exists(p) and os.path.exists(p + ".gz") else open(p, "rb").read()
    return [x / 1e6 for x in struct.unpack("<%dQ" % (len(b) // 8), b)]


def part1_vm():
    print("## Part 1 and L5, in a computer: live clonefile, paused clonefile, delta\n")
    for lvdir in sorted(glob.glob(f"{R}/l5/*/")):
        lv = os.path.basename(lvdir.rstrip("/"))
        if not os.path.exists(f"{lvdir}/ctl.jsonl"):
            continue
        ext = json.load(open(f"{lvdir}/extents.json")) if os.path.exists(f"{lvdir}/extents.json") else {}
        print(f"### {lv}: disk.raw in {ext.get('extents', 0):,} pieces, {ext.get('allocated', 0) / 2**30:.2f} GiB held\n")
        ctl = jl(f"{lvdir}/ctl.jsonl")
        chk = {c["image"]: c for c in jl(f"{lvdir}/check.jsonl")}
        rows = []
        for mode in ("base", "clone", "pclone", "wclone", "delta"):
            p = f"{lvdir}/lat-{mode}.bin"
            if not (os.path.exists(p) or os.path.exists(p + ".gz")):
                continue
            L = lat(p)
            cs = [c for c in ctl if c["mode"] == mode]
            imgs = [chk.get(f"{mode}-{c['k']}.raw") for c in cs] if mode != "base" else []
            imgs = [i for i in imgs if i]
            at = []
            for i in imgs:
                n = i["records"].get("n", -1)
                if 0 <= n < len(L) - 3:
                    at.append(max(L[n + 1:n + 3]))
            hb = [tuple(map(float, l.split())) for l in open(f"{lvdir}/hb-{mode}.txt") if not l.startswith("#")] if os.path.exists(f"{lvdir}/hb-{mode}.txt") else []
            gaps = []
            for c in cs:
                r = c["reply"]
                dur = (r.get("stopped_ms") or r.get("clone_ms") or 0) / 1e3
                t1 = c["t"]
                g = [x[2] for x in hb if x[1] >= t1 - dur - 0.3 and x[0] <= t1 + 0.05]
                gaps.append(max(g) if g else 0)
            if mode in ("clone",):
                op = "clone ms p50 %s max %s" % (f(statistics.median([c["reply"]["clone_ms"] for c in cs]), 1), f(max(c["reply"]["clone_ms"] for c in cs), 1))
            elif mode in ("pclone", "wclone"):
                op = "pause %s, clone p50 %s max %s, resume %s, stopped p50 %s max %s ms" % (
                    f(statistics.median([c["reply"]["pause_ms"] for c in cs]), 3), f(statistics.median([c["reply"]["clone_ms"] for c in cs]), 1),
                    f(max(c["reply"]["clone_ms"] for c in cs), 1), f(statistics.median([c["reply"]["resume_ms"] for c in cs]), 3),
                    f(statistics.median([c["reply"]["stopped_ms"] for c in cs]), 1), f(max(c["reply"]["stopped_ms"] for c in cs), 1))
            elif mode == "delta":
                sw = [c["reply"]["swap_us"] for c in cs]
                se = [c["reply"]["seal_ms"] for c in cs if c["reply"]["sealed"]]
                op = "swap µs p50 %s max %s; seal (F_FULLFSYNC) ms p50 %s max %s" % (f(statistics.median(sw), 2), f(max(sw), 2), f(statistics.median(se), 0), f(max(se), 0))
            else:
                op = ""
            ok = sum(1 for i in imgs if i["records"].get("prefix") and i["fsck_after_replay_rc"] == 0)
            torn = sum(i["records"].get("torn", 0) + i["records"].get("missing", 0) for i in imgs)
            rows.append([mode, f"{len(L):,}", f(pct(L, .5), 2), f(pct(L, .95), 2), f(pct(L, .99), 2), f(max(L), 1),
                         ("/".join(f(x, 0) for x in at)) if at else "–", f(max(gaps), 0) if gaps else "–",
                         f"{ok}/{len(imgs)}" if imgs else "–", torn if imgs else "–", op])
        print(table(["mode", "records", "p50 ms", "p95 ms", "p99 ms", "max ms", "write in flight at each moment, ms",
                     "longest stop seen from outside, ms", "clean prefix + fsck 0", "torn or missing", "checkpoint"], rows))
        print()
        rc = jl(f"{lvdir}/restore-clone.jsonl")
        if rc:
            print("- restore of a clone checkpoint (clonefile of it, computer stopped): " + ", ".join(
                f"{r['from']} {r['restore']['total_ms']:.1f} ms" for r in rc))
        if os.path.exists(f"{lvdir}/slow-hooks.txt"):
            sl = open(f"{lvdir}/slow-hooks.txt").read().splitlines()
            print(f"- hook calls over 50 ms: {len(sl)}" + ("; slowest: " + max(sl, key=lambda l: float(l.split()[3])) if sl else ""))
        rs = jl(f"{lvdir}/restore.jsonl")
        if rs:
            print("- restore of delta checkpoints (clone of the live disk + deltas laid over it): " + ", ".join(
                f"k={r['k']} ({r['deltas']} deltas) {r['restore']['total_ms']:.0f} ms" for r in rs[::3]))
        if os.path.exists(f"{lvdir}/exact.json"):
            print("- delta checkpoint against a paused clonefile at the same moment: " + open(f"{lvdir}/exact.json").read().strip())
        if os.path.exists(f"{lvdir}/delta-files.txt"):
            tot = sum(int(l.split()[4]) for l in open(f"{lvdir}/delta-files.txt") if l.startswith("-"))
            print(f"- delta files: {tot / 1048576:.0f} MiB for {sum(1 for c in ctl if c['mode'] == 'delta')} checkpoints")
        if os.path.exists(f"{lvdir}/delta-stats.json"):
            h = json.load(open(f"{lvdir}/delta-stats.json"))["hook"]
            print(f"- hook: {h['writes']:,} writes, {h['discards']:,} discards, mean {h['hook_ns'] / max(1, h['writes'] + h['discards'] + h['zeroes']) / 1e3:.1f} µs, "
                  f"max {h['hook_max_ns'] / 1e6:.1f} ms, {h['cow_blocks']:,} blocks copied in {h['cow_ns'] / 1e9:.2f} s")
        bad = [i for i in chk.values() if not (i["records"].get("prefix") and i["fsck_after_replay_rc"] == 0)]
        for b in bad:
            print(f"- NOT CLEAN: {b['image']}: {json.dumps(b)[:400]}")
        pre = sum(1 for i in chk.values() if i["fsck_before_replay_rc"] != 0)
        rep = sum(1 for i in chk.values() if i.get("replayed"))
        print(f"- e2fsck -fn before the journal replay found errors in {pre} of {len(chk)} images; the replay recovered a journal in {rep}\n")


def part2():
    print("## Part 2: discards\n")
    for d in jl(f"{R}/trim/trim.jsonl"):
        print("- " + json.dumps(d)[:700])
    runs = jl(f"{R}/gbench/runs.jsonl")
    if runs:
        rows = []
        for w in ("build", "checkout", "npmci", "smallfiles"):
            a = [r["elapsed_s"] for r in runs if r["workload"] == w and r["mount"] == "discard"]
            b = [r["elapsed_s"] for r in runs if r["workload"] == w and r["mount"] == "nodiscard"]
            ratios = [x["elapsed_s"] / y["elapsed_s"] for x in runs for y in runs if x["workload"] == w == y["workload"]
                      and x["round"] == y["round"] and x["mount"] == "discard" and y["mount"] == "nodiscard"]
            dc = [r["discards"] for r in runs if r["workload"] == w and r["mount"] == "discard"]
            dm = [r["discard_mib"] for r in runs if r["workload"] == w and r["mount"] == "discard"]
            al = [r["image_alloc_change_mib"] for r in runs if r["workload"] == w and r["mount"] == "nodiscard"]
            ald = [r["image_alloc_change_mib"] for r in runs if r["workload"] == w and r["mount"] == "discard"]
            rows.append([w, f(statistics.median(a), 3), f(statistics.median(b), 3),
                         f"{(statistics.median(ratios) - 1) * 100:+.1f}% [{(min(ratios) - 1) * 100:+.1f}%, {(max(ratios) - 1) * 100:+.1f}%]",
                         f(statistics.median(dc), 0), f(statistics.median(dm), 0), f(statistics.median(ald), 0), f(statistics.median(al), 0)])
        print(table(["workload", "discard: median s", "nodiscard: median s", "discard vs nodiscard, median of rounds [min, max]",
                     "discards per run", "MiB discarded", "image growth per run, discard MiB", "image growth, nodiscard MiB"], rows))
    print()


def part3():
    print("## Part 3: the write-ahead log\n")
    runs = [r for r in jl(f"{R}/wal/runs.jsonl") if "failed" not in r]
    g = {}
    for r in runs:
        k = (r["load"], r["mode"], r["record_bytes"], r["per_flush"], r["layout"], r["clone"])
        g.setdefault(k, []).append(r)
    rows = []
    for k in sorted(g, key=lambda k: (k[0] != "quiet", ["none", "fsync", "barrier", "full"].index(k[1]), k[2], k[3], k[4], k[5])):
        rs = g[k]
        if k[2] == 1048576:
            continue
        med = lambda x: statistics.median(r[x] for r in rs)
        rows.append([k[0], k[1], f"{k[2] // 1024} KiB", k[3], k[4], "yes" if k[5] else "no", f(med("records_per_s"), 0),
                     f(med("p50_ms"), 3), f(med("p95_ms"), 3), f(med("p99_ms"), 3), f(max(r["max_ms"] for r in rs), 2),
                     f(med("moved_fraction"), 2) if "moved_fraction" in rs[0] else "–", len(rs)])
    print(table(["load", "flush", "record", "records per flush", "layout", "clone", "records/s", "p50 ms", "p95 ms", "p99 ms",
                 "max ms (all rounds)", "share of blocks moved", "rounds"], rows))
    print()
    for r in runs:
        if r["record_bytes"] == 1048576:
            print(f"- 256 MiB log overwritten in full, clone {r['clone']}: moved {r['moved_fraction']:.3f} of sampled blocks; "
                  f"volume free space fell {r['free_space_drop_mib']:.0f} MiB (other programs move it too); round {r['round']}")
    print()


def part4():
    print("## Part 4: helpers\n")
    rows = []
    for d in jl(f"{R}/helpers/trials.jsonl"):
        rows.append([d["trial"], d["engine"], d["helper"], d["end"], d["engine_dead"], d["helper_alive_3s_after"] and d["helper_alive_at_end"],
                     f(d["heartbeat_max_gap_ms_near_end"], 1), d["guest_ping"][1] if len(d["guest_ping"]) > 1 else "",
                     f"{d['reconnects_ok']}/{d['reconnects']}", f"{f(d['reconnect_connect_ms']['p50'], 3)}",
                     f"{f(d['reconnect_status_ms']['p50'], 2)} ({f(d['reconnect_status_ms']['min'], 2)}–{f(d['reconnect_status_ms']['max'], 2)})",
                     f"{f(d['reconnect_wall_ms_with_python_start']['p50'], 1)}", d["same_helper_pid"],
                     "refused" if "not authenticated" in d["unauthenticated_status"] else d["unauthenticated_status"],
                     "refused" if "does not hold" in d["wrong_key"] else d["wrong_key"]])
    print(table(["trial", "engine", "helper", "ended by", "engine gone", "helper alive", "longest heartbeat gap near the end, ms",
                 "guest ping", "reconnects", "connect ms p50", "connect to status ms p50 (min–max)", "with Python start ms p50",
                 "same helper", "no key", "wrong key"], rows))
    print()


def vm_summary(dirs):
    """One row per level: what each way of checkpointing cost the computer's writer."""
    print("## Part 1 in a computer, summary\n")
    rows = []
    for lv in dirs:
        d = f"{R}/l5/{lv}"
        if not os.path.exists(f"{d}/check.jsonl"):
            continue
        ext = json.load(open(f"{d}/extents.json"))["extents"]
        ctl = jl(f"{d}/ctl.jsonl")
        chk = {c["image"]: c for c in jl(f"{d}/check.jsonl")}
        cells = [lv, f"{ext:,}"]
        ok = tot = 0
        for mode in ("clone", "pclone", "wclone", "delta"):
            L = lat(f"{d}/lat-{mode}.bin")
            cs = [c for c in ctl if c["mode"] == mode]
            at = []
            for c in cs:
                if mode == "delta" and c["k"] == len(cs):
                    continue  # the last delta moment also took the reference clonefile
                i = chk.get(f"{mode}-{c['k']}.raw")
                if not i:
                    continue
                n = i["records"].get("n", -1)
                if 0 <= n < len(L) - 3:
                    at.append(max(L[n + 1:n + 3]))
            for c in cs:
                i = chk.get(f"{mode}-{c['k']}.raw")
                if i:
                    tot += 1
                    ok += bool(i["records"].get("prefix") and i["fsck_after_replay_rc"] == 0)
            r = [c["reply"] for c in cs]
            if mode == "clone":
                op = f"{f(pct([x['clone_ms'] for x in r], .5), 0)} / {f(max(x['clone_ms'] for x in r), 0)}"
            elif mode in ("pclone", "wclone"):
                op = f"{f(pct([x['stopped_ms'] for x in r], .5), 1)} / {f(max(x['stopped_ms'] for x in r), 1)}"
            else:
                op = f"{f(max(x['swap_us'] for x in r), 2)} µs"
            cells += [op, (f"{f(pct(at, .5), 0)} / {f(max(at), 0)}") if at else "–"]
        cells.append(f"{ok}/{tot}")
        rows.append(cells)
    print(table(["run", "pieces", "live clone: clonefile ms p50 / max", "write in flight ms p50 / max",
                 "pause(), clonefile, resume() as shipped: ms p50 / max", "write in flight", "pause_wait(), clonefile, resume_wait(): computer stopped ms p50 / max",
                 "write in flight", "delta: moment, longest", "write in flight", "consistent images"], rows))
    print()


if __name__ == "__main__":
    for p in sys.argv[1:] or ["1h", "1v", "2", "3", "4"]:
        {"1h": part1_host, "1v": part1_vm, "1s": lambda: vm_summary(["fresh", "fresh-r2", "100000", "100000-r2", "500000"]),
         "2": part2, "3": part3, "4": part4}[p]()
