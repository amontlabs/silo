//! The helper's reader of the computer's report rings: the region Silo's kernel writes in place
//! (`vm/kernel/patches/0001` to `0008`, format version 3, magic "SILORNG3"), read by the host
//! with no exit to it per report.
//!
//! Layout of the region, little endian:
//!
//!   0      control: magic u64, version u32, rec_size u32, nrings u32, stat_cpus u32,
//!          stat_size u32, coalesce u32, epoch u64, mono u64, argv_max u32, names u32,
//!          data_off[2] u64, nslots[2] u64, rawblk u32, rate u32
//!   512    ring 0's control, then ring 1's at 1024, 512 bytes each: head u64 at 0
//!          (sequence number | drops << 32 | generation << 56), drops_total u64 at 128,
//!          drops_rate u64 at 136, tail u64 at 256 (written by the host only)
//!   4096   counters, one block per CPU (not read here)
//!   65536  the rings: 64-byte slots, each ring a power of two of them
//!
//! A slot is committed when its first word is its 32-bit sequence number + 1 (so 1 to 2^32).
//! The host reads slot `tail` while that word is `(tail mod 2^32) + 1`, then moves `tail`. A
//! record with text is followed, in the same reservation, by its pieces (kind 31): flags bits 8
//! to 15 of the record say how many, each piece's flags hold its index and how many of its 48
//! bytes are text. A record's `drops` field holds, in bits 0 to 23, exactly how many records of
//! its ring were dropped just before it (`SILO_F_DROPS_MORE`, 0x80, when that count reached its
//! limit) and, in bits 24 to 31, the host's generation its reservation saw. The host changes the
//! generation in both heads while no vCPU runs, when it restores or forks the computer.
//!
//! Everything in the region is the guest's to write, the control block too, at any moment. So
//! the layout is read once, checked, and kept; the tail is the reader's own count, written out
//! and never read back; each slot is copied once and only the copy is read; every loop is bounded
//! by the ring's size and the caller's budget. Nothing a guest writes stops the reader: a slot out
//! of place is counted and passed over.
//!
//! The kernel publishes a slot by storing its commit word with release semantics after the rest
//! (`smp_store_release`). The reader loads the commit word with acquire semantics and only then
//! copies the slot, so on a weakly ordered CPU (Apple silicon) it never sees a new commit word
//! with old bytes; it publishes its tail with release semantics, after it has read the slots the
//! tail frees.
//!
//! Every slot the reader inspects costs one slot of the caller's budget, a piece too, and a probe
//! of a slot not committed yet. A record whose pieces are not all committed is kept, with the
//! pieces read so far, across drains.
//!
//! A slot the kernel has reserved (its head is past it) and not committed for `stall_drains_max`
//! drains is passed over: a record whose pieces never came with its whole reservation, or a slot
//! a vCPU that was paused wrote over with an older record's piece once the ring had wrapped (on
//! SMP a vCPU commits a record's header before it writes its pieces). The slots passed over are
//! counted, the next record says how many, and the host's generation moves on, so every record
//! reserved before is marked stale: a guest cannot hold its ring, or the reader, by leaving a slot
//! unwritten or writing one late.

const std = @import("std");

pub const magic: u64 = 0x33474e524f4c4953; // "SILORNG3"
pub const version: u32 = 3;
pub const rec_size = 64;
pub const rings = 2;
pub const ring_ctl_off = 512;
pub const ring_ctl_size = 512;
pub const head_off = 0;
pub const drops_total_off = 128;
pub const drops_rate_off = 136;
pub const tail_off = 256;
pub const data_off_min = 65536;
pub const piece_bytes = 48;
/// The most pieces a record names: flags bits 8 to 15.
pub const pieces_max = 255;
pub const text_max = pieces_max * piece_bytes;
/// A ring holds at most 2^31 records: sequence numbers are 32 bits.
pub const slots_max: u64 = 1 << 31;

pub const seq_mask: u64 = 0xffff_ffff;
pub const drops_max: u32 = 0xff_ffff;

pub const f_thread = 0x01;
pub const f_dir = 0x02;
pub const f_trunc = 0x04;
pub const f_fault = 0x08;
pub const f_datasync = 0x10;
pub const f_v6 = 0x20;
pub const f_udp = 0x40;
pub const f_drops_more = 0x80;

/// The two rings: processes, and files and sockets.
pub const Ring = enum(u1) { proc = 0, file = 1 };

/// Kinds of report, as the kernel numbers them.
pub const Kind = enum(u16) {
    fork = 1,
    exec = 2,
    exit = 3,
    create = 4,
    link = 5,
    unlink = 6,
    rename = 7,
    rename_over = 8,
    write = 9,
    mmap_write = 10,
    mmap_shared = 11,
    tmpfile = 12,
    setattr = 13,
    connect = 14,
    cgroup = 16,
    sync = 17,
    tcp_syn = 18,
    egress = 19,
    blkwrite = 20,
    rawsock = 21,
    udp_send = 22,
    ptrace = 23,
    memwrite = 24,
    piece = 31,
    _,
};

/// The ring a kind is written in, or null for a kind no record has.
pub fn ringOf(kind: Kind) ?Ring {
    return switch (kind) {
        .fork, .exec, .exit, .cgroup, .ptrace, .memwrite => .proc,
        .create, .link, .unlink, .rename, .rename_over, .write, .mmap_write, .mmap_shared, .tmpfile, .setattr, .connect, .sync, .tcp_syn, .egress, .blkwrite, .rawsock, .udp_send => .file,
        .piece => null,
        _ => null,
    };
}

/// The number of the piece kind, as a slot holds it.
pub const piece_kind: u16 = 31;

