//! Every reader of guest bytes in the storage, as a fuzz target (`fuzz-untrusted-parsers`): the
//! journal's superblock and transactions, ext4's superblock, descriptors, inodes, extent trees and
//! directory blocks, a delta's index read back, and the observer fed any write anywhere. A target
//! takes any bytes without a crash, a hang or a broken bound. `zig build test` runs each on its
//! corpus; `zig build test-storage --fuzz` fuzzes them where the system supports it.
//!
//! The hook's rule that a guest change lands only after the copies it needs are on the drive must
//! hold on every path, so it has a model-based test: random writes, write-zeroes and discards of
//! up to 16 blocks, repeated blocks, moments and batch flushes, checked against a reference model
//! after every step (`DiscardSafe`, `BatchWait`, `HFenceAny`).
//!
//! An input is two slices: the bytes under test, and eight bytes that pick the variant.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const chain = @import("chain.zig");
const delta = @import("delta.zig");
const ext4 = @import("ext4.zig");
const jbd2 = @import("jbd2.zig");
const image = @import("image.zig");
const observer = @import("observer.zig");
const Smith = std.testing.Smith;
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

/// Reads blocks of an image in memory.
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

/// Keeps every event the observer says.
const Recorder = struct {
    events: std.ArrayList(observer.Event) = .empty,
    gpa: std.mem.Allocator,
    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.events.append(self.gpa, e) catch return;
    }
    fn sink(self: *Recorder) observer.Sink {
        return .{ .ctx = self, .emit = emit };
    }
};

const Input = struct { data: []const u8, knob: u64 };

fn take(smith: *Smith, buf: []u8) Input {
    const n = smith.sliceWithHash(buf, 0x5301);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5302);
    return .{ .data = buf[0..n], .knob = std.mem.readInt(u64, &knob, .little) };
}

/// A corpus entry as `take` reads it.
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

/// A small formatted disk, with a committed transaction in its journal.
fn seedDisk(csum: bool) ![]u8 {
    const disk = try gpa.alloc(u8, 40 * bs);
    try image.format(disk, csum);
    const logical = try gpa.dupe(u8, disk);
    defer gpa.free(logical);
    image.writeInode(logical, 11, 0x81A4, 10, 1, 30, 1, 5);
    image.setBlockUsed(logical, 30, true);
    try image.addEntry(logical, image.root_block, 11, "a", 1);
    var touched: std.ArrayList(u64) = .empty;
    defer touched.deinit(gpa);
    var j: image.Journal = .{};
    try j.commit(logical, disk, &.{ image.inodeBlock(11), image.root_block, image.bbitmap_block }, &touched, gpa);
    return disk;
}

// --- The journal.

const JournalSrc = struct {
    blocks: []const u8,
    fn get(ctx: *anyopaque, pos: u32) ?*const jbd2.Block {
        const self: *JournalSrc = @ptrCast(@alignCast(ctx));
        const at = @as(usize, pos) * bs;
        if (at + bs > self.blocks.len) return null;
        return self.blocks[at..][0..bs];
    }
};

fn fuzzJournal(_: void, smith: *Smith) anyerror!void {
    var buf: [24 * bs]u8 = undefined;
    const in = take(smith, &buf);
    // The input is the journal from its superblock; the knob, where the transaction starts.
    if (in.data.len < bs) return;
    const sup = jbd2.Super.parse(in.data[0..bs]) orelse return;
    var src: JournalSrc = .{ .blocks = in.data };
    const t = try gpa.create(jbd2.Txn);
    defer gpa.destroy(t);
    const start: u32 = @intCast(in.knob % sup.maxlen);
    const r = jbd2.parseTxn(&sup, .{ .ctx = &src, .get = JournalSrc.get }, start, sup.sequence, t);
    switch (r) {
        .done => {
            try testing.expect(t.tag_count <= jbd2.tags_max and t.revoke_count <= jbd2.revokes_max);
            try testing.expect(t.blocks_read <= sup.maxlen);
            for (t.tagSlice()) |tag| try testing.expect(tag.pos < sup.maxlen);
        },
        .missing, .not_here, .bad => {},
    }
}

