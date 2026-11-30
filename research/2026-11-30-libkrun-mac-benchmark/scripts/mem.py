"""A process's memory on macOS, as the kernel accounts it.

    python3 -I mem.py PID            one JSON line
    python3 -I mem.py PID SECONDS    sample every 0.25 s for SECONDS (or until SIGTERM), print the
                                     sample with the highest footprint

`footprint_mib` is proc_pid_rusage's ri_phys_footprint: the process's dirty anonymous memory,
including what the compressor holds (at its compressed size) and what is swapped, the figure
Activity Monitor shows as Memory. `rss_mib` is ri_resident_size, what `ps -o rss` shows: pages
mapped in now, which leaves out compressed pages. `max_mib` is ri_lifetime_max_phys_footprint.
"""
import ctypes, json, signal, sys, time

lib = ctypes.CDLL("/usr/lib/libproc.dylib")
RUSAGE_INFO_V4 = 4


class RUsageV4(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [("f%d" % i, ctypes.c_uint64) for i in range(35)]


def sample(pid):
    r = RUsageV4()
    if lib.proc_pid_rusage(pid, RUSAGE_INFO_V4, ctypes.byref(r)) != 0:
        return None
    mib = 1 << 20
    return {"t": round(time.time(), 3), "footprint_mib": round(r.f7 / mib, 1), "rss_mib": round(r.f6 / mib, 1),
            "max_mib": round(r.f28 / mib, 1)}


pid = int(sys.argv[1])
if len(sys.argv) == 2:
    print(json.dumps(sample(pid)))
else:
    # SIGTERM ends the sampling early; the highest sample so far is still printed.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    end, best = time.monotonic() + float(sys.argv[2]), None
    try:
        while time.monotonic() < end:
            s = sample(pid)
            if s and (best is None or s["footprint_mib"] > best["footprint_mib"]):
                best = s
            time.sleep(0.25)
    finally:
        print(json.dumps(best), flush=True)