fn sameRing(a: Ring, b: Ring) bool {
    return switch (a) {
        .proc => switch (b) {
            .proc => true,
            .file => false,
        },
        .file => switch (b) {
            .proc => false,
            .file => true,
        },
    };
}

/// Drains that may end on a record still missing a piece before the record is passed over.
pub const stall_drains_max = 8;

/// The region as the host maps it: 8-byte aligned, so that its words load atomically.
pub const Region = []align(8) u8;

comptime {
    // The region is little endian, and a word loaded atomically is in the machine's order.
    if (@import("builtin").cpu.arch.endian() != .little) @compileError("the report rings are read only on little-endian hosts");
}

fn loadAcquire(region: Region, at: usize) u64 {
    const word: *const u64 = @ptrCast(@alignCast(&region[at..][0..8].*));
    return @atomicLoad(u64, word, .acquire);
}

fn storeRelease(region: Region, at: usize, v: u64) void {
    const word: *u64 = @ptrCast(@alignCast(&region[at..][0..8].*));
    @atomicStore(u64, word, v, .release);
}

pub const LayoutError = error{ TooSmall, BadMagic, BadVersion, BadRecordSize, BadRingCount, BadRing, Unaligned };

/// Where each ring lies, read once from the control block and checked against the region.
pub const Layout = struct {
    data_off: [rings]u64,
    nslots: [rings]u64,

    pub fn parse(region: Region) LayoutError!Layout {
        if (region.len < data_off_min) return error.TooSmall;
        // The kernel stores the magic last, with release semantics, once the header is written.
        if (loadAcquire(region, 0) != magic) return error.BadMagic;
        if (rd(u32, region, 8) != version) return error.BadVersion;
        if (rd(u32, region, 12) != rec_size) return error.BadRecordSize;
        if (rd(u32, region, 16) != rings) return error.BadRingCount;
        var l: Layout = .{ .data_off = undefined, .nslots = undefined };
        var r: usize = 0;
        while (r < rings) : (r += 1) {
            const off = rd(u64, region, 56 + 8 * r);
            const n = rd(u64, region, 72 + 8 * r);
            if (n == 0 or n > slots_max or !std.math.isPowerOfTwo(n)) return error.BadRing;
            if (off < data_off_min or off % rec_size != 0) return error.BadRing;
            const end = std.math.add(u64, off, n * rec_size) catch return error.BadRing;
            if (end > region.len) return error.BadRing;
            l.data_off[r] = off;
            l.nslots[r] = n;
        }
        // The two rings never share a slot.
        const a_end = l.data_off[0] + l.nslots[0] * rec_size;
        const b_end = l.data_off[1] + l.nslots[1] * rec_size;
        if (l.data_off[0] < b_end and l.data_off[1] < a_end) return error.BadRing;
        return l;
    }
};

fn rd(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn wr(comptime T: type, bytes: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], v, .little);
}

/// One report, as the reader hands it on.
pub const Record = struct {
    ring: Ring,
    /// The reader's count of this ring's slots before this record: grows past 2^32.
    seq: u64,
    kind: Kind,
    flags: u16,
    /// Records of this ring dropped just before this one, exactly; with `gap_more`, at least.
    gap_before: u32,
    gap_more: bool,
    /// The host generation the record's reservation saw.
    generation: u8,
    /// Reserved before the host's last change of generation: before a restore or a fork.
    stale: bool,
    ts: u64,
    pid: u32,
    pser: u32,
    ino: u64,
    gen: u32,
    tid: u32,
    dev: u32,
    aux32: u32,
    aux: u64,
    /// The record's text, from its pieces; empty when it has none.
    text: []const u8,
    /// False when a piece was out of place: the text stops before it.
    text_whole: bool,
    /// Slots the reader passed over just before this record: records whose pieces never came.
    passed_over_before: u64,
};

/// What the reader passed over or counted, for the helper's own counters.
pub const Stats = struct {
    records: u64 = 0,
    pieces: u64 = 0,
    /// Records the kernel said it dropped, summed from the records' gap counts.
    gaps: u64 = 0,
    gaps_more: u64 = 0,
    stale: u64 = 0,
    /// A committed slot that is not a record of this ring: a piece with no record, a kind the
    /// ring does not hold, or a record whose pieces cannot fit the ring.
    malformed: u64 = 0,
    bad_text: u64 = 0,
    /// Records passed over because a piece never came, and the slots they held.
    evicted: u64 = 0,
    evicted_slots: u64 = 0,
    /// Slots inspected, committed or not.
    probes: u64 = 0,
};

pub const Sink = struct {
    ctx: *anyopaque,
    record: *const fn (ctx: *anyopaque, r: *const Record) void,
};

/// Why a drain stopped.
pub const Stop = enum {
    /// The next slot is not committed yet.
    empty,
    /// A record is committed and some of its pieces not yet: it is read whole on a later drain.
    pieces_pending,
    /// The caller's budget of slots was spent.
    budget,
};

/// A record read, with the pieces read so far, waiting for the rest.
const Staged = struct {
    seq: u64,
    rec: [rec_size]u8,
    pieces: u64,
    have: u64 = 0,
    text_len: usize = 0,
    whole: bool = true,
    stalls: u32 = 0,
    text: [text_max]u8 = undefined,
};

