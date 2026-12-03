//! The files of a computer's folder and how a checkpoint is read from them.
//!
//! - `disk.raw`: the live disk.
//! - `ckpt-ID.data` and `ckpt-ID.idx`: the delta opened at checkpoint ID's moment. It holds the
//!   bytes each block had at that moment, copied before the first write to it after the moment.
//! - `base-ID.raw`: the live disk as it was when a restore replaced it, ID being the restore's
//!   save. The deltas up to ID were taken over that disk: a restore starts a new segment.
//! - `restore.tmp` and `restore.marker`: a restore under way (`restore.zig`).
//! - `fork-ID.tmp` and `fork-ID.raw`: a fork's disk being made, and made (`fork.zig`).
//!
//! Checkpoint k reads as its segment's disk (the base that ends the segment, or `disk.raw` for the
//! last) with every delta of the segment from k on laid over it, the oldest winning for each block.
//! A delta that holds no copy may be gone: no block changed in its time.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const crc = @import("crc.zig");

const StorageIo = io_mod.StorageIo;
const Error = io_mod.Error;
const block_size = index.block_size;

pub const disk_name = "disk.raw";
pub const restore_tmp = "restore.tmp";
pub const restore_marker = "restore.marker";

/// The most deltas a folder holds.
pub const deltas_max = 256;
/// The most bases a folder holds: one per restore whose save is kept.
pub const bases_max = 128;
/// The most forks, made or being made, a folder holds.
pub const forks_max = 128;

comptime {
    // Every file a folder within these bounds holds fits in one listing of it.
    if (2 * deltas_max + bases_max + 2 * forks_max + 3 > io_mod.names_max) @compileError("a folder's listing is too small for its bounds");
}
/// The largest disk, in blocks: 64 GiB.
pub const disk_blocks_max = 1 << 24;
/// Entries one index may hold for each block of the disk: a block copied again after a failed
/// batch, or a merge, adds one.
pub const entries_per_block_max = 8;

pub const ChainError = Error || error{
    /// The folder holds more deltas or bases than a chain keeps.
    TooMany,
    /// An index is longer than any history of the disk could make it.
    Damaged,
    OutOfMemory,
};

pub fn Fmt(comptime fmt: []const u8) type {
    return struct {
        pub fn name(buf: *[io_mod.name_max]u8, id: u64) []const u8 {
            return std.fmt.bufPrint(buf, fmt, .{id}) catch |err| switch (err) {
                error.NoSpaceLeft => buf[0..0],
            };
        }
    };
}

pub const data_name = Fmt("ckpt-{d:0>12}.data").name;
pub const idx_name = Fmt("ckpt-{d:0>12}.idx").name;
pub const base_name = Fmt("base-{d:0>12}.raw").name;
pub const fork_tmp = Fmt("fork-{d:0>12}.tmp").name;
pub const fork_raw = Fmt("fork-{d:0>12}.raw").name;

