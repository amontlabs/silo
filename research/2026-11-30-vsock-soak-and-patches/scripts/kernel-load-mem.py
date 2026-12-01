#!/usr/bin/env python3
"""The helper's memory once a computer has booted, to see the copy of the kernel and initrd that
stock libkrun leaves in the heap.

    kernel-load-mem.py OUT LABEL ROUNDS

Boots the base disk ROUNDS times with HELPER (no network, balloon off, 4 vCPUs, 4 GiB), waits
for sshd's banner and 20 s more, then records the helper's phys_footprint (proc_pid_rusage) and
the MALLOC_LARGE lines of `vmmap -summary`. OUT/LABEL.jsonl, one line per boot.
"""
import asyncio, json, os, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soak  # noqa: E402


async def main():
    out, label, rounds = sys.argv[1], sys.argv[2], int(sys.argv[3])
    os.makedirs(out, exist_ok=True)
    run = soak.Run(out + "/" + label + "-conns")
    for i in range(rounds):
        vm = soak.VM("m" + label[:3], soak.B + "/vm/base/disk.raw", net=False, extra=["--balloon", "off"])
        vm.start()
        t, _ = await soak.banner_wait(run, vm, time.monotonic() + 120)
        await asyncio.sleep(20)
        s = soak.helper_stats(vm.hp.pid)
        vm_sum = subprocess.run(["vmmap", "-summary", str(vm.hp.pid)], capture_output=True, text=True).stdout
        large = [l.strip() for l in vm_sum.splitlines() if l.strip().startswith("MALLOC_LARGE")]
        row = {"label": label, "round": i, "booted": t is not None, "footprint_mib": s and s["footprint_mib"],
               "malloc_large": large, "helper": soak.HELPER}
        print(json.dumps(row), flush=True)
        with open(out + "/" + label + ".jsonl", "a") as f:
            f.write(json.dumps(row) + "\n")
        vm.stop()


asyncio.run(main())