pub const Reader = struct {
    layout: Layout,
    /// The host's count of each ring's slots read; only its low 32 bits match a commit word.
    tail: [rings]u64 = .{ 0, 0 },
    /// The host's generation now.
    generation: u8 = 0,
    stats: Stats = .{},
    staged: [rings]?Staged = .{ null, null },
    /// Slots passed over since the last record handed on, by ring.
    passed_over: [rings]u64 = .{ 0, 0 },
    /// Drains that found the reader's next slot reserved and not committed, by ring.
    stalls: [rings]u32 = .{ 0, 0 },

    pub fn init(region: Region) LayoutError!Reader {
        return .{ .layout = try Layout.parse(region) };
    }

    fn slot(r: *const Reader, ring: usize, seq: u64) usize {
        const mask = r.layout.nslots[ring] - 1;
        return @intCast(r.layout.data_off[ring] + (seq & mask) * rec_size);
    }

    /// The slot of `seq` when it is committed: its commit word loaded with acquire semantics,
    /// then the slot copied once.
    fn committed(r: *const Reader, region: Region, ring: usize, seq: u64) ?[rec_size]u8 {
        const at = r.slot(ring, seq);
        const commit = loadAcquire(region, at);
        if (commit != (seq & seq_mask) + 1) return null;
        var copy: [rec_size]u8 = undefined;
        @memcpy(&copy, region[at..][0..rec_size]);
        // The copy holds the commit word that was checked, whatever the guest wrote since.
        std.mem.writeInt(u64, copy[0..8], commit, .little);
        return copy;
    }

    /// Whether the kernel has reserved sequence number `seq` of ring `ri`: its head is past it,
    /// by no more than the ring holds. The head is the guest's: a forged one makes the reader
    /// pass over only the guest's own records.
    fn reserved(r: *const Reader, region: Region, ri: usize, seq: u64) bool {
        const head = loadAcquire(region, ring_ctl_off + ri * ring_ctl_size + head_off);
        const dist = ((head & seq_mask) -% (seq & seq_mask)) & seq_mask;
        return dist != 0 and dist <= r.layout.nslots[ri];
    }

    /// Reads ring `ring`'s committed records, inspecting at most `budget` slots, handing each
    /// whole record to `sink`, and publishes the new tail into the region.
    pub fn drain(r: *Reader, region: Region, ring: Ring, budget: usize, sink: Sink) Stop {
        const ri: usize = @backingInt(ring);
        const nslots = r.layout.nslots[ri];
        var used: usize = 0;
        defer storeRelease(region, ring_ctl_off + ri * ring_ctl_size + tail_off, r.tail[ri]);
        while (used < budget) {
            const next = if (r.staged[ri]) |st| st.seq + 1 + st.have else r.tail[ri];
            used += 1;
            r.stats.probes += 1;
            const slot_bytes = r.committed(region, ri, next) orelse {
                if (r.staged[ri] == null and !r.reserved(region, ri, next)) {
                    r.stalls[ri] = 0;
                    return .empty;
                }
                r.stalls[ri] += 1;
                if (r.stalls[ri] < stall_drains_max) {
                    return if (r.staged[ri] != null) .pieces_pending else .empty;
                }
                r.passOver(region, ri);
                continue;
            };
            r.stalls[ri] = 0;
            if (r.staged[ri]) |*st| {
                if (st.whole) {
                    const p_kind = rd(u16, &slot_bytes, 8);
                    const p_flags = rd(u16, &slot_bytes, 10);
                    const index = p_flags & 0xff;
                    const bytes = p_flags >> 8;
                    if (p_kind != piece_kind or index != st.have or bytes > piece_bytes) {
                        st.whole = false;
                    } else {
                        @memcpy(st.text[st.text_len..][0..bytes], slot_bytes[16..][0..bytes]);
                        st.text_len += bytes;
                        r.stats.pieces += 1;
                    }
                }
                st.have += 1;
                if (st.have == st.pieces) {
                    r.emit(ring, st, sink);
                    r.tail[ri] = st.seq + 1 + st.pieces;
                    r.staged[ri] = null;
                }
                continue;
            }
            const seq = next;
            const rec = slot_bytes;
            const kind: Kind = @fromBackingInt(@intCast(rd(u16, &rec, 8)));
            const flags = rd(u16, &rec, 10);
            const n_pieces: u64 = flags >> 8;
            const in_ring = if (ringOf(kind)) |k| sameRing(k, ring) else false;
            if (!in_ring or n_pieces + 1 > nslots) {
                r.stats.malformed += 1;
                r.passed_over[ri] += 1;
                r.tail[ri] += 1;
                continue;
            }
            r.staged[ri] = .{ .seq = seq, .rec = rec, .pieces = n_pieces };
            if (n_pieces == 0) {
                if (r.staged[ri]) |*st| r.emit(ring, st, sink);
                r.tail[ri] = seq + 1;
                r.staged[ri] = null;
            }
        }
        return .budget;
    }

    /// Passes over the reader's next slot, reserved and never committed: a staged record with
    /// its whole reservation, or the one slot. The host's generation moves on, so that what was
    /// reserved before is marked stale.
    fn passOver(r: *Reader, region: Region, ri: usize) void {
        const slots: u64 = if (r.staged[ri]) |st| 1 + st.pieces else 1;
        const from: u64 = if (r.staged[ri]) |st| st.seq else r.tail[ri];
        r.stats.evicted += 1;
        r.stats.evicted_slots += slots;
        r.passed_over[ri] += slots;
        r.tail[ri] = from + slots;
        r.staged[ri] = null;
        r.stalls[ri] = 0;
        _ = r.moveGenerationLive(region);
    }

    /// Moves the host's generation on in both heads while vCPUs may run: a compare-and-exchange
    /// of each head word that keeps its sequence number and drops, as a reservation does.
    fn moveGenerationLive(r: *Reader, region: Region) u8 {
        r.generation +%= 1;
        var ri: usize = 0;
        while (ri < rings) : (ri += 1) {
            const at = ring_ctl_off + ri * ring_ctl_size + head_off;
            const word: *u64 = @ptrCast(@alignCast(&region[at..][0..8].*));
            var old = @atomicLoad(u64, word, .acquire);
            // Bounded: a guest that rewrites its head without end loses only the move.
            var tries: usize = 0;
            while (tries < 64) : (tries += 1) {
                const new = (old & 0x00ff_ffff_ffff_ffff) | (@as(u64, r.generation) << 56);
                old = @cmpxchgWeak(u64, word, old, new, .acq_rel, .acquire) orelse break;
            }
        }
        return r.generation;
    }

    fn emit(r: *Reader, ring: Ring, st: *const Staged, sink: Sink) void {
        const ri: usize = @backingInt(ring);
        const rec = &st.rec;
        if (!st.whole) r.stats.bad_text += 1;
        const flags = rd(u16, rec, 10);
        const drops = rd(u32, rec, 12);
        const gap = drops & drops_max;
        const generation: u8 = @intCast(drops >> 24);
        const stale = generation != r.generation;
        const record: Record = .{
            .ring = ring,
            .seq = st.seq,
            .kind = @fromBackingInt(@intCast(rd(u16, rec, 8))),
            .flags = flags,
            .gap_before = gap,
            .gap_more = flags & f_drops_more != 0,
            .generation = generation,
            .stale = stale,
            .ts = rd(u64, rec, 16),
            .pid = rd(u32, rec, 24),
            .pser = rd(u32, rec, 28),
            .ino = rd(u64, rec, 32),
            .gen = rd(u32, rec, 40),
            .tid = rd(u32, rec, 44),
            .dev = rd(u32, rec, 48),
            .aux32 = rd(u32, rec, 52),
            .aux = rd(u64, rec, 56),
            .text = st.text[0..st.text_len],
            .text_whole = st.whole,
            .passed_over_before = r.passed_over[ri],
        };
        r.passed_over[ri] = 0;
        r.stats.records += 1;
        r.stats.gaps += gap;
        if (record.gap_more) r.stats.gaps_more += 1;
        if (stale) r.stats.stale += 1;
        sink.record(sink.ctx, &record);
    }

    /// Changes the host's generation in both rings' heads. Only while no vCPU runs: a restore or
    /// a fork of the computer. Every record reserved afterwards carries it.
    pub fn bumpGeneration(r: *Reader, region: Region) u8 {
        r.generation +%= 1;
        var ri: usize = 0;
        while (ri < rings) : (ri += 1) {
            const at = ring_ctl_off + ri * ring_ctl_size + head_off;
            const head = loadAcquire(region, at);
            storeRelease(region, at, (head & 0x00ff_ffff_ffff_ffff) | (@as(u64, r.generation) << 56));
        }
        return r.generation;
    }
};

