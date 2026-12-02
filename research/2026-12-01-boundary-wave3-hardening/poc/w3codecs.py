"""Hand-made compressed streams for the reproducers: bytes a decoder steps over, cut frames,
and bombs. Nothing here is a real secret."""
import struct
import zlib


def gzip_with_header(body, name=None, comment=None, extra=None):
    """A gzip member whose header carries a file name, a comment or an extra field: bytes every
    gzip reader skips and never gives as content (RFC 1952, 2.3.1)."""
    flags = (0x04 if extra is not None else 0) | (0x08 if name is not None else 0) | (0x10 if comment is not None else 0)
    head = b"\x1f\x8b\x08" + bytes([flags]) + b"\0\0\0\0" + b"\0\x03"
    if extra is not None:
        head += struct.pack("<H", len(extra)) + extra
    if name is not None:
        head += name + b"\0"
    if comment is not None:
        head += comment + b"\0"
    c = zlib.compressobj(6, zlib.DEFLATED, -15)
    raw = c.compress(body) + c.flush()
    return head + raw + struct.pack("<II", zlib.crc32(body) & 0xFFFFFFFF, len(body) & 0xFFFFFFFF)


class Bits:
    """Writes bits least significant first, as brotli reads them."""
    def __init__(self):
        self.out = bytearray()
        self.acc = 0
        self.n = 0

    def put(self, value, count):
        for i in range(count):
            self.acc |= ((value >> i) & 1) << self.n
            self.n += 1
            if self.n == 8:
                self.out.append(self.acc)
                self.acc = 0
                self.n = 0

    def align(self):
        if self.n:
            self.out.append(self.acc)
            self.acc = 0
            self.n = 0

    def raw(self, data):
        assert self.n == 0
        self.out += data


def brotli_with_metadata(body, metadata):
    """A brotli stream: a metadata meta-block holding `metadata`, which every brotli decoder skips
    (RFC 7932, 9.2: MNIBBLES 0), then `body` in uncompressed meta-blocks, then the last, empty one."""
    b = Bits()
    b.put(0, 1)                      # WBITS 16
    # Metadata: ISLAST 0, MNIBBLES "11" (0 nibbles), reserved 0, MSKIPBYTES, MSKIPLEN - 1.
    b.put(0, 1)
    b.put(3, 2)
    b.put(0, 1)
    nbytes = 1 if len(metadata) <= 256 else 2
    b.put(nbytes, 2)
    b.put(len(metadata) - 1, 8 * nbytes)
    b.align()
    b.raw(metadata)
    at = 0
    while at < len(body):
        piece = body[at:at + 65536]
        at += len(piece)
        b.put(0, 1)                  # ISLAST 0
        b.put(0, 2)                  # MNIBBLES 4
        b.put(len(piece) - 1, 16)    # MLEN - 1
        b.put(1, 1)                  # ISUNCOMPRESSED
        b.align()
        b.raw(piece)
    b.put(1, 1)                      # ISLAST
    b.put(1, 1)                      # ISLASTEMPTY
    b.align()
    return bytes(b.out)


def zstd_skippable(payload, magic_low=0):
    """A skippable frame (RFC 8878, 3.1.2): every zstd decoder steps over its payload."""
    return struct.pack("<II", 0x184D2A50 | magic_low, len(payload)) + payload


def zstd_raw_frame(blocks, checksum=False, content_size=None, last_type=0):
    """A zstd frame of raw blocks, written by hand: each block's bytes are as they are."""
    fhd = 0
    if checksum:
        fhd |= 0x04
    header = b""
    if content_size is not None:
        fhd |= 0x20 | (2 << 6)       # single segment, 4-byte content size
        header = struct.pack("<I", content_size)
    else:
        fhd |= 0x00
        header = b"\x50"             # window descriptor: 2^(10+10) = 1 MiB
    out = b"\x28\xb5\x2f\xfd" + bytes([fhd]) + header
    for i, blk in enumerate(blocks):
        last = 1 if i == len(blocks) - 1 else 0
        btype = last_type if last else 0
        h = last | (btype << 1) | (len(blk) << 3)
        out += struct.pack("<I", h)[:3] + blk
    if checksum:
        out += b"\0\0\0\0"            # a wrong checksum, on purpose where used
    return out