test "fuzz the journal's reader" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for ([_]bool{ true, false }) |csum| {
        const disk = try seedDisk(csum);
        defer gpa.free(disk);
        const journal = disk[image.journal_block * bs ..][0 .. image.journal_blocks * bs];
        try entry(&corpus, journal, 1);
        var torn = try gpa.dupe(u8, journal);
        defer gpa.free(torn);
        torn[2 * bs + 77] ^= 0x10;
        try entry(&corpus, torn, 1);
        // A descriptor whose tags never end, and a revoke count past its block.
        var forged = try gpa.dupe(u8, journal);
        defer gpa.free(forged);
        @memset(forged[bs + 12 .. 2 * bs - 4], 0);
        try entry(&corpus, forged, 1);
    }
    try testing.fuzz({}, fuzzJournal, .{ .corpus = corpus.items });
}

// --- ext4.

fn fuzzExt4(_: void, smith: *Smith) anyerror!void {
    var buf: [16 * bs]u8 = undefined;
    const in = take(smith, &buf);
    const blocks = in.data.len / bs;
    if (blocks < 2) return;
    var mr: MemReader = .{ .img = in.data[0 .. blocks * bs] };
    var geo = ext4.Geo.parse(gpa, in.data[1024..2048], mr.reader()) catch return;
    defer geo.deinit(gpa);
    try testing.expect(geo.ngroups <= ext4.groups_max);
    for (geo.groups) |g| try testing.expect(geo.within(g.itable, geo.itable_blocks));
    const ino: u32 = @intCast(1 + in.knob % geo.inodes_count);
    const loc = try geo.inodeLoc(ino);
    var b: ext4.Block = undefined;
    mr.reader().get(loc.block, &b) catch return;
    const node = try ext4.Inode.parse(b[loc.off..][0..geo.inode_size]);
    var exts: [32]ext4.Extent = undefined;
    var tree: [32]u64 = undefined;
    const got = ext4.extents(&geo, &node, mr.reader(), &exts, &tree) catch return;
    for (exts[0..got.extents]) |e| try testing.expect(geo.within(e.pblk, e.len));
    var it: ext4.Dirents = .{ .block = in.data[bs * (in.knob % blocks) ..][0..bs] };
    for (0..bs / 8 + 1) |_| {
        const e = it.next() catch return orelse return;
        try testing.expect(e.name.len > 0 and std.mem.indexOfScalar(u8, e.name, '/') == null);
    }
}

test "fuzz ext4's readers" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    const disk = try seedDisk(true);
    defer gpa.free(disk);
    try entry(&corpus, disk[0 .. 16 * bs], 2);
    try entry(&corpus, disk[0 .. 16 * bs], 11);
    var forged = try gpa.dupe(u8, disk[0 .. 16 * bs]);
    defer gpa.free(forged);
    // An extent tree of depth 5 whose child is itself.
    const at = image.itable_block * bs + 10 * image.inode_size + 40;
    std.mem.writeInt(u16, forged[at + 6 ..][0..2], 5, .little);
    try entry(&corpus, forged, 11);
    try testing.fuzz({}, fuzzExt4, .{ .corpus = corpus.items });
}

// --- A delta's index.

fn fuzzIndex(_: void, smith: *Smith) anyerror!void {
    var buf: [8 * bs]u8 = undefined;
    const in = take(smith, &buf);
    var sim = io_mod.SimStorageIo.init(gpa, in.knob);
    defer sim.deinit();
    const s = sim.storage();
    const cut = @min(in.data.len, @as(usize, @intCast(in.knob % (in.data.len + 1))));
    var nb: [io_mod.name_max]u8 = undefined;
    try sim.writeDurable(chain.idx_name(&nb, 1), in.data[0..cut]);
    try sim.writeDurable(chain.data_name(&nb, 1), in.data[cut..]);
    const blocks = 8;
    var out: [blocks * bs]u8 = @splat(0xEE);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(gpa, blocks);
    defer done.deinit(gpa);
    const n = try chain.apply(s, &.{1}, blocks, &done, .{ .buffer = &out }, false);
    try testing.expect(n <= blocks);
    try testing.expectEqual(n, done.count());
}