/// The serial a process of the boot has: a 64-bit count, of which records carry 32 bits; past
/// them a process gets 0, a gap in the chain of creators and never another process's serial
/// (patch `0002`).
pub fn serialOf(n: u64) u32 {
    return if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else 0;
}

const testing = std.testing;

/// A region with a valid layout: ring 0 of `n0` slots and ring 1 of `n1`.
fn makeRegion(buf: []u8, n0: u64, n1: u64) void {
    @memset(buf, 0);
    wr(u64, buf, 0, magic);
    wr(u32, buf, 8, version);
    wr(u32, buf, 12, rec_size);
    wr(u32, buf, 16, rings);
    wr(u64, buf, 56, data_off_min);
    wr(u64, buf, 64, data_off_min + n0 * rec_size);
    wr(u64, buf, 72, n0);
    wr(u64, buf, 80, n1);
}

/// The kernel's producer, as patches `0001` and `0003` write it: one head word per ring, a
/// reservation that takes the drops before it and the host's generation, and a full ring that
/// counts its records as dropped in head itself.
const Producer = struct {
    region: []u8,
    layout: Layout,

    fn head(p: *Producer, ring: usize) u64 {
        return rd(u64, p.region, ring_ctl_off + ring * ring_ctl_size + head_off);
    }

    fn setHead(p: *Producer, ring: usize, v: u64) void {
        wr(u64, p.region, ring_ctl_off + ring * ring_ctl_size + head_off, v);
    }

    /// Emits a record of `kind` with `text`; false when the ring was full and it was dropped.
    fn emit(p: *Producer, ring: usize, kind: Kind, text: []const u8, pid: u32) bool {
        const n: u32 = @intCast((text.len + piece_bytes - 1) / piece_bytes);
        const old = p.head(ring);
        const seq: u32 = @intCast(old & seq_mask);
        const drops = (old >> 32) & drops_max;
        const tail: u32 = @intCast(rd(u64, p.region, ring_ctl_off + ring * ring_ctl_size + tail_off) & seq_mask);
        const fill: u32 = seq -% tail;
        const size = p.layout.nslots[ring];
        if (fill > size or n + 1 > size - fill) {
            const more: u64 = @min(drops + n + 1, @as(u64, drops_max));
            p.setHead(ring, (old & ~(@as(u64, drops_max) << 32)) | (more << 32));
            return false;
        }
        p.setHead(ring, (old & (@as(u64, 0xff) << 56)) | @as(u64, seq +% n +% 1));
        const gen: u32 = @intCast(old >> 56);
        var rec: [rec_size]u8 = @splat(0);
        wr(u16, &rec, 8, @backingInt(kind));
        var flags: u16 = @intCast(n << 8);
        if (drops == drops_max) flags |= f_drops_more;
        wr(u16, &rec, 10, flags);
        wr(u32, &rec, 12, @as(u32, @intCast(drops)) | (gen << 24));
        wr(u32, &rec, 24, pid);
        p.put(ring, seq, &rec);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var piece: [rec_size]u8 = @splat(0);
            const take = @min(piece_bytes, text.len - i * piece_bytes);
            wr(u16, &piece, 8, @backingInt(Kind.piece));
            wr(u16, &piece, 10, @as(u16, @intCast(i)) | (@as(u16, @intCast(take)) << 8));
            @memcpy(piece[16..][0..take], text[i * piece_bytes ..][0..take]);
            p.put(ring, seq +% 1 +% i, &piece);
        }
        return true;
    }

    fn put(p: *Producer, ring: usize, seq: u32, rec: *[rec_size]u8) void {
        wr(u64, rec, 0, @as(u64, seq) + 1);
        const off = p.layout.data_off[ring] + (seq & (p.layout.nslots[ring] - 1)) * rec_size;
        @memcpy(p.region[@intCast(off)..][0..rec_size], rec);
    }
};

