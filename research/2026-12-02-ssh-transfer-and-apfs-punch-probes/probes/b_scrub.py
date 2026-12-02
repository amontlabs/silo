#!/usr/bin/python3 -B
"""Probe B: remove from a fork's image everything its filesystem no longer holds.

  b_scrub.py IMAGE [--per-block] [--no-replay] [--keep-journal]

  1. replay the journal: write its committed blocks home, mark it empty;
  2. read the block bitmaps and list the runs of free blocks, joined across groups;
  3. punch each run with fcntl(F_PUNCHHOLE), one call per run. Offsets and lengths are multiples
     of 4 KiB, which is ext4's block here and what APFS asks for;
  4. punch every block of the journal but its superblock: once replayed, the rest is dead.

--per-block punches one block per call for runs of up to 1,024 blocks, to measure what joining
saves. --no-replay and --keep-journal leave out steps 1 and 4: they are the two faults put in on
purpose. Prints one line of JSON with the time of each step, in milliseconds.
"""
import fcntl, json, os, struct, sys, time
from b_ext4 import Image, BS

F_PUNCHHOLE = 99


def punch(fd, first, blocks):
    # struct fpunchhole: flags, reserved, offset, length
    fcntl.fcntl(fd, F_PUNCHHOLE, struct.pack('IIqq', 0, 0, first * BS, blocks * BS))


def scrub(path, per_block=False, replay=True, journal=True):
    t = [time.perf_counter()]
    img = Image(path, write=True)
    t.append(time.perf_counter())
    replayed = img.apply_replay() if replay else 0
    t.append(time.perf_counter())
    runs = img.free_runs()
    t.append(time.perf_counter())
    calls = 0
    for first, length in runs:
        if per_block and length <= 1024:
            for block in range(first, first + length):
                punch(img.fd, block, 1)
            calls += length
        else:
            punch(img.fd, first, length)
            calls += 1
    t.append(time.perf_counter())
    journal_calls = 0
    if journal and img.journal_super()[3] == 0:
        for first, length in img.jextents:
            if first == img.jmap[0]:
                first, length = first + 1, length - 1
            if length:
                punch(img.fd, first, length)
                journal_calls += 1
    t.append(time.perf_counter())
    os.fsync(img.fd)
    t.append(time.perf_counter())
    img.close()
    ms = [round((b - a) * 1000, 3) for a, b in zip(t, t[1:])]
    return {'runs': len(runs), 'free_blocks': sum(n for _, n in runs), 'calls': calls,
            'replayed_blocks': replayed, 'journal_calls': journal_calls,
            'ms_open': ms[0], 'ms_replay': ms[1], 'ms_bitmaps': ms[2], 'ms_punch': ms[3],
            'ms_journal': ms[4], 'ms_fsync': ms[5], 'ms_total': round(sum(ms), 3)}


if __name__ == '__main__':
    flags = sys.argv[2:]
    print(json.dumps(scrub(sys.argv[1], '--per-block' in flags, '--no-replay' not in flags,
                           '--keep-journal' not in flags)))