/// The number in `name` between `prefix` and `suffix`, or null when it is not such a name.
pub fn idOf(name: []const u8, prefix: []const u8, suffix: []const u8) ?u64 {
    if (name.len != prefix.len + 12 + suffix.len) return null;
    if (!std.mem.startsWith(u8, name, prefix) or !std.mem.endsWith(u8, name, suffix)) return null;
    const digits = name[prefix.len .. prefix.len + 12];
    for (digits) |d| if (d < '0' or d > '9') return null;
    return std.fmt.parseInt(u64, digits, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

/// The deltas and bases of a folder, each list ascending.
pub const Chain = struct {
    deltas: [deltas_max]u64 = undefined,
    delta_count: usize = 0,
    bases: [deltas_max]u64 = undefined,
    base_count: usize = 0,

    pub fn deltaIds(self: *const Chain) []const u64 {
        return self.deltas[0..self.delta_count];
    }

    pub fn baseIds(self: *const Chain) []const u64 {
        return self.bases[0..self.base_count];
    }

    /// Reads the folder. A delta is listed when its index is there: data with no index holds no
    /// entry, and the store removes it.
    pub fn load(s: StorageIo) ChainError!Chain {
        var names: io_mod.Names = .{};
        try s.list(&names);
        var chain: Chain = .{};
        for (names.slice()) |*n| {
            if (idOf(n.slice(), "ckpt-", ".idx")) |id| {
                if (chain.delta_count == deltas_max) return error.TooMany;
                chain.deltas[chain.delta_count] = id;
                chain.delta_count += 1;
            } else if (idOf(n.slice(), "base-", ".raw")) |id| {
                if (chain.base_count == bases_max) return error.TooMany;
                chain.bases[chain.base_count] = id;
                chain.base_count += 1;
            }
        }
        std.mem.sort(u64, chain.deltas[0..chain.delta_count], {}, std.sort.asc(u64));
        std.mem.sort(u64, chain.bases[0..chain.base_count], {}, std.sort.asc(u64));
        return chain;
    }

    pub fn newestDelta(self: *const Chain) ?u64 {
        if (self.delta_count == 0) return null;
        return self.deltas[self.delta_count - 1];
    }

    pub fn newestBase(self: *const Chain) ?u64 {
        if (self.base_count == 0) return null;
        return self.bases[self.base_count - 1];
    }

    /// Where checkpoint `id` is read from: its segment's disk and the deltas laid over it.
    pub const Source = struct {
        /// The base that ends the segment, or null for `disk.raw`.
        base: ?u64,
        deltas: []const u64,
    };

    pub fn sourceOf(self: *const Chain, id: u64) Source {
        var base: ?u64 = null;
        for (self.baseIds()) |b| {
            if (b >= id) {
                base = b;
                break;
            }
        }
        var first: usize = self.delta_count;
        var last: usize = self.delta_count;
        for (self.deltaIds(), 0..) |d, i| {
            if (d >= id and first == self.delta_count) first = i;
            if (base) |b| {
                if (d > b) {
                    last = i;
                    break;
                }
            }
        }
        if (first > last) first = last;
        return .{ .base = base, .deltas = self.deltas[first..last] };
    }
};

/// Where a checkpoint's blocks go: a file or a buffer.
pub const Sink = union(enum) {
    file: io_mod.Handle,
    buffer: []u8,
    /// Nowhere: the blocks that read whole are only marked in `done`.
    none,
    /// Appended to another delta, data then entry (`thin.zig`).
    append: *Append,

    fn put(self: Sink, s: StorageIo, block: u64, bytes: []const u8) Error!void {
        switch (self) {
            .file => |h| try s.pwrite(h, bytes, block * block_size),
            .buffer => |buf| {
                const at = block * block_size;
                if (at >= buf.len) return error.Failed;
                const n = @min(bytes.len, buf.len - at);
                @memcpy(buf[@intCast(at)..][0..n], bytes[0..n]);
            },
            .none => {},
            .append => |a| try a.put(s, block, bytes),
        }
    }
};

/// The end of a delta that blocks are appended to.
pub const Append = struct {
    data: io_mod.Handle,
    idx: io_mod.Handle,
    data_off: u64,
    idx_off: u64,
    batch: u32,

    fn put(self: *Append, s: StorageIo, block: u64, bytes: []const u8) Error!void {
        const off = if (index.isZero(bytes)) index.zero else blk: {
            try s.pwrite(self.data, bytes, self.data_off);
            self.data_off += block_size;
            break :blk self.data_off - block_size;
        };
        const e: index.Entry = .{ .batch = self.batch, .block = block, .off = off, .data_crc = crc.of(bytes) };
        try s.pwrite(self.idx, &e.encode(), self.idx_off);
        self.idx_off += index.entry_size;
    }
};

/// Lays the deltas over the sink, the oldest winning for each block, and only entries that
/// read whole. `done` holds a bit per block of the disk and is cleared first. Returns the blocks
/// written.
pub fn apply(
    s: StorageIo,
    deltas: []const u64,
    disk_blocks: u64,
    done: *std.DynamicBitSetUnmanaged,
    sink: Sink,
    trust: bool,
) ChainError!u64 {
    if (disk_blocks > disk_blocks_max or done.bit_length < disk_blocks) return error.Damaged;
    done.unsetAll();
    var written: u64 = 0;
    for (deltas) |id| {
        var nb: [io_mod.name_max]u8 = undefined;
        const idx = s.open(idx_name(&nb, id)) catch |err| switch (err) {
            error.NotFound => continue,
            error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
        };
        defer s.close(idx);
        const data = s.open(data_name(&nb, id)) catch |err| switch (err) {
            // An index without its data names nothing that can be read.
            error.NotFound => continue,
            error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
        };
        defer s.close(data);
        written += try applyOne(s, idx, data, disk_blocks, done, sink, trust, null);
    }
    return written;
}

pub fn applyOne(
    s: StorageIo,
    idx: io_mod.Handle,
    data: io_mod.Handle,
    disk_blocks: u64,
    done: *std.DynamicBitSetUnmanaged,
    sink: Sink,
    trust: bool,
    /// Entries of this batch count as absent: a merge's own appends, which a merge run again
    /// writes once more.
    skip_batch: ?u32,
) ChainError!u64 {
    const idx_len = try s.size(idx);
    const data_len = try s.size(data);
    const count = idx_len / index.entry_size;
    if (count > disk_blocks * entries_per_block_max + 64) return error.Damaged;
    var written: u64 = 0;
    var chunk: [index.entry_size * 128]u8 = undefined;
    var block: [block_size]u8 = undefined;
    var at: u64 = 0;
    while (at < count) {
        const n: usize = @intCast(@min(128, count - at));
        try s.preadExact(idx, chunk[0 .. n * index.entry_size], at * index.entry_size);
        for (0..n) |i| {
            const raw = chunk[i * index.entry_size ..][0..index.entry_size];
            const e = index.Entry.decode(raw, trust) orelse continue;
            if (skip_batch) |sb| {
                if (e.batch == sb) continue;
            }
            if (e.block >= disk_blocks) continue;
            if (done.isSet(@intCast(e.block))) continue;
            if (e.off == index.zero) {
                @memset(&block, 0);
                if (!trust and e.data_crc != index.zero_crc) continue;
            } else {
                if (!e.offsetFits(data_len)) {
                    if (!trust) continue;
                    @memset(&block, 0);
                } else {
                    try s.preadExact(data, &block, e.off);
                }
                if (!trust and crc.of(&block) != e.data_crc) continue;
            }
            try sink.put(s, e.block, &block);
            done.set(@intCast(e.block));
            written += 1;
        }
        at += n;
    }
    return written;
}

/// The checkpoint's whole image, into a caller-supplied buffer and bitset (`image.len ==
/// disk_blocks * block_size`, `done.bit_length >= disk_blocks`).
pub fn readImageInto(
    s: StorageIo,
    id: u64,
    disk_blocks: u64,
    image: []u8,
    done: *std.DynamicBitSetUnmanaged,
    trust: bool,
) ChainError!void {
    if (disk_blocks > disk_blocks_max or image.len != disk_blocks * block_size or done.bit_length < disk_blocks) return error.Damaged;
    const chain = try Chain.load(s);
    const src = chain.sourceOf(id);
    var nb: [io_mod.name_max]u8 = undefined;
    const name = if (src.base) |b| base_name(&nb, b) else disk_name;
    const h = try s.open(name);
    defer s.close(h);
    @memset(image, 0);
    _ = try s.pread(h, image, 0);
    _ = try apply(s, src.deltas, disk_blocks, done, .{ .buffer = image }, trust);
}

/// The checkpoint's whole image, in memory: for the simulator and the tests, whose disks are
/// small.
pub fn readImage(gpa: std.mem.Allocator, s: StorageIo, id: u64, disk_blocks: u64, trust: bool) ChainError![]u8 {
    if (disk_blocks > disk_blocks_max) return error.Damaged;
    const len: usize = @intCast(disk_blocks * block_size);
    const image = try gpa.alloc(u8, len);
    errdefer gpa.free(image);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(gpa, @intCast(disk_blocks));
    defer done.deinit(gpa);
    try readImageInto(s, id, disk_blocks, image, &done, trust);
    return image;
}

test "names and ids" {
    var nb: [io_mod.name_max]u8 = undefined;
    try std.testing.expectEqualStrings("ckpt-000000000042.idx", idx_name(&nb, 42));
    try std.testing.expectEqual(@as(?u64, 42), idOf("ckpt-000000000042.idx", "ckpt-", ".idx"));
    try std.testing.expectEqual(@as(?u64, null), idOf("ckpt-00000000004x.idx", "ckpt-", ".idx"));
    try std.testing.expectEqual(@as(?u64, null), idOf("ckpt-42.idx", "ckpt-", ".idx"));
}

test "a checkpoint reads from its segment" {
    var c: Chain = .{};
    for ([_]u64{ 1, 2, 3, 5, 6 }) |d| {
        c.deltas[c.delta_count] = d;
        c.delta_count += 1;
    }
    c.bases[0] = 3;
    c.base_count = 1;
    const a = c.sourceOf(2);
    try std.testing.expectEqual(@as(?u64, 3), a.base);
    try std.testing.expectEqualSlices(u64, &.{ 2, 3 }, a.deltas);
    const b = c.sourceOf(5);
    try std.testing.expectEqual(@as(?u64, null), b.base);
    try std.testing.expectEqualSlices(u64, &.{ 5, 6 }, b.deltas);
    const d = c.sourceOf(4);
    try std.testing.expectEqualSlices(u64, &.{ 5, 6 }, d.deltas);
}