const Seen = struct {
    records: [512]Record = undefined,
    texts: [512][256]u8 = undefined,
    len: usize = 0,

    fn sink(s: *Seen) Sink {
        return .{ .ctx = s, .record = add };
    }

    fn add(ctx: *anyopaque, r: *const Record) void {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        if (s.len >= s.records.len) return;
        s.records[s.len] = r.*;
        const n = @min(r.text.len, 256);
        @memcpy(s.texts[s.len][0..n], r.text[0..n]);
        s.records[s.len].text = s.texts[s.len][0..n];
        s.len += 1;
    }
};

test "a region's layout is checked once, and one out of place is refused" {
    var buf: [data_off_min + 64 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    const l = try Layout.parse(&buf);
    try testing.expectEqual(@as(u64, 16), l.nslots[0]);
    var bad: [buf.len]u8 align(8) = buf;
    wr(u64, &bad, 72, 3);
    try testing.expectError(error.BadRing, Layout.parse(&bad));
    bad = buf;
    wr(u64, &bad, 80, 64);
    try testing.expectError(error.BadRing, Layout.parse(&bad));
    bad = buf;
    wr(u64, &bad, 64, data_off_min);
    try testing.expectError(error.BadRing, Layout.parse(&bad));
    bad = buf;
    wr(u64, &bad, 64, std.math.maxInt(u64) - 63);
    try testing.expectError(error.BadRing, Layout.parse(&bad));
    bad = buf;
    wr(u64, &bad, 0, 0x32474e524f4c4953);
    try testing.expectError(error.BadMagic, Layout.parse(&bad));
    try testing.expectError(error.TooSmall, Layout.parse(buf[0..100]));
}

test "model: the reader gets every record in order with its text, and each gap exactly, across 2^32" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    // Both sides start just below 2^32, so the sequence numbers wrap in the run.
    const start: u64 = (1 << 32) - 40;
    var ri: usize = 0;
    while (ri < rings) : (ri += 1) {
        p.setHead(ri, start & seq_mask);
        reader.tail[ri] = start;
        wr(u64, &buf, ring_ctl_off + ri * ring_ctl_size + tail_off, start);
    }
    // The model: per ring, the records emitted and not yet read, each with the drops before it.
    const Want = struct { kind: Kind, text_len: usize, gap: u32, pid: u32, gen: u8 };
    var want: [rings][256]Want = undefined;
    var want_len = [rings]usize{ 0, 0 };
    var want_at = [rings]usize{ 0, 0 };
    var dropped = [rings]u32{ 0, 0 };
    var text_src: [200]u8 = undefined;
    for (&text_src, 0..) |*b, i| b.* = @intCast('a' + i % 26);
    var pid: u32 = 1;
    var step: usize = 0;
    while (step < 3000) : (step += 1) {
        const ring = rand.uintLessThan(usize, rings);
        switch (rand.uintLessThan(u8, 10)) {
            0...5 => {
                const kind: Kind = if (ring == 0) .exec else .create;
                const text_len = rand.uintAtMost(usize, 100);
                pid += 1;
                if (p.emit(ring, kind, text_src[0..text_len], pid)) {
                    if (want_len[ring] >= 256) {
                        want_len[ring] -= want_at[ring];
                        std.mem.copyForwards(Want, want[ring][0..want_len[ring]], want[ring][want_at[ring]..][0..want_len[ring]]);
                        want_at[ring] = 0;
                    }
                    want[ring][want_len[ring]] = .{ .kind = kind, .text_len = text_len, .gap = dropped[ring], .pid = pid, .gen = reader.generation };
                    want_len[ring] += 1;
                    dropped[ring] = 0;
                } else {
                    dropped[ring] += @intCast(1 + (text_len + piece_bytes - 1) / piece_bytes);
                }
            },
            6...8 => {
                var seen: Seen = .{};
                const stop = reader.drain(&buf, @fromBackingInt(@intCast(ring)), rand.uintAtMost(usize, 40) + 1, seen.sink());
                _ = stop;
                for (seen.records[0..seen.len]) |r| {
                    try testing.expect(want_at[ring] < want_len[ring]);
                    const w = want[ring][want_at[ring]];
                    want_at[ring] += 1;
                    try testing.expectEqual(w.kind, r.kind);
                    try testing.expectEqual(w.gap, r.gap_before);
                    try testing.expectEqual(w.pid, r.pid);
                    try testing.expectEqual(w.text_len, r.text.len);
                    try testing.expect(r.text_whole);
                    try testing.expectEqualStrings(text_src[0..w.text_len], r.text);
                    try testing.expectEqual(w.gen, r.generation);
                    try testing.expect(!r.stale);
                }
            },
            else => {
                // A restore or a fork: the host changes the generation while no vCPU runs, after
                // reading what was there.
                var seen: Seen = .{};
                while (true) {
                    const before = seen.len;
                    var rr: usize = 0;
                    while (rr < rings) : (rr += 1) _ = reader.drain(&buf, @fromBackingInt(@intCast(rr)), 1000, seen.sink());
                    if (seen.len == before) break;
                }
                var rr: usize = 0;
                while (rr < rings) : (rr += 1) want_at[rr] = want_len[rr];
                _ = reader.bumpGeneration(&buf);
            },
        }
    }
    try testing.expect(reader.tail[0] > (1 << 32) or reader.tail[1] > (1 << 32));
    try testing.expectEqual(@as(u64, 0), reader.stats.malformed);
    try testing.expect(reader.stats.gaps > 0);
}

