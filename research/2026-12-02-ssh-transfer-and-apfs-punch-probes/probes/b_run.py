#!/usr/bin/python3 -B
"""Probe B: clone an ext4 image with clonefile(2), scrub the clone, and say what it cost.

  b_run.py erase DIR                 the tokens before and after, for each kind of image
  b_run.py faults DIR                the checks, each against a fault put in on purpose
  b_run.py bench DIR SIZE_MIB RUNS   one cell of the cost table

DIR is a folder on the APFS volume to measure, and is where main.raw and fork.raw are made and
removed. One JSON line per result is printed.
"""
import ctypes, fcntl, hashlib, json, os, subprocess, sys, time
from b_ext4 import Image, BS, BPG
from b_make import build, unlink
from b_scan import find_all, describe, V1, V2
from b_scrub import scrub, punch
from b_check import check

libc = ctypes.CDLL(None, use_errno=True)
HERE = os.path.dirname(os.path.abspath(__file__))
READER = os.path.join(HERE, '..', '..', 'mac-test-kit', 'py', 'linuxmain', 'ext4read.py')
F_FULLFSYNC = 51


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(8 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def clone(src, dst):
    """clonefile(2), timed. Returns milliseconds."""
    t = time.perf_counter()
    if libc.clonefile(src.encode(), dst.encode(), 0) != 0:
        raise OSError(ctypes.get_errno(), 'clonefile')
    return round((time.perf_counter() - t) * 1000, 3)


def settle(*paths):
    """Flush each file to the drive, so the volume's free space counts what was done to it."""
    for p in paths:
        fd = os.open(p, os.O_RDONLY)
        fcntl.fcntl(fd, F_FULLFSYNC)
        os.close(fd)


def free_kib(folder):
    v = os.statvfs(folder)
    return v.f_bavail * v.f_frsize // 1024


def kib(path):
    return os.stat(path).st_blocks // 2


def tokens(path):
    """Where each token is in an image: 'V1 byte 6353728, block 1551, in use'."""
    img = Image(path)
    hits = find_all(path, [V1, V2])
    out = ['%s byte %d, block %d, %s' % (name, o, o // BS, describe(img, o // BS))
           for name, tok in (('V1', V1), ('V2', V2)) for o in hits[tok]]
    img.close()
    return out


def other_reader(*args):
    """The repository's own ext4 reader, written and checked apart from this probe."""
    p = subprocess.run([sys.executable, '-B', READER, *args], stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL)
    return p.stdout.decode().strip().splitlines()


def erase(folder):
    main, fork = folder + '/main.raw', folder + '/fork.raw'
    cases = [('64 MiB', 64, 100, []), ('64 MiB, data=journal', 64, 100, ['data-journal']),
             ('64 MiB, shut down cleanly', 64, 100, ['clean']),
             ('64 MiB, login removed in the fork', 64, 100, ['keep-login']),
             ('64 MiB, 1,000 removals still in the journal', 64, 1000, ['busy']),
             ('512 MiB', 512, 100, []), ('4 GiB', 4096, 100, [])]
    for name, size, runs, flags in cases:
        for p in (main, fork):
            if os.path.exists(p):
                os.unlink(p)
        build(main, size, runs, 'data-journal' in flags, 'keep-login' in flags, 'clean' in flags,
              'busy' in flags)
        settle(main)
        before = sha256(main)
        clone(main, fork)
        if 'keep-login' in flags:
            img = Image(fork, write=True)      # what mounting the fork does first
            img.apply_replay()
            img.close()
            unlink(fork)
        found = tokens(fork)
        result = scrub(fork)
        left = tokens(fork)
        problems, facts = check(fork)
        main_problems, main_facts = check(main, replay=True)
        after = sha256(main)
        print(json.dumps({
            'image': name, 'tokens_in_fork_before': found, 'tokens_in_fork_after': left,
            'tokens_in_main_after': len(tokens(main)),
            'main_sha256_before': before[:16], 'main_sha256_after': after[:16],
            'main_unchanged': before == after, 'fork_check': problems or 'clean',
            'fork_files': facts['files'], 'fork_free_blocks': facts['free_blocks'],
            'same_files_as_main': facts['digest'] == main_facts['digest'],
            'other_reader_diff': other_reader('diff', main, fork)[-1].replace('\t', ' '),
            'other_reader_replays': other_reader('journal', main)[-1].split(':')[0],
            'runs_punched': result['runs'], 'journal_blocks_replayed': result['replayed_blocks'],
            'ms_total': result['ms_total']}))
    os.unlink(main)
    os.unlink(fork)


def faults(folder):
    """Each check has to fail when the thing it checks is broken on purpose."""
    main, fork = folder + '/main.raw', folder + '/fork.raw'

    def fresh(*flags):
        for p in (main, fork):
            if os.path.exists(p):
                os.unlink(p)
        build(main, 64, 100, 'data-journal' in flags, False, 'clean' in flags)
        clone(main, fork)

    fresh()
    scrub(fork, replay=False)
    print(json.dumps({'fault': 'free blocks punched without replaying the journal',
                      'tokens_left': tokens(fork)}))
    fresh('data-journal')
    scrub(fork, journal=False)
    print(json.dumps({'fault': 'data=journal, journal replayed and not punched',
                      'tokens_left': tokens(fork)}))
    fresh()
    scrub(fork)
    img = Image(fork, write=True)
    first, length = img.free_runs()[0]
    bitmap = bytearray(img.block(img.lay.block_bitmap(first // BPG)))
    bitmap[(first % BPG) >> 3] |= 1 << (first % BPG & 7)
    os.pwrite(img.fd, bitmap, img.lay.block_bitmap(first // BPG) * BS)
    img.close()
    print(json.dumps({'fault': 'one free block marked in use after the scrub',
                      'check': check(fork)[0]}))
    fresh()
    img = Image(fork, write=True)
    img.apply_replay()
    live = [b for b in range(img.lay.first_data(0), img.lay.blocks) if b not in img.jset
            and describe(img, b) == 'in use'][-1]
    punch(img.fd, live, 1)                   # a block a file still holds
    img.close()
    problems, facts = check(fork)
    print(json.dumps({'fault': 'one block of a file punched', 'check': problems or 'clean',
                      'same_files_as_main': facts['digest'] == check(main, replay=True)[1]['digest']}))
    os.unlink(main)
    os.unlink(fork)


def bench(folder, size, runs):
    main, fork = folder + '/main.raw', folder + '/fork.raw'
    for p in (main, fork):
        if os.path.exists(p):
            os.unlink(p)
    if runs * 9 + 1500 + (1024 if size <= 64 else 4096 if size <= 1024 else 16384) > size * 256:
        print(json.dumps({'size_mib': size, 'runs': runs, 'skipped': 'does not fit'}))
        return
    build(main, size, runs, False, False, False)
    settle(main)
    before = sha256(main)
    row = {'size_mib': size, 'runs': runs, 'main_kib': kib(main)}
    for mode in ('clone only', 'joined', 'joined', 'joined', 'per block'):
        free0 = free_kib(folder)
        ms_clone = clone(main, fork)
        settle(fork)
        free1 = free_kib(folder)
        fork_cloned = kib(fork)
        r = scrub(fork, per_block=(mode == 'per block')) if mode != 'clone only' else {}
        t = time.perf_counter()
        settle(fork)
        ms_flush = round((time.perf_counter() - t) * 1000, 3)
        free2 = free_kib(folder)
        left = len(tokens(fork)) if mode != 'clone only' else None
        out = dict(row, mode=mode, ms_clone=ms_clone, ms_flush=ms_flush, clone_cost_kib=free0 - free1,
                   scrub_cost_kib=free1 - free2, fork_kib_cloned=fork_cloned, fork_kib=kib(fork),
                   main_kib_after=kib(main), tokens_left=left)
        if r:
            r['free_runs'] = r.pop('runs')
        out.update(r)
        if mode == 'per block':
            out['fork_check'] = check(fork)[0] or 'clean'
        print(json.dumps(out), flush=True)
        os.unlink(fork)
    print(json.dumps(dict(row, main_unchanged=sha256(main) == before)), flush=True)
    os.unlink(main)


if __name__ == '__main__':
    if sys.argv[1] == 'erase':
        erase(sys.argv[2])
    elif sys.argv[1] == 'faults':
        faults(sys.argv[2])
    elif sys.argv[1] == 'bench':
        bench(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]))
