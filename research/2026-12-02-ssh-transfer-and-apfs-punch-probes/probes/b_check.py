#!/usr/bin/python3 -B
"""Probe B: a structural check of an ext4 image, standing in for `e2fsck -fn`.

  b_check.py IMAGE [--replay]

It walks the tree from the root and checks what e2fsck's five passes check, for the features
these images have:

  - every inode in use is reached from the root, its link count is the number of names it has,
    and its type matches the type its names give;
  - every extent lies in the data area, no block has two owners, an inode's block count and size
    fit its extents;
  - every directory block is a chain of records that fills the block, starts with "." and "..",
    and holds no name twice;
  - the block and inode bitmaps are, bit for bit, what the walk found;
  - the free counts of each group and of the superblock are the bitmaps' counts;
  - the journal is empty and needs_recovery is off (with --replay the journal's blocks are read
    in place of the home blocks and this is not checked).

Prints "clean" and a digest of every file's path, size and contents, or the problems. The digest
is the same for two images whose files are the same, wherever their free blocks differ.
"""
import hashlib, json, struct, sys
from b_ext4 import (Image, Refused, extents_of, BS, BPG, ISIZE, ROOT, JOURNAL_INO, FIRST_INO,
                    RECOVER)


def check(path, replay=False):
    img = Image(path)
    lay, problems = img.lay, []
    overlay = img.journal_replay()[0] if replay else {}

    def bad(text):
        if len(problems) < 30:
            problems.append(text)

    def block(n):
        return overlay.get(n) or img.block(n)

    def inode(ino):
        blk, off = lay.inode_at(ino)
        return block(blk)[off:off + ISIZE]

    if not replay:
        if img.journal_super()[3] != 0:
            bad('the journal is not empty')
        if img.incompat & RECOVER:
            bad('needs_recovery is set')
    owner = {}

    def claim(first, n, who):
        for b in range(first, first + n):
            g = b // BPG
            if b >= lay.blocks or b < lay.first_data(g):
                bad('%s holds block %d, which is not a data block' % (who, b))
            elif b in owner:
                bad('block %d belongs to %s and to %s' % (b, owner[b], who))
            owner[b] = who

    def blocks_of(ino, raw, who):
        try:
            ext = extents_of(raw)
        except Refused as e:
            bad('%s: %s' % (who, e))
            return []
        out, expect = [], 0
        for lblk, first, n in ext:
            if lblk != expect or not 0 < n <= 32768:
                bad('%s: extent at %d of %d blocks is out of order' % (who, lblk, n))
            expect = lblk + n
            claim(first, n, who)
            out += range(first, first + n)
        if struct.unpack_from('<I', raw, 0x1C)[0] != len(out) * 8:
            bad('%s: block count' % who)
        return out

    jraw = inode(JOURNAL_INO)
    blocks_of(JOURNAL_INO, jraw, 'the journal')
    names, kinds, digest = {}, {}, hashlib.sha256()
    queue, dirs_in_group, files = [(ROOT, ROOT, b'')], [0] * lay.groups, 0
    names[ROOT] = 0
    while queue:
        ino, parent, path_of = queue.pop()
        raw = inode(ino)
        mode, size = struct.unpack_from('<H', raw, 0)[0], struct.unpack_from('<I', raw, 4)[0]
        who = 'inode %d (%s)' % (ino, path_of.decode() or '/')
        if struct.unpack_from('<I', raw, 0x14)[0]:
            bad('%s has a deletion time' % who)
        blks = blocks_of(ino, raw, who)
        if mode & 0xF000 == 0x8000:
            files += 1
            if not (len(blks) - 1) * BS < size <= len(blks) * BS and not (size == 0 and not blks):
                bad('%s: size %d does not fit %d blocks' % (who, size, len(blks)))
            data = b''.join(block(b) for b in blks)[:size]
            digest.update(b'%s\0%d\0%s\0' % (path_of, size, hashlib.sha256(data).digest()))
            continue
        if mode & 0xF000 != 0x4000:
            bad('%s: mode %o' % (who, mode))
            continue
        dirs_in_group[(ino - 1) // lay.ipg] += 1
        if size != len(blks) * BS:
            bad('%s: a directory of size %d in %d blocks' % (who, size, len(blks)))
        seen, subdirs = set(), 0
        for k, b in enumerate(blks):
            data, o, first = block(b), 0, True
            while o < BS:
                child, rec_len, name_len, kind = struct.unpack_from('<IHBB', data, o)
                if rec_len < 12 or rec_len % 4 or o + rec_len > BS or 8 + name_len > rec_len:
                    bad('%s: a broken record at %d of block %d' % (who, o, b))
                    break
                name = data[o + 8:o + 8 + name_len]
                if k == 0 and o == 0 and (name, child) != (b'.', ino):
                    bad('%s: no "." first' % who)
                if k == 0 and o == 12 and (name, child) != (b'..', parent):
                    bad('%s: no ".." second' % who)
                if child and name not in (b'.', b'..'):
                    if name in seen or b'/' in name or not name:
                        bad('%s: name %r' % (who, name))
                    seen.add(name)
                    if not FIRST_INO <= child <= lay.groups * lay.ipg:
                        bad('%s: %r names inode %d' % (who, name, child))
                    else:
                        if child in names and kind == 2:
                            bad('%s: directory inode %d has two names' % (who, child))
                        names[child] = names.get(child, 0) + 1
                        kinds[child] = kind
                        if kind == 2:
                            subdirs += 1
                        if names[child] == 1:
                            queue.append((child, ino, path_of + b'/' + name))
                o += rec_len
        if struct.unpack_from('<H', raw, 0x1A)[0] != 2 + subdirs:
            bad('%s: link count of a directory with %d directories in it' % (who, subdirs))
    for ino, count in names.items():
        raw = inode(ino)
        mode, links = struct.unpack_from('<H', raw, 0)[0], struct.unpack_from('<H', raw, 0x1A)[0]
        if mode & 0xF000 == 0x8000 and links != count:
            bad('inode %d has %d names and a link count of %d' % (ino, count, links))
        if ino in kinds and kinds[ino] != {0x8000: 1, 0x4000: 2}.get(mode & 0xF000):
            bad('inode %d: its name says type %d, its mode %o' % (ino, kinds[ino], mode))
    free_blocks = free_inodes = 0
    in_use = set(names) | set(range(1, FIRST_INO))
    for g in range(lay.groups):
        want = bytearray(b'\xff' * BS)
        for bit in range(lay.first_data(g) - lay.base(g), lay.group_blocks(g)):
            if lay.base(g) + bit not in owner:
                want[bit >> 3] &= ~(1 << (bit & 7))
        if bytes(want) != block(lay.block_bitmap(g)):
            bad('group %d: the block bitmap is not what the walk found' % g)
        want_inodes = bytearray(b'\xff' * BS)
        for i in range(lay.ipg):
            if g * lay.ipg + i + 1 not in in_use:
                want_inodes[i >> 3] &= ~(1 << (i & 7))
        if bytes(want_inodes) != block(lay.inode_bitmap(g)):
            bad('group %d: the inode bitmap is not what the walk found' % g)
        gdt = b''.join(block(1 + i) for i in range(lay.gdt_blocks))
        fb, fi, nd = struct.unpack_from('<HHH', gdt, g * 32 + 12)
        count_b = sum(1 for bit in range(lay.group_blocks(g)) if not want[bit >> 3] & 1 << (bit & 7))
        count_i = sum(1 for i in range(lay.ipg) if not want_inodes[i >> 3] & 1 << (i & 7))
        if (fb, fi, nd) != (count_b, count_i, dirs_in_group[g]):
            bad('group %d: counts %s, the walk found %s' % (g, (fb, fi, nd),
                                                           (count_b, count_i, dirs_in_group[g])))
        free_blocks += count_b
        free_inodes += count_i
    sb = block(0)[1024:2048] if 0 in overlay else img.sb
    if struct.unpack_from('<II', sb, 0x0C) != (free_blocks, free_inodes):
        bad('superblock: free counts %s, the walk found %s' % (
            struct.unpack_from('<II', sb, 0x0C), (free_blocks, free_inodes)))
    img.close()
    return problems, {'files': files, 'directories': sum(dirs_in_group),
                      'blocks_in_use': len(owner), 'free_blocks': free_blocks,
                      'digest': digest.hexdigest()[:16]}


if __name__ == '__main__':
    problems, facts = check(sys.argv[1], '--replay' in sys.argv)
    for p in problems:
        print('problem: ' + p)
    print(json.dumps(dict(facts, image=sys.argv[1], clean=not problems)))
    sys.exit(1 if problems else 0)