test "a record reserved before the host's last generation is marked stale" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    try testing.expect(p.emit(0, .fork, "", 1));
    // The host's generation moves on as a restore puts back a snapshot: the record in the ring
    // carries the old one.
    reader.generation = 1;
    var seen: Seen = .{};
    _ = reader.drain(&buf, .proc, 10, seen.sink());
    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expect(seen.records[0].stale);
    try testing.expectEqual(@as(u64, 1), reader.stats.stale);
}

test "a record whose pieces are not all committed waits, and a piece with no record is passed over" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    try testing.expect(p.emit(1, .create, "a name longer than forty-eight bytes, so in two pieces", 3));
    // The second piece is not committed yet.
    const off: usize = @intCast(p.layout.data_off[1] + 2 * rec_size);
    wr(u64, &buf, off, 0);
    var seen: Seen = .{};
    try testing.expectEqual(Stop.pieces_pending, reader.drain(&buf, .file, 10, seen.sink()));
    try testing.expectEqual(@as(usize, 0), seen.len);
    wr(u64, &buf, off, 3);
    try testing.expectEqual(Stop.empty, reader.drain(&buf, .file, 10, seen.sink()));
    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expectEqual(@as(u64, 3), rd(u64, &buf, ring_ctl_off + ring_ctl_size + tail_off));
    // A lone piece, then a record of the other ring's kind: both counted and passed over.
    var lone: [rec_size]u8 = @splat(0);
    wr(u16, &lone, 8, @backingInt(Kind.piece));
    p.put(1, 3, &lone);
    var wrong: [rec_size]u8 = @splat(0);
    wr(u16, &wrong, 8, @backingInt(Kind.fork));
    p.put(1, 4, &wrong);
    _ = reader.drain(&buf, .file, 10, seen.sink());
    try testing.expectEqual(@as(u64, 2), reader.stats.malformed);
    try testing.expectEqual(@as(u64, 5), reader.tail[1]);
}

test "fuzz: any bytes in the rings never stop the reader and never move it past its budget" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var prng = std.Random.DefaultPrng.init(0xf022);
    const rand = prng.random();
    var reader = try Reader.init(&buf);
    var round: usize = 0;
    while (round < 5000) : (round += 1) {
        // The guest writes anything anywhere in its rings, control block included, and commits
        // some slots as the reader expects them.
        var k: usize = 0;
        while (k < 8) : (k += 1) {
            const at = rand.uintLessThan(usize, buf.len - 8);
            if (at >= ring_ctl_off + tail_off and at < data_off_min and rand.boolean()) continue;
            wr(u64, &buf, at, rand.int(u64));
        }
        const ring = rand.uintLessThan(usize, rings);
        var c: u64 = 0;
        while (c < 4) : (c += 1) {
            const seq = reader.tail[ring] + c;
            const off: usize = @intCast(reader.layout.data_off[ring] + (seq & (reader.layout.nslots[ring] - 1)) * rec_size);
            wr(u64, &buf, off, (seq & seq_mask) + 1);
            if (rand.boolean()) wr(u16, &buf, off + 8, rand.uintAtMost(u16, 40));
        }
        var seen: Seen = .{};
        const before = reader.tail[ring];
        const budget = rand.uintAtMost(usize, 20) + 1;
        _ = reader.drain(&buf, @fromBackingInt(@intCast(ring)), budget, seen.sink());
        const moved = reader.tail[ring] - before;
        // A record and its pieces go together: at most one reservation past the budget.
        try testing.expect(moved <= budget + pieces_max);
        for (seen.records[0..seen.len]) |r| try testing.expect(r.text.len <= text_max);
    }
}

test "a process past 2^32 - 1 has no serial, never another's" {
    try testing.expectEqual(@as(u32, 0), serialOf(0));
    try testing.expectEqual(@as(u32, 1), serialOf(1));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), serialOf(std.math.maxInt(u32)));
    try testing.expectEqual(@as(u32, 0), serialOf(@as(u64, std.math.maxInt(u32)) + 1));
}

test "a budget of one slot is never overspent, and a record in pieces still arrives whole" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    const text: [130]u8 = @splat('x');
    try testing.expect(p.emit(1, .create, &text, 9));
    var seen: Seen = .{};
    var drains: usize = 0;
    while (seen.len == 0 and drains < 20) : (drains += 1) {
        const before = reader.tail[1];
        _ = reader.drain(&buf, .file, 1, seen.sink());
        // The tail moves only past whole records; never past more slots than the budget plus
        // the ones already inspected on earlier drains.
        try testing.expect(reader.tail[1] - before <= 4);
    }
    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expectEqualStrings(&text, seen.records[0].text);
    // Three pieces and the record: four drains of one slot each.
    try testing.expectEqual(@as(usize, 4), drains);
}

