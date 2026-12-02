#!/usr/bin/python3 -B
"""Probe B: find every copy of the two tokens in an image, and say what each copy sits in.

  b_scan.py IMAGE

The whole file is read, holes included. One line per copy: the token, its byte offset, the block,
and what the image's own tables (as they are on disk, the journal not replayed) say of that
block: a block of the journal, a free block, or a block in use. The last line is JSON.
"""
import json, os, sys
from b_ext4 import Image, Refused, BS, BPG
from b_make import V1, V2


def find_all(path, patterns):
    """Byte offsets of every copy of each pattern, reading the file in pieces that overlap."""
    hits = {p: set() for p in patterns}
    keep = max(len(p) for p in patterns) - 1
    with open(path, 'rb') as f:
        at, tail = 0, b''
        while True:
            chunk = f.read(8 << 20)
            if not chunk:
                break
            data = tail + chunk
            for p in patterns:
                i = data.find(p)
                while i >= 0:
                    hits[p].add(at - len(tail) + i)
                    i = data.find(p, i + 1)
            tail = data[-keep:]
            at += len(chunk)
    return {p: sorted(found) for p, found in hits.items()}


def describe(img, block):
    if img is None:
        return 'unknown'
    if block in img.jset:
        return 'journal block %d' % img.jmap.index(block)
    bitmap = img.block(img.lay.block_bitmap(block // BPG))
    bit = block % BPG
    return 'in use' if bitmap[bit >> 3] & 1 << (bit & 7) else 'free'


if __name__ == '__main__':
    path = sys.argv[1]
    try:
        img = Image(path)
    except Refused:
        img = None
    hits = find_all(path, [V1, V2])
    for name, token in (('V1', V1), ('V2', V2)):
        for offset in hits[token]:
            print('%s at byte %d (block %d): %s' % (name, offset, offset // BS,
                                                    describe(img, offset // BS)))
    print(json.dumps({'image': path, 'V1': len(hits[V1]), 'V2': len(hits[V2]),
                      'bytes_read': os.path.getsize(path)}))
