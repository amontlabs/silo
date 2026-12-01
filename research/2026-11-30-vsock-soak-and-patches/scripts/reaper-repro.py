#!/usr/bin/env python3
"""Makes libkrun's lost reaper timer visible: lone deferred removals, one at a time.

    reaper-repro.py OUT VMS TRIALS [PREFIX]

Boots VMS computers (scripts/soak.py's VM, no network), named PREFIX0.. (default r), and runs
TRIALS trials on each, all computers at once. Two runs at once need different prefixes: a VM's
folder is made anew when it starts. A trial waits until nothing has been deferred on that computer for 6 s (the
reaper's map is empty), then does what `nc -U` does at the end of an SSH session: connect to the
guest's echo port, send 16 bytes, read them back, and shut down its write side (SHUT_WR). libkrun
reads EOF, resets the guest's end and defers the proxy's removal; the Mac's socket stays open
until the reaper drops the proxy, which should be 5 s later. The trial records how long the
client waited for that close (its EOF). A wait over 15 s is a lost timer: the trial then opens and
closes one more connection, as the original harness did by hand 13 s after its timeout, and
records whether that frees the first.

OUT/trials.jsonl has one line per trial; OUT/summary.json the counts. With RUST_LOG including
krun_devices::virtio::vsock::reaper=debug, each computer's helper.log shows the deferral and the
missing removal.
"""
import asyncio, json, os, socket, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soak  # noqa: E402

STUCK = 15.0


async def wait_eof(sock, limit):
    loop = asyncio.get_running_loop()
    t = time.monotonic()
    while time.monotonic() - t < limit:
        try:
            b = await asyncio.wait_for(loop.sock_recv(sock, 4096), limit - (time.monotonic() - t))
        except asyncio.TimeoutError:
            return None
        except OSError:
            return time.monotonic() - t
        if not b:
            return time.monotonic() - t
    return None


async def trial(vm, i, out):
    loop = asyncio.get_running_loop()
    s = socket.socket(socket.AF_UNIX)
    s.setblocking(False)
    await loop.sock_connect(s, vm.sock(5000))
    data = os.urandom(16)
    await loop.sock_sendall(s, data)
    got = b""
    while len(got) < 16:
        got += await asyncio.wait_for(loop.sock_recv(s, 16 - len(got)), 10)
    wall = time.time()
    s.shutdown(socket.SHUT_WR)
    waited = await wait_eof(s, STUCK)
    rec = {"vm": vm.name, "i": i, "wall_half_close": round(wall, 6), "echo_ok": got == data}
    if waited is not None:
        rec["eof_s"] = round(waited, 3)
    else:
        rec["stuck"] = True
        # The rescue: one more connection whose close sends the reaper a new id.
        r = socket.socket(socket.AF_UNIX)
        r.connect(vm.sock(5002))
        r.recv(64)
        r.close()
        rescued = await wait_eof(s, 30)
        rec["eof_s"] = None if rescued is None else round(STUCK + rescued, 3)
        rec["eof_after_rescue_s"] = None if rescued is None else round(rescued, 3)
        print("STUCK %s" % json.dumps(rec), flush=True)
    s.close()
    with open(out + "/trials.jsonl", "a") as f:
        f.write(json.dumps(rec) + "\n")
    return rec


async def one(name, n, out, run):
    vm = soak.VM(name, soak.B + "/vm/base/disk.raw", net=False, cpus=2, mem=2048).start()
    t, _ = await soak.banner_wait(run, vm, time.monotonic() + 120)
    assert t, "no banner on " + name
    await asyncio.sleep(6)  # the banner probes' deferrals expire first
    recs = []
    for i in range(n):
        recs.append(await trial(vm, i, out))
        await asyncio.sleep(6.0 - (recs[-1].get("eof_s") or 0) % 1)
    vm.stop()
    return recs


async def main():
    out, vms, n = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    prefix = sys.argv[4] if len(sys.argv) > 4 else "r"
    os.makedirs(out, exist_ok=True)
    run = soak.Run(out)
    res = await asyncio.gather(*(one("%s%d" % (prefix, k), n, out, run) for k in range(vms)))
    recs = [r for rs in res for r in rs]
    eofs = sorted(r["eof_s"] for r in recs if not r.get("stuck"))
    summ = {"trials": len(recs), "stuck": sum(1 for r in recs if r.get("stuck")),
            "rescued": sum(1 for r in recs if r.get("stuck") and r.get("eof_after_rescue_s") is not None),
            "eof_s_min": eofs[0] if eofs else None, "eof_s_median": eofs[len(eofs) // 2] if eofs else None,
            "eof_s_max": eofs[-1] if eofs else None, "helper": soak.HELPER, "rust_log": os.environ.get("RUST_LOG")}
    with open(out + "/summary.json", "w") as f:
        json.dump(summ, f, indent=1)
    print(json.dumps(summ), flush=True)


asyncio.run(main())