test "a record whose piece never comes is passed over as an exact gap after a bounded number of drains" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    try testing.expect(p.emit(1, .create, "a name longer than forty-eight bytes, so in two pieces", 3));
    // The second piece is never committed: a guest that holds its ring.
    const off: usize = @intCast(p.layout.data_off[1] + 2 * rec_size);
    wr(u64, &buf, off, 0);
    try testing.expect(p.emit(1, .unlink, "", 4));
    var seen: Seen = .{};
    var drains: usize = 0;
    while (drains < 64) : (drains += 1) _ = reader.drain(&buf, .file, 10, seen.sink());
    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expectEqual(@as(u32, 4), seen.records[0].pid);
    try testing.expectEqual(@as(u64, 4), reader.tail[1]);
}

/// A kernel producer on its own thread: each record's fields come from its sequence number, and
/// its commit word is stored last with release semantics, as `smp_store_release` does.
const ThreadProducer = struct {
    region: Region,
    layout: Layout,
    count: u64,

    fn run(p: *ThreadProducer) void {
        var seq: u64 = 0;
        const ri = 1;
        const tail_at = ring_ctl_off + ri * ring_ctl_size + tail_off;
        while (seq < p.count) {
            // Wait for room: the host's tail, published with release semantics.
            if (seq - loadAcquire(p.region, tail_at) >= p.layout.nslots[ri]) {
                std.atomic.spinLoopHint();
                continue;
            }
            const at: usize = @intCast(p.layout.data_off[ri] + (seq & (p.layout.nslots[ri] - 1)) * rec_size);
            // The payload first, in plain stores, the commit word last.
            wr(u16, p.region, at + 8, @backingInt(Kind.write));
            wr(u16, p.region, at + 10, 0);
            wr(u32, p.region, at + 12, 0);
            wr(u32, p.region, at + 24, @truncate(seq *% 7 +% 1));
            wr(u64, p.region, at + 32, seq *% 3);
            wr(u64, p.region, at + 56, ~seq);
            storeRelease(p.region, at, (seq & seq_mask) + 1);
            seq += 1;
        }
    }
};

const Checker = struct {
    next: u64 = 0,
    bad: u64 = 0,

    fn sink(c: *Checker) Sink {
        return .{ .ctx = c, .record = check };
    }

    fn check(ctx: *anyopaque, r: *const Record) void {
        const c: *Checker = @ptrCast(@alignCast(ctx));
        const s = c.next;
        if (r.seq != s or r.pid != @as(u32, @truncate(s *% 7 +% 1)) or r.ino != s *% 3 or r.aux != ~s) c.bad += 1;
        c.next += 1;
    }
};

test "a record published by another thread is read with the bytes written before its commit" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    const layout = try Layout.parse(&buf);
    var producer: ThreadProducer = .{ .region = &buf, .layout = layout, .count = 200_000 };
    var reader = try Reader.init(&buf);
    const t = try std.Thread.spawn(.{}, ThreadProducer.run, .{&producer});
    var checker: Checker = .{};
    while (checker.next < producer.count) {
        _ = reader.drain(&buf, .file, 7, checker.sink());
    }
    t.join();
    try testing.expectEqual(@as(u64, 0), checker.bad);
    try testing.expectEqual(@as(u64, 0), reader.stats.malformed);
}

test "fuzz: a forged control block is refused or gives rings inside the region" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    var prng = std.Random.DefaultPrng.init(0x1a7);
    const rand = prng.random();
    var accepted: usize = 0;
    var i: usize = 0;
    while (i < 20_000) : (i += 1) {
        makeRegion(&buf, 16, 32);
        // Forge the header's fields, with values near the ones that pass and anything else.
        var k: usize = 0;
        while (k < 4) : (k += 1) {
            const at = 8 * rand.uintLessThan(usize, 11);
            const v: u64 = switch (rand.uintLessThan(u8, 4)) {
                0 => rand.int(u64),
                1 => @as(u64, 1) << rand.uintLessThan(u6, 63),
                2 => data_off_min + 64 * rand.uintLessThan(u64, 64),
                else => rand.uintLessThan(u64, 64),
            };
            if (at != 0 or rand.uintLessThan(u8, 8) == 0) wr(u64, &buf, at, v);
        }
        const len = data_off_min + 64 * rand.uintAtMost(usize, 48);
        const l = Layout.parse(buf[0..len]) catch continue;
        accepted += 1;
        for (0..rings) |r| {
            try testing.expect(l.data_off[r] >= data_off_min);
            try testing.expect(l.data_off[r] + l.nslots[r] * rec_size <= len);
            try testing.expect(std.math.isPowerOfTwo(l.nslots[r]));
        }
        // And any drain over it stays inside it.
        var reader: Reader = .{ .layout = l };
        var seen: Seen = .{};
        _ = reader.drain(buf[0..len], .proc, 64, seen.sink());
        _ = reader.drain(buf[0..len], .file, 64, seen.sink());
    }
    try testing.expect(accepted > 0);
}

