"""Rebuilds the three seed images into the folder given as argument.

clean.ext4 is a 32 MiB ext4 made by mkfs.ext4 1.47.2 (`mkfs.ext4 -F -q -b 4096 -L silo -J size=4
-d src clean.ext4 32M`) on Ubuntu, from a tree holding a file named "new\\n12\\t0\\tfile\\t0\\t644\\tmade-up",
one named "tab\\tname", one named "esc\\x0a" (a backslash, literally), two symlinks, 40 small files
and docs/big.bin, 300,000 random bytes whose 73 data blocks are zeroed here: no parser reads
file data. j-csum.ext4 and j-nocsum.ext4 are clean.ext4 after debugfs wrote two committed jbd2
transactions into its journal (`jo [-c]; jw -b 300,301,302 FILE; jc; jo [-c]; jw -r 301 FILE; jc`),
with csum v3 and with no journal checksum; they are stored as the blocks that differ from it.
"""
import gzip
import os
import struct
import sys

here = os.path.dirname(os.path.abspath(__file__))
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
clean = gzip.decompress(open(os.path.join(here, "clean.ext4.gz"), "rb").read())
open(os.path.join(out, "clean.ext4"), "wb").write(clean)
for name in ("j-csum", "j-nocsum"):
    img = bytearray(clean)
    raw = gzip.decompress(open(os.path.join(here, name + ".blocks.gz"), "rb").read())
    for i in range(0, len(raw), 8 + 4096):
        (b,) = struct.unpack("<Q", raw[i:i + 8])
        img[b * 4096:(b + 1) * 4096] = raw[i + 8:i + 8 + 4096]
    open(os.path.join(out, name + ".ext4"), "wb").write(bytes(img))
