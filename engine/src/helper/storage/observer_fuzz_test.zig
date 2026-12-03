//! Fuzz targets of the observer's log following: a journal shorter than its inode, a log that
//! wraps round, and transactions larger than the cache. Each holds the observer to "no silence":
//! when it is fed what it cannot follow it says at least one gap, and once the guest writes
//! transactions it can follow again, their facts come and no cache slot is left held.

const std = @import("std");
const ext4 = @import("ext4.zig");
const image = @import("image.zig");
const observer = @import("observer.zig");
const Smith = std.testing.Smith;
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

const MemReader = struct {
    img: []const u8,
    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const self: *MemReader = @ptrCast(@alignCast(ctx));
        if (b >= self.img.len / bs) return error.Unreadable;
        out.* = self.img[@intCast(b * bs)..][0..bs].*;
    }
    fn reader(self: *MemReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

const Recorder = struct {
    events: std.ArrayList(observer.Event) = .empty,
    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.events.append(gpa, e) catch return;
    }
    fn sink(self: *Recorder) observer.Sink {
        return .{ .ctx = self, .emit = emit };
    }
    fn gaps(self: *const Recorder) usize {
        var n: usize = 0;
        for (self.events.items) |e| switch (e) {
            .gap => n += 1,
            .commit => {},
            .fact => {},
        };
        return n;
    }
    /// Whether a fact created inode `ino`.
    fn created(self: *const Recorder, ino: u64) bool {
        for (self.events.items) |e| switch (e) {
            .fact => |f| switch (f.fact.op) {
                .create => if (f.fact.file) |k| {
                    if (k.ino == ino) return true;
                },
                .write, .change, .unowned, .link, .unlink, .rename => {},
            },
            .gap => {},
            .commit => {},
        };
        return false;
    }
    fn check(self: *const Recorder) !void {
        for (self.events.items) |e| switch (e) {
            .fact => |f| try testing.expect(f.fact.range_count <= f.fact.ranges.len),
            .gap => {},
            .commit => {},
        };
    }
};

const Input = struct { data: []const u8, knob: u64 };

fn take(smith: *Smith, buf: []u8) Input {
    const n = smith.sliceWithHash(buf, 0x5311);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5312);
    return .{ .data = buf[0..n], .knob = std.mem.readInt(u64, &knob, .little) };
}

fn entry(list: *std.ArrayList([]const u8), data: []const u8, knob: u64) error{OutOfMemory}!void {
    const out = try gpa.alloc(u8, 4 + data.len + 4 + 8);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..][0..data.len], data);
    std.mem.writeInt(u32, out[4 + data.len ..][0..4], 8, .little);
    std.mem.writeInt(u64, out[8 + data.len ..][0..8], knob, .little);
    try list.append(gpa, out);
}

fn freeCorpus(list: *std.ArrayList([]const u8)) void {
    for (list.items) |e| gpa.free(e);
    list.deinit(gpa);
}

fn feed(obs: *observer.Observer, disk: []const u8, touched: *std.ArrayList(u64)) void {
    for (touched.items) |b| obs.written(b, disk[@intCast(b * bs)..][0..bs]);
    touched.clearRetainingCapacity();
}

/// The guest makes file `ino` in the root, its data at `data`.
fn makeFile(logical: []u8, ino: u32, data: u64) !void {
    image.writeInode(logical, ino, 0x81A4, 10, 1, data, 1, ino);
    image.setInodeUsed(logical, ino, true);
    image.setBlockUsed(logical, data, true);
    var name: [8]u8 = undefined;
    try image.addEntry(logical, image.root_block, ino, try std.fmt.bufPrint(&name, "f{d}", .{ino}), 1);
}

// --- A journal shorter than its inode.