test "fuzz a delta's index read back" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var data: [index.entry_size * 2 + bs]u8 = @splat(0);
    var block: [bs]u8 = @splat(0x42);
    const e: index.Entry = .{ .batch = 1, .block = 3, .off = 0, .data_crc = @import("crc.zig").of(&block) };
    data[0..index.entry_size].* = e.encode();
    @memcpy(data[index.entry_size * 2 ..], &block);
    try entry(&corpus, &data, index.entry_size * 2);
    try entry(&corpus, &data, index.entry_size + 7);
    try testing.fuzz({}, fuzzIndex, .{ .corpus = corpus.items });
}

// --- The observer.

fn fuzzObserver(_: void, smith: *Smith) anyerror!void {
    var buf: [6 * bs]u8 = undefined;
    const in = take(smith, &buf);
    const disk = try seedDisk(in.knob & 1 == 0);
    defer gpa.free(disk);
    const boot = try gpa.dupe(u8, disk);
    defer gpa.free(boot);
    var mr: MemReader = .{ .img = boot };
    var rec: Recorder = .{ .gpa = gpa };
    defer rec.events.deinit(gpa);
    var obs = try observer.Observer.init(gpa, mr.reader(), rec.sink(), 1, .{ .journal_blocks = 8, .shadows = 4, .dir_blocks = 4, .owners = 4 });
    defer obs.deinit();
    // Each 4 KiB of the input lands on a block the knob picks, journal blocks most often.
    var k = in.knob;
    var at: usize = 0;
    while (at + bs <= in.data.len) : (at += bs) {
        const b = if (k & 3 != 0) image.journal_block + 1 + (k >> 2) % (image.journal_blocks - 1) else (k >> 2) % 40;
        obs.written(b, in.data[at..][0..bs]);
        k = k *% 0x9E37_79B9_7F4A_7C15 +% 1;
    }
    // The real transaction, after whatever came before it.
    for (0..image.journal_blocks) |p| obs.written(image.journal_block + p, disk[(image.journal_block + p) * bs ..][0..bs]);
    for (rec.events.items) |e| switch (e) {
        .fact => |f| try testing.expect(f.fact.range_count <= f.fact.ranges.len),
        .gap => {},
        .commit => {},
    };
}

test "fuzz the observer" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    const disk = try seedDisk(true);
    defer gpa.free(disk);
    try entry(&corpus, disk[image.journal_block * bs ..][0 .. 4 * bs], 0x5);
    try entry(&corpus, disk[0 .. 4 * bs], 0);
    try testing.fuzz({}, fuzzObserver, .{ .corpus = corpus.items });
}

// --- The hook, against a model.

