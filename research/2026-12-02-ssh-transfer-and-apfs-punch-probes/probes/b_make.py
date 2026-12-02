#!/usr/bin/python3 -B
"""Probe B: make an ext4 image that has lived, with a login that was renewed and then removed.

  b_make.py build IMAGE SIZE_MIB RUNS [--data-journal] [--keep-login] [--clean] [--busy]
  b_make.py unlink IMAGE          remove the login from an image whose journal is empty

`build` makes IMAGE, a sparse file, and then:

  1. writes RUNS pairs of files under /var/cache/fill, one of 8 blocks and one of 1 block, and
     removes every 8-block file: RUNS runs of 8 free blocks, each between two files that stay;
  2. writes /home/user/.codex/auth.json holding the refresh token V1 (and checkpoints: this
     happened long ago);
  3. renews the login the way a program does that writes a new file and renames it over the old
     one: auth.json.tmp holds V2, and V1's block is freed;
  4. removes auth.json, unless --keep-login.

Steps 3 and 4 are left in the journal and not written home, as on the disk of a running computer,
unless --clean. With --busy the removals of step 1 and step 2 are left there too. With
--data-journal, file contents go through the journal too (data=journal).
"""
import hashlib, json, os, sys
from b_ext4 import Writer, ROOT, BS

V1 = b'SILO-REFRESH-TOKEN-V1-' + hashlib.sha256(b'silo-wave7d-v1').hexdigest()[:40].encode()
V2 = b'SILO-REFRESH-TOKEN-V2-' + hashlib.sha256(b'silo-wave7d-v2').hexdigest()[:40].encode()
RUN_BLOCKS = 8


def login(token):
    return json.dumps({'OPENAI_API_KEY': None, 'tokens': {
        'id_token': 'eyJhbGciOiJSUzI1NiJ9.' + 'x' * 400, 'access_token': 'at-' + 'y' * 300,
        'refresh_token': token.decode(), 'account_id': 'acct-0000'},
        'last_refresh': '2026-12-02T09:00:00Z'}, indent=2).encode()


def build(path, size_mib, runs, data_journal, keep_login, clean, busy=False):
    journal = 1024 if size_mib <= 64 else 4096 if size_mib <= 1024 else 16384
    w = Writer(path, size_mib << 20, journal, data_journal=data_journal)
    home = w.mkdir(ROOT, b'home')
    codex = w.mkdir(w.mkdir(home, b'user'), b'.codex')
    fill = w.mkdir(w.mkdir(w.mkdir(ROOT, b'var'), b'cache'), b'fill')
    w.create(codex, b'config.toml', b'model = "gpt-6.2"\n')
    w.commit(checkpoint=True)
    folders = [w.mkdir(fill, b'%03d' % i, blocks=2) for i in range((runs + 127) // 128)]
    w.commit(checkpoint=True)
    for i in range(runs):
        w.create(folders[i // 128], b'f%05d' % i, (b'FILL-%05d-' % i) * (RUN_BLOCKS * BS // 11))
        w.create(folders[i // 128], b'k%05d' % i, b'KEEP-%05d\n' % i * 300)
        if i % 128 == 127:
            w.commit(checkpoint=True)
    w.commit(checkpoint=True)
    for i in range(runs):
        w.unlink(folders[i // 128], b'f%05d' % i)
        if i % 512 == 511:
            w.commit(checkpoint=not busy)
    w.commit(checkpoint=not busy)
    w.create(codex, b'auth.json', login(V1), mode=0o600)
    w.commit(checkpoint=not busy)
    w.create(codex, b'auth.json.tmp', login(V2), mode=0o600)
    w.rename(codex, b'auth.json.tmp', b'auth.json')
    w.commit()
    if not keep_login:
        w.unlink(codex, b'auth.json')
        w.commit()
    w.close(clean)


def unlink(path):
    w = Writer(path)
    w.unlink(w.lookup(b'/home/user/.codex'), b'auth.json')
    w.close(False)


if __name__ == '__main__':
    if sys.argv[1] == 'build':
        flags = sys.argv[5:]
        build(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), '--data-journal' in flags,
              '--keep-login' in flags, '--clean' in flags, '--busy' in flags)
    elif sys.argv[1] == 'unlink':
        unlink(sys.argv[2])
    print(json.dumps({'image': sys.argv[2], 'st_blocks': os.stat(sys.argv[2]).st_blocks}))
