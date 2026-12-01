#!/usr/bin/env python3
"""Every Silo feature of the consolidated libkrun, called from the Zig helper through
include/libkrun.h (soak-helper built with -Dsilo=true), checked in a running Ubuntu guest.

    silo-ffi-check.py OUT

HELPER is that helper and GVPROXY_SILO the consolidated gvproxy. One computer boots with the
write hook, a 4 MiB shared ring and its network on a socketpair whose other end the helper hands
to gvproxy (fd://3, -sealed, -mtu 65520, -tcp-time-wait 1s). Then:

  ring         the helper's address and size of the ring; the guest's device tree node
  pause        pause-wait and resume-wait: their time, and the helper's CPU time while paused
  payload      the ext4 journal's extents read in the guest, registered as byte ranges; files
               written with fsync; how many bytes the hook captured in those ranges, and how many
               4 KiB blocks there begin with jbd2's magic number
  discard      512 MiB written, removed, fstrim: the disk image's allocated size, with the hook
               letting discards through, then dropping them (return 2)
  gvproxy      gvproxy killed with SIGKILL and started again on the same socketpair end: the
               seconds until the guest's next HTTP request succeeds
  kernel       the helper's phys_footprint and MALLOC_LARGE (the kernel and initrd are read
               straight into guest memory)

OUT/silo-ffi.json has the results.
"""
import asyncio, json, os, re, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soak  # noqa: E402

GV = os.environ.get("GVPROXY_SILO", soak.B + "/bin/gvproxy-silo")


async def sh(run, vm, cmd, label):
    r = await soak.ssh_one(run, vm, cmd, 0, label)
    return r.get("out", ""), r


def cpu_seconds(pid):
    r = soak.RUsageV4()
    soak.libproc.proc_pid_rusage(pid, 4, soak.ctypes.byref(r))
    return (r.f0 + r.f1) * 125 / 3 / 1e9  # mach absolute time units: 41.67 ns on Apple silicon


def allocated_mib(path):
    return round(os.stat(path).st_blocks * 512 / (1 << 20), 1)