fn runDeltaModelSeed(alloc: std.mem.Allocator, seed: usize) !void {
    const blocks = 40;
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var sim = io_mod.SimStorageIo.init(alloc, seed);
    defer sim.deinit();
    try delta.testDisk(&sim, blocks);
    var store = try delta.Store.init(alloc, sim.storage(), .{}, .{});
    defer store.deinit();
    // The model: the disk the guest sees, and each taken checkpoint's image.
    var model: [blocks * bs]u8 = undefined;
    @memcpy(&model, sim.contents(chain.disk_name) orelse return error.TestUnexpectedResult);
    var got: [blocks * bs]u8 = undefined;
    var done = try std.DynamicBitSetUnmanaged.initEmpty(alloc, blocks);
    defer done.deinit(alloc);
    var taken: std.ArrayList(struct { id: u64, img: []u8 }) = .empty;
    defer {
        for (taken.items) |t| alloc.free(t.img);
        taken.deinit(alloc);
    }
    var pending: ?struct { id: u64, img: []u8 } = null;
    defer if (pending) |p| alloc.free(p.img);
    const Req = struct { id: u64, off: u64, len: u64, bytes: []u8 };
    var inflight: std.ArrayList(Req) = .empty;
    defer {
        for (inflight.items) |q| alloc.free(q.bytes);
        inflight.deinit(alloc);
    }
    var next_req: u64 = 1;
    var next_id: u64 = 1;
    for (0..200) |_| {
        switch (r.uintLessThan(u8, 6)) {
            0, 1 => if (inflight.items.len < 2) {
                // A change of 1 to 16 blocks, often over blocks changed just before.
                const len_blocks = 1 + r.uintLessThan(u64, 16);
                const first = if (r.boolean()) r.uintLessThan(u64, 4) else r.uintLessThan(u64, blocks - len_blocks);
                const kind = r.enumValue(delta.Kind);
                const bytes = try alloc.alloc(u8, len_blocks * bs);
                switch (kind) {
                    .write => r.bytes(bytes),
                    .write_zeroes, .discard => @memset(bytes, 0),
                }
                _ = try store.submit(next_req, kind, first * bs, len_blocks * bs);
                try inflight.append(alloc, .{ .id = next_req, .off = first * bs, .len = len_blocks * bs, .bytes = bytes });
                next_req += 1;
            },
            2 => try store.flushBatch(),
            3 => {
                var i: usize = 0;
                while (i < inflight.items.len) {
                    const q = inflight.items[i];
                    switch (try store.state(q.id)) {
                        .waiting, .failed => i += 1,
                        .released => {
                            // Released: every block it changes has its copy on the drive.
                            if (store.open) |o| {
                                for (q.off / bs..(q.off + q.len) / bs) |b| {
                                    try testing.expect(o.copied.isSet(b) and !o.unflushed.isSet(b));
                                }
                            }
                            try store.land(q.id, q.bytes);
                            @memcpy(model[q.off..][0..q.len], q.bytes);
                            alloc.free(q.bytes);
                            _ = inflight.orderedRemove(i);
                        },
                    }
                }
            },
            4 => if (pending == null) {
                try store.moment(next_id);
                pending = .{ .id = next_id, .img = try alloc.dupe(u8, &model) };
                next_id += 1;
            },
            else => {
                const ids = try store.flushDisk();
                if (pending) |p| {
                    try testing.expectEqual(@as(usize, 1), ids.len);
                    try taken.append(alloc, .{ .id = p.id, .img = p.img });
                    pending = null;
                }
            },
        }
        for (taken.items) |t| {
            try chain.readImageInto(sim.storage(), t.id, blocks, &got, &done, false);
            try testing.expectEqualSlices(u8, t.img, &got);
        }
    }
}

test "every change lands only after its copies, across batches, discards and moments" {
    const seeds_end: usize = 120;
    const workers_max: usize = 8;
    const cpus = std.Thread.getCpuCount() catch 1;
    const n_workers = @min(workers_max, @max(@as(usize, 1), cpus));
    var next_seed: std.atomic.Value(usize) = .init(1);
    var failed: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        err: ?anyerror = null,
        fn run(self: *@This(), next: *std.atomic.Value(usize), fail_flag: *std.atomic.Value(bool)) void {
            var dbg: std.heap.DebugAllocator(.{}) = .init;
            defer {
                if (dbg.deinit() == .leak and self.err == null) {
                    self.err = error.MemoryLeak;
                    fail_flag.store(true, .release);
                }
            }
            const alloc = dbg.allocator();
            while (!fail_flag.load(.acquire)) {
                const seed = next.fetchAdd(1, .monotonic);
                if (seed >= seeds_end) return;
                runDeltaModelSeed(alloc, seed) catch |err| {
                    self.err = err;
                    fail_flag.store(true, .release);
                    return;
                };
            }
        }
    };
    var states: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], &next_seed, &failed }) catch null;
    }
    states[0].run(&next_seed, &failed);
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }
    for (states[0..n_workers]) |s| {
        if (s.err) |err| return err;
    }
}