test "fuzz: no drain ever inspects more slots than its budget, stalled reservations among them" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var prng = std.Random.DefaultPrng.init(0xb0d9);
    const rand = prng.random();
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    var text: [300]u8 = @splat('t');
    var emitted: usize = 0;
    var seen: Seen = .{};
    var round: usize = 0;
    while (round < 20_000) : (round += 1) {
        switch (rand.uintLessThan(u8, 8)) {
            0...3 => if (p.emit(1, .create, text[0..rand.uintAtMost(usize, 300)], 1)) {
                emitted += 1;
            },
            // A vCPU that commits a header and is paused for good, when the ring has room.
            4 => if ((p.head(1) & seq_mask) - reader.tail[1] + 4 <= 32) {
                _ = reserveHeaderOnly(&p, 1, 3, 2);
            },
            else => {},
        }
        const budget = rand.uintAtMost(usize, 5) + 1;
        const probes = reader.stats.probes;
        _ = reader.drain(&buf, .file, budget, seen.sink());
        try testing.expect(reader.stats.probes - probes <= budget);
        if (seen.len == seen.records.len) seen.len = 0;
    }
    try testing.expect(emitted > 0);
    try testing.expect(reader.stats.evicted > 0);
    try testing.expectEqual(@as(u64, 0), reader.stats.malformed);
    // Every stalled reservation was passed over whole: four slots each.
    try testing.expectEqual(4 * reader.stats.evicted, reader.stats.evicted_slots);
}

/// Reserves a record with `pieces` pieces as vCPU 0 does on SMP, and commits only its header:
/// the vCPU is paused before it writes its pieces. Returns the record's sequence number.
fn reserveHeaderOnly(p: *Producer, ring: usize, pieces: u32, pid: u32) u32 {
    const old = p.head(ring);
    const seq: u32 = @intCast(old & seq_mask);
    p.setHead(ring, (old & (@as(u64, 0xff) << 56)) | @as(u64, seq +% pieces +% 1));
    var rec: [rec_size]u8 = @splat(0);
    wr(u16, &rec, 8, @backingInt(Kind.create));
    wr(u16, &rec, 10, @intCast(pieces << 8));
    wr(u32, &rec, 12, @as(u32, @intCast(old >> 56)) << 24);
    wr(u32, &rec, 24, pid);
    p.put(ring, seq, &rec);
    return seq;
}

/// The paused vCPU resumes and writes piece `index` of its record at `seq`, wherever the ring
/// has gone since.
fn latePiece(p: *Producer, ring: usize, seq: u32, index: u32) void {
    var piece: [rec_size]u8 = @splat(0);
    wr(u16, &piece, 8, @backingInt(Kind.piece));
    wr(u16, &piece, 10, @as(u16, @intCast(index)) | (@as(u16, 10) << 8));
    p.put(ring, seq +% 1 +% index, &piece);
}

test "a vCPU that resumes after its record was passed over and writes over a newer slot never wedges the ring" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    // vCPU 0 commits a header of two pieces, then is paused.
    const stalled = reserveHeaderOnly(&p, 1, 2, 1);
    // vCPU 1 goes on writing.
    try testing.expect(p.emit(1, .unlink, "", 2));
    var seen: Seen = .{};
    var drains: usize = 0;
    while (drains < 2 * stall_drains_max) : (drains += 1) _ = reader.drain(&buf, .file, 4, seen.sink());
    // The stalled record was passed over, and vCPU 1's record read.
    try testing.expectEqual(@as(usize, 1), seen.len);
    try testing.expectEqual(@as(u32, 2), seen.records[0].pid);
    // vCPU 1 fills the ring until a newer record sits in the slot of the stalled record's first
    // piece, the reader reading everything before that record and not it.
    const target: u64 = @as(u64, stalled) + 1 + 32;
    var pid: u32 = 3;
    while ((p.head(1) & seq_mask) <= target) : (pid += 1) {
        while (reader.tail[1] < target and (p.head(1) & seq_mask) - reader.tail[1] > 0) {
            const t = reader.tail[1];
            _ = reader.drain(&buf, .file, 1, seen.sink());
            if (reader.tail[1] == t) break;
        }
        try testing.expect(p.emit(1, .unlink, "", pid));
    }
    try testing.expectEqual(target, reader.tail[1]);
    // vCPU 0 resumes, and writes its old first piece over the slot a newer record holds now.
    latePiece(&p, 1, stalled, 0);
    // vCPU 1 goes on; the reader must read its records again, the overwritten one a gap.
    const before = seen.len;
    var more: u32 = 0;
    while (more < 5) : (more += 1) {
        try testing.expect(p.emit(1, .unlink, "", 1000 + more));
        drains = 0;
        while (drains < 2 * stall_drains_max) : (drains += 1) _ = reader.drain(&buf, .file, 4, seen.sink());
    }
    var got_last = false;
    var gap: u64 = 0;
    for (seen.records[before..seen.len]) |rec| {
        gap += rec.passed_over_before;
        if (rec.pid == 1004) got_last = true;
    }
    try testing.expect(got_last);
    // The one record vCPU 0 wrote over, and nothing else, is counted as passed over.
    try testing.expectEqual(@as(u64, 1), gap);
}

test "a drain of budget one that passes a stalled record over inspects no other slot" {
    var buf: [data_off_min + 48 * 64]u8 align(8) = undefined;
    makeRegion(&buf, 16, 32);
    var p: Producer = .{ .region = &buf, .layout = try Layout.parse(&buf) };
    var reader = try Reader.init(&buf);
    _ = reserveHeaderOnly(&p, 1, 2, 1);
    try testing.expect(p.emit(1, .unlink, "", 2));
    var seen: Seen = .{};
    var drains: usize = 0;
    while (drains < 4 * stall_drains_max) : (drains += 1) {
        const evicted = reader.stats.evicted;
        const records = seen.len;
        _ = reader.drain(&buf, .file, 1, seen.sink());
        // One slot inspected: a drain passes the record over, or reads the next, not both.
        try testing.expect(reader.stats.evicted - evicted + (seen.len - records) <= 1);
    }
    try testing.expectEqual(@as(usize, 1), seen.len);
    // The whole reservation, the header and its two pieces, is the gap.
    try testing.expectEqual(@as(u64, 3), seen.records[0].passed_over_before);
}
