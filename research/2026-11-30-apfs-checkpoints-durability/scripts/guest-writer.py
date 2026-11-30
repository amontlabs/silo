"""guest-writer.py FILE SLOTS LATFILE: inside the computer, writes numbered 4 KiB records one after
another into FILE (already written in full with zeroes), record i into slot i % SLOTS, each with
O_DIRECT and O_DSYNC, so a record is on the disk before the next is written. Each record carries
its number, the time, the run (the writer's start time: every run starts again at record 0 in the
same file) and a CRC32 of the rest. Stops on SIGTERM and writes each record's write latency in
nanoseconds, as little-endian u64 in record order, to LATFILE.

guest-writer.py check IMAGE_FILE SLOTS: reads a copy of FILE taken from a checkpoint and prints
one JSON line: whether it holds a prefix of the newest run's records (every record up to some n,
none after, none torn). Slots the newest run has not reached yet may hold an older run's records.
"""
import json
import mmap
import os
import signal
import struct
import sys
import time
import zlib

BS = 4096
MAGIC = b"SILOREC1"


def record(i, run):
    body = MAGIC + struct.pack("<QQQ", i, time.time_ns(), run)
    body += (struct.pack("<Q", i * 0x9E3779B97F4A7C15 & (2**64 - 1)) * ((BS - 4 - len(body)) // 8 + 1))[: BS - 4 - len(body)]
    return body + struct.pack("<I", zlib.crc32(body))


def write(path, slots, latfile):
    fd = os.open(path, os.O_RDWR | os.O_DIRECT | os.O_DSYNC)
    buf = mmap.mmap(-1, BS)
    lat = bytearray()
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    i = 0
    run = time.time_ns()
    while not stop:
        buf.seek(0)
        buf.write(record(i, run))
        t = time.monotonic_ns()
        os.pwrite(fd, buf, (i % slots) * BS)
        lat += struct.pack("<Q", time.monotonic_ns() - t)
        i += 1
    with open(latfile, "wb") as f:
        f.write(lat)
    print(i)


def check(path, slots):
    data = open(path, "rb").read()
    seen = {}
    torn = zeroes = 0
    for s in range(slots):
        b = data[s * BS:(s + 1) * BS]
        if len(b) < BS or b == bytes(BS):
            zeroes += 1
            continue
        if b[:8] != MAGIC or struct.unpack("<I", b[-4:])[0] != zlib.crc32(b[:-4]):
            torn += 1
            continue
        n, _, run = struct.unpack("<QQQ", b[8:32])
        if n % slots != s:
            torn += 1
            continue
        seen[s] = (run, n)
    if not seen:
        return {"prefix": torn == 0, "n": -1, "torn": torn, "missing": 0, "zero_slots": zeroes}
    run = max(r for r, _ in seen.values())
    top = max(n for r, n in seen.values() if r == run)
    missing = sum(1 for i in range(max(0, top - slots + 1), top + 1) if seen.get(i % slots) != (run, i))
    older = sum(1 for r, _ in seen.values() if r != run)
    return {"prefix": torn == 0 and missing == 0, "n": top, "torn": torn, "missing": missing, "zero_slots": zeroes,
            "older_run_slots": older}


if __name__ == "__main__":
    if sys.argv[1] == "check":
        print(json.dumps(check(sys.argv[2], int(sys.argv[3]))))
    else:
        write(sys.argv[1], int(sys.argv[2]), sys.argv[3])