fn fuzzShort(_: void, smith: *Smith) anyerror!void {
    var buf: [8 * bs]u8 = undefined;
    const in = take(smith, &buf);
    const disk = try gpa.alloc(u8, 40 * bs);
    defer gpa.free(disk);
    try image.format(disk, in.knob & 1 == 0);
    // Root inside says the journal is shorter than the inode holds.
    const maxlen: u32 = @intCast(2 + (in.knob >> 1) % (image.journal_blocks - 1));
    std.mem.writeInt(u32, disk[image.journal_block * bs + 0x10 ..][0..4], maxlen, .big);
    var mr: MemReader = .{ .img = disk };
    var rec: Recorder = .{};
    defer rec.events.deinit(gpa);
    var obs = try observer.Observer.init(gpa, mr.reader(), rec.sink(), 1, .{ .journal_blocks = 8, .shadows = 4, .dir_blocks = 4, .owners = 4 });
    defer obs.deinit();
    // Every block of the inode, past the journal's length or not, takes what the input holds.
    var k = in.knob;
    var at: usize = 0;
    while (at + bs <= in.data.len) : (at += bs) {
        obs.written(image.journal_block + (k >> 8) % image.journal_blocks, in.data[at..][0..bs]);
        k = k *% 0x9E37_79B9_7F4A_7C15 +% 1;
    }
    try rec.check();
    try testing.expect(obs.jfree.items.len <= 8);
}

test "fuzz a journal shorter than its inode" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var blocks: [4 * bs]u8 = @splat(0);
    std.mem.writeInt(u32, blocks[0..4], 0xC03B_3998, .big);
    std.mem.writeInt(u32, blocks[4..8], 1, .big);
    std.mem.writeInt(u32, blocks[8..12], 1, .big);
    try entry(&corpus, &blocks, 0x0E00);
    try entry(&corpus, &blocks, 0x0F05);
    try testing.fuzz({}, fuzzShort, .{ .corpus = corpus.items });
}

// --- A log that wraps round, with what root writes into it.

fn fuzzWrap(_: void, smith: *Smith) anyerror!void {
    var buf: [6 * bs]u8 = undefined;
    const in = take(smith, &buf);
    const disk = try gpa.alloc(u8, 64 * bs);
    defer gpa.free(disk);
    try image.format(disk, in.knob & 1 == 0);
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    var mr: MemReader = .{ .img = disk };
    var rec: Recorder = .{};
    defer rec.events.deinit(gpa);
    var obs = try observer.Observer.init(gpa, mr.reader(), rec.sink(), 1, .{ .journal_blocks = 16, .shadows = 16, .dir_blocks = 8, .owners = 8 });
    defer obs.deinit();
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    var k = in.knob;
    var at: usize = 0;
    // Files made one transaction each, checkpointed, so the log wraps round its 15 blocks;
    // between them the input lands on a journal block the knob picks.
    for (0..8) |i| {
        const ino: u32 = @intCast(11 + i);
        // No silence, transaction by transaction: each file made is said, or a gap is while its
        // transaction is written. A gap of an earlier one never stands for a later one.
        const gaps_before = rec.gaps();
        try makeFile(logical, ino, 30 + i);
        try j.commit(logical, disk, &.{ image.inodeBlock(ino), image.root_block }, &touched, gpa);
        feed(&obs, disk, &touched);
        if (at + bs <= in.data.len and k & 1 == 0) {
            obs.written(image.journal_block + 1 + (k >> 4) % (image.journal_blocks - 1), in.data[at..][0..bs]);
            at += bs;
        }
        k = k *% 0x9E37_79B9_7F4A_7C15 +% 1;
        try j.checkpoint(logical, disk, &.{ image.inodeBlock(ino), image.root_block }, &touched, gpa);
        feed(&obs, disk, &touched);
        try testing.expect(rec.created(ino) or rec.gaps() > gaps_before);
    }
    try rec.check();
    // The next transactions, written whole, are followed whatever came before: each said, or a
    // gap while it is written.
    for (0..2) |i| {
        const ino: u32 = @intCast(19 + i);
        const gaps_before = rec.gaps();
        try makeFile(logical, ino, 38 + i);
        try j.commit(logical, disk, &.{ image.inodeBlock(ino), image.root_block }, &touched, gpa);
        feed(&obs, disk, &touched);
        try j.checkpoint(logical, disk, &.{ image.inodeBlock(ino), image.root_block }, &touched, gpa);
        feed(&obs, disk, &touched);
        try testing.expect(rec.created(ino) or rec.gaps() > gaps_before);
    }
}