async def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    run = soak.Run(out + "/silo-ffi-conns")
    vm = soak.VM("ffi", soak.B + "/vm/base/disk.raw", net=False,
                 extra=["--write-hook", "--ring-bytes", str(4 << 20), "--net-gvproxy", GV,
                        "--net-gvproxy-log", soak.B + "/vm/ffi/gvproxy.log"])
    vm.start()
    t, _ = await soak.banner_wait(run, vm, time.monotonic() + 120)
    assert t, "no banner"
    res = {"helper": soak.HELPER, "gvproxy": GV}
    o, _ = await sh(run, vm, "systemctl is-system-running --wait; ip -4 -o addr show | grep -v ' lo '", "ready")
    res["ready"] = o.strip()

    # ring
    res["ring_host"] = vm.ctl("ring")
    o, _ = await sh(run, vm, "for d in /proc/device-tree/silo-ring@*; do echo $d; tr -d '\\0' < $d/compatible; echo; "
                             "od -An -tx1 $d/reg | tr -d ' \\n'; echo; done", "ring")
    res["ring_guest"] = o.strip().splitlines()

    # pause and resume, waiting
    busy0 = cpu_seconds(vm.hp.pid)
    time.sleep(1)
    res["cpu_s_per_s_running"] = round(cpu_seconds(vm.hp.pid) - busy0, 3)
    res["pause_wait"] = vm.ctl("pause-wait")
    busy0 = cpu_seconds(vm.hp.pid)
    time.sleep(1)
    res["cpu_s_per_s_paused"] = round(cpu_seconds(vm.hp.pid) - busy0, 3)
    res["resume_wait"] = vm.ctl("resume-wait")
    o, r = await sh(run, vm, "echo alive", "after-resume")
    res["ssh_after_resume"] = o.strip()

    # payload capture for registered ranges: the ext4 journal
    o, _ = await sh(run, vm, "cat /sys/block/vda/vda1/start; sudo dumpe2fs -h /dev/vda1 2>/dev/null | "
                             "sed -n 's/^Block size: *//p'; sudo debugfs -R 'stat <8>' /dev/vda1 2>/dev/null | "
                             "sed -n '/EXTENTS/,$p'", "journal")
    lines = o.split("\n")
    part_start, bsize = int(lines[0]) * 512, int(lines[1])
    extents = re.findall(r"\(\d+-\d+\):(\d+)-(\d+)", " ".join(lines[2:])) or \
        [(m, m) for m in re.findall(r"\(\d+\):(\d+)", " ".join(lines[2:]))]
    res["journal_ranges"] = []
    for a, b in extents:
        off, ln = part_start + int(a) * bsize, (int(b) - int(a) + 1) * bsize
        res["journal_ranges"].append([off, ln])
        assert vm.ctl("range %d %d" % (off, ln)) == "ok"
    res["hook_before"] = vm.ctl("hook-stats")
    o, _ = await sh(run, vm, "mkdir -p ~/p && for i in $(seq 200); do echo line-$i > ~/p/f$i && sync ~/p/f$i; done; "
                             "dd if=/dev/urandom of=~/p/big bs=1M count=64 conv=fsync status=none; sync; echo done",
                    "payload")
    res["hook_after_payload"] = vm.ctl("hook-stats")

    # discards: let through, then dropped
    disk = vm.d + "/disk.raw"
    await sh(run, vm, "sudo fstrim / ; sync", "trim0")
    for mode in ("off", "on"):
        assert vm.ctl("drop-discards off") == "ok"
        await sh(run, vm, "dd if=/dev/urandom of=~/d bs=1M count=512 conv=fsync status=none; sync", "fill-" + mode)
        before = allocated_mib(disk)
        assert vm.ctl("drop-discards " + mode) == "ok"
        o, _ = await sh(run, vm, "rm ~/d; sync; sleep 6; sudo fstrim -v / ; sync", "trim-" + mode)
        res["discard_" + mode] = {"allocated_mib_before_rm": before, "allocated_mib_after_trim": allocated_mib(disk),
                                  "fstrim": o.strip(), "hook": vm.ctl("hook-stats")}
    vm.ctl("drop-discards off")

    # gvproxy killed and started again on the same socketpair end
    curl = "curl -s -m 3 -o /dev/null -w '%{http_code}' http://example.com/ || echo fail"
    o, _ = await sh(run, vm, curl, "net-before")
    res["http_before"] = o.strip()
    res["gvproxy_kill"] = vm.ctl("gvproxy-kill")
    o, _ = await sh(run, vm, curl, "net-killed")
    res["http_while_killed"] = o.strip()
    res["gvproxy_start"] = vm.ctl("gvproxy-start")
    t0 = time.monotonic()
    back = None
    for i in range(30):
        o, _ = await sh(run, vm, curl, "net-after")
        if o.strip() not in ("", "fail", "000"):
            back = round(time.monotonic() - t0, 2)
            res["http_after"] = o.strip()
            break
    res["http_back_after_s"] = back

    # the kernel and initrd were read straight into guest memory
    s = soak.helper_stats(vm.hp.pid)
    vm_sum = subprocess.run(["vmmap", "-summary", str(vm.hp.pid)], capture_output=True, text=True).stdout
    res["footprint_mib"] = s and s["footprint_mib"]
    res["malloc_large"] = [l.strip() for l in vm_sum.splitlines() if l.strip().startswith("MALLOC_LARGE")]
    res["stop_s"] = vm.stop()
    # The helper started gvproxy itself; none may outlive it.
    for pid in re.findall(r"gvproxy started: pid (\d+)", open(vm.d + "/helper.log", errors="replace").read()):
        try:
            os.kill(int(pid), 9)
            res.setdefault("gvproxy_left_running", []).append(int(pid))
        except ProcessLookupError:
            pass
    print(json.dumps(res, indent=1), flush=True)
    with open(out + "/silo-ffi.json", "w") as f:
        json.dump(res, f, indent=1)


asyncio.run(main())
