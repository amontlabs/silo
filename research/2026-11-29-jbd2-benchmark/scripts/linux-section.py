"""Ubuntu 26.04's arm64 vmlinuz is a PE stub (.dtbauto, .hwids, .uname, .linux sections) whose
.linux section holds the EFI zboot image. Writes that section to OUT for the Mac kit's kernel.py.

    python3 -I linux-section.py VMLINUZ OUT
"""
import struct, sys

d = open(sys.argv[1], "rb").read()
pe = struct.unpack("<I", d[0x3C:0x40])[0]
nsec = struct.unpack("<H", d[pe + 6:pe + 8])[0]
opt = struct.unpack("<H", d[pe + 20:pe + 22])[0]
sh = pe + 24 + opt
for i in range(nsec):
    s = d[sh + 40 * i:sh + 40 * i + 40]
    if s[:8].rstrip(b"\0") == b".linux":
        vsz, va, rsz, rp = struct.unpack("<IIII", s[8:24])
        open(sys.argv[2], "wb").write(d[rp:rp + vsz])
        print("wrote .linux section, %d bytes" % vsz)
        sys.exit(0)
sys.exit("no .linux section")