test "fuzz a log that wraps round" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var blocks: [3 * bs]u8 = @splat(0x33);
    try entry(&corpus, &blocks, 0);
    try entry(&corpus, &blocks, 0x10);
    // A descriptor of a later sequence, then a commit of it.
    std.mem.writeInt(u32, blocks[0..4], 0xC03B_3998, .big);
    std.mem.writeInt(u32, blocks[4..8], 1, .big);
    std.mem.writeInt(u32, blocks[8..12], 9, .big);
    std.mem.writeInt(u32, blocks[bs..][0..4], 0xC03B_3998, .big);
    std.mem.writeInt(u32, blocks[bs + 4 ..][0..4], 2, .big);
    std.mem.writeInt(u32, blocks[bs + 8 ..][0..4], 9, .big);
    try entry(&corpus, &blocks, 0x22);
    try testing.fuzz({}, fuzzWrap, .{ .corpus = corpus.items });
}

// --- Transactions larger than the cache.

fn fuzzLarge(_: void, smith: *Smith) anyerror!void {
    var buf: [16]u8 = undefined;
    const in = take(smith, &buf);
    const base = 64;
    const jlen = 400;
    const disk = try gpa.alloc(u8, (base + jlen + 400) * bs);
    defer gpa.free(disk);
    try image.format(disk, in.knob & 1 == 0);
    try image.placeJournal(disk, in.knob & 1 == 0, base, jlen, jlen);
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    var mr: MemReader = .{ .img = disk };
    var rec: Recorder = .{};
    defer rec.events.deinit(gpa);
    const cache: u32 = @intCast(8 + (in.knob >> 1) % 64);
    var obs = try observer.Observer.init(gpa, mr.reader(), rec.sink(), 1, .{ .journal_blocks = cache, .shadows = 512 });
    defer obs.deinit();
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var jl: image.Log = .{ .base = base };
    var many: [300]u64 = undefined;
    for (&many, 0..) |*b, i| b.* = base + jlen + i;
    // Each byte of the input is a transaction: its size, large or small, then a file made.
    var ino: u32 = 11;
    for (in.data) |byte| {
        const n = 1 + @as(usize, byte) % many.len;
        jl.commit(logical, disk, many[0..n], &touched, gpa) catch |err| switch (err) {
            error.JournalFull => {
                try jl.checkpoint(logical, disk, &.{}, &touched, gpa);
                feed(&obs, disk, &touched);
                continue;
            },
            else => return err,
        };
        feed(&obs, disk, &touched);
        try jl.checkpoint(logical, disk, many[0..n], &touched, gpa);
        feed(&obs, disk, &touched);
        if (ino == 60) break;
        try makeFile(logical, ino, base + jlen + 300 + ino);
        try jl.commit(logical, disk, &.{ image.inodeBlock(ino), image.root_block, image.bbitmap_block }, &touched, gpa);
        feed(&obs, disk, &touched);
        try jl.checkpoint(logical, disk, &.{ image.inodeBlock(ino), image.root_block, image.bbitmap_block }, &touched, gpa);
        feed(&obs, disk, &touched);
        // A transaction past the cache is a gap, and the file made after it is said.
        if (n + 2 > cache) try testing.expect(rec.gaps() > 0);
        try testing.expect(rec.created(ino));
        ino += 1;
    }
    try rec.check();
    // Nothing is left held once every transaction is read or given up.
    try testing.expectEqual(@as(usize, cache), obs.jfree.items.len);
}

test "fuzz transactions larger than the cache" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try entry(&corpus, &.{ 0, 200, 3, 250, 250, 1 }, 0);
    try entry(&corpus, &.{ 100, 7, 99 }, 0x41);
    try testing.fuzz({}, fuzzLarge, .{ .corpus = corpus.items });
}
