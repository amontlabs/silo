//! The write hook over the delta store and the journal's observer, called as libkrun's disk
//! worker calls it: `before` each change, then `written` with the bytes of a captured write once
//! they landed, which the test lands itself where libkrun would, then `done` (patch 0024).

const std = @import("std");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const bh = @import("block_hook.zig");

const krun = daemon.krun;
const delta = storage.delta;
const sio = storage.io;
const chain = storage.chain;
const image = storage.image;
const ext4 = storage.ext4;
const observer = storage.observer;
const testing = std.testing;
const gpa = testing.allocator;
const bs = ext4.block_size;

/// A folder whose `disk.raw` holds `blocks` blocks, block `b` filled with the byte `b % 251 + 1`.
fn makeDisk(sim: *sio.SimStorageIo, blocks: u64) !void {
    const s = sim.storage();
    const h = try s.create(chain.disk_name, true);
    defer s.close(h);
    var block: [bs]u8 = undefined;
    for (0..blocks) |b| {
        @memset(&block, @intCast(b % 251 + 1));
        try s.pwrite(h, &block, b * bs);
    }
    try s.fullsync(h);
    try s.syncDir();
}

/// A store over a folder of its own, and a hook over it.
const Rig = struct {
    sim: sio.SimStorageIo,
    store: storage.Store,
    hook: bh.Hook,
    bh_: krun.BlockHook,
    store_live: bool,

    fn init(r: *Rig, blocks: u64, moment: bool) !void {
        r.sim = sio.SimStorageIo.init(gpa, 1);
        errdefer r.sim.deinit();
        try makeDisk(&r.sim, blocks);
        r.store = try storage.Store.init(gpa, r.sim.storage(), .{}, .{});
        r.store_live = true;
        errdefer r.store.deinit();
        r.hook = .{ .store = &r.store };
        r.bh_ = r.hook.blockHook();
        if (moment) {
            try r.hook.takeMoment(1);
            var out: [delta.moments_max]u64 = undefined;
            try testing.expectEqualSlices(u64, &.{1}, try r.hook.flushDisk(&out));
        }
    }

    fn deinit(r: *Rig) void {
        r.hook.deinit();
        if (r.store_live) r.store.deinit();
        r.sim.deinit();
    }

    fn before(r: *Rig, kind: krun.WriteKind, offset: u64, len: u64) krun.HookVerdict {
        return r.bh_.before(r.bh_.ctx, kind, offset, len);
    }

    fn written(r: *Rig, offset: u64, data: []const u8) !void {
        const w = r.bh_.written orelse return error.TestUnexpectedResult;
        w(r.bh_.ctx, offset, data);
    }

    fn done(r: *Rig, kind: krun.WriteKind, offset: u64, len: u64, ok: bool) !void {
        const d = r.bh_.done orelse return error.TestUnexpectedResult;
        d(r.bh_.ctx, kind, offset, len, ok);
    }

    /// libkrun lands a write the hook let through, hands its bytes back in pieces of 1 MiB when
    /// they were asked for, and says it is done.
    fn land(r: *Rig, offset: u64, data: []const u8, captured: bool) !void {
        const s = r.sim.storage();
        const h = try s.open(chain.disk_name);
        defer s.close(h);
        try s.pwrite(h, data, offset);
        var at: usize = 0;
        while (captured and at < data.len) {
            const n = @min(data.len - at, 1 << 20);
            try r.written(offset + at, data[at..][0..n]);
            at += n;
        }
        try r.done(.write, offset, data.len, true);
    }

    fn disk(r: *Rig) []const u8 {
        return r.sim.contents(chain.disk_name) orelse &.{};
    }

    fn fullsyncs(r: *Rig) u64 {
        return r.sim.op_calls[@backingInt(sio.Op.fullsync)];
    }
};

test "a hundred writes go through one at a time, each forgotten, none landed by the hook" {
    var r: Rig = undefined;
    try r.init(128, true);
    defer r.deinit();
    const before_img = try gpa.dupe(u8, r.disk());
    defer gpa.free(before_img);
    var i: u64 = 0;
    while (i < 100) : (i += 1) {
        // More than `inflight_max` changes in a row: each is forgotten before the next comes.
        // With no observer, no write's bytes are asked for.
        try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, (i % 128) * bs, bs));
        try testing.expectEqual(@as(usize, 0), r.store.inFlight());
        try testing.expect(r.hook.in_flight);
        try r.done(.write, (i % 128) * bs, bs, true);
        try testing.expect(!r.hook.in_flight);
    }
    try testing.expect(100 > delta.inflight_max);
    try testing.expectEqual(@as(u64, 100), r.hook.stats.writes);
    try testing.expectEqual(@as(u64, 0), r.hook.stats.captures);
    try testing.expectEqual(@as(u64, 0), r.hook.stats.failed);
    // The hook copied and flushed, and never wrote `disk.raw`: libkrun does.
    try testing.expectEqualSlices(u8, before_img, r.disk());
    try testing.expect(!r.hook.paused_by_fault);
}

test "the copies of a first write are on the drive before the hook lets it through" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    const before_img = try gpa.dupe(u8, r.disk());
    defer gpa.free(before_img);
    const syncs = r.fullsyncs();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 3 * bs, 2 * bs));
    // One `F_FULLFSYNC` of the delta's data and one of its index, within `before`.
    try testing.expectEqual(syncs + 2, r.fullsyncs());
    // libkrun lands the write. A second write to the same blocks, copied already, costs no
    // flush.
    try r.land(3 * bs, &@as([2 * bs]u8, @splat(0xEE)), false);
    const again = r.fullsyncs();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 3 * bs, bs));
    try testing.expectEqual(again, r.fullsyncs());
    try r.land(3 * bs, &@as([bs]u8, @splat(0xEF)), false);
    // The guest flushes; then the power goes. The checkpoint still holds the disk at its moment.
    var out: [delta.moments_max]u64 = undefined;
    try testing.expectEqual(@as(usize, 0), (try r.hook.flushDisk(&out)).len);
    r.store.deinit();
    r.store_live = false;
    r.sim.crashAs(.lose_all);
    r.sim.restart();
    const img = try chain.readImage(gpa, r.sim.storage(), 1, 32, false);
    defer gpa.free(img);
    try testing.expectEqualSlices(u8, before_img, img);
}

test "a copy or a flush that fails fails the change and pauses; a change past the end only fails" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    // The volume is full when the copy is written.
    r.sim.fault = .{ .at = r.sim.op_calls[@backingInt(sio.Op.write)] + 1, .op = .write, .effect = .no_space };
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 0, bs));
    try testing.expect(r.hook.paused_by_fault);
    try testing.expectEqual(@as(usize, 0), r.store.inFlight());
    // A change failed in `before` gets no `done`: nothing is in flight.
    try testing.expect(!r.hook.in_flight);
    // Paused, every change fails until the helper lets the computer go on.
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, bs, bs));
    r.hook.unpause();
    try testing.expect(!r.hook.paused_by_fault);
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 0, bs));
    try r.done(.write, 0, bs, true);

    // The flush fails.
    r.sim.fault = .{ .at = r.fullsyncs() + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write_zeroes, 5 * bs, bs));
    try testing.expect(r.hook.paused_by_fault);
    try testing.expectEqual(@as(u64, 3), r.hook.stats.failed);
    r.hook.unpause();

    // Past the disk's end: refused, nothing paused.
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.discard, 32 * bs, bs));
    try testing.expect(!r.hook.paused_by_fault);
    // A change of nothing changes nothing.
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 0, 0));
    try testing.expectEqual(@as(usize, 0), r.store.inFlight());
    try r.done(.discard, 0, 0, true);
}

/// What the observer said.
const Heard = struct {
    events: std.ArrayList(observer.Event) = .empty,

    fn sink(h: *Heard) observer.Sink {
        return .{ .ctx = h, .emit = emit };
    }

    fn emit(ctx: *anyopaque, e: observer.Event) void {
        const h: *Heard = @ptrCast(@alignCast(ctx));
        h.events.append(gpa, e) catch return;
    }

    fn deinit(h: *Heard) void {
        h.events.deinit(gpa);
    }

    fn gaps(h: *const Heard, reason: observer.GapReason) usize {
        var by_reason = std.EnumArray(observer.GapReason, usize).initFill(0);
        for (h.events.items) |e| switch (e) {
            .gap => |g| by_reason.getPtr(g.reason).* += 1,
            .fact => {},
            .commit => {},
        };
        return by_reason.get(reason);
    }

    /// The blocks the facts name, in order.
    fn blocks(h: *const Heard, out: *std.ArrayList(u64)) !void {
        for (h.events.items) |e| switch (e) {
            .fact => |f| for (f.fact.blocks()) |b| {
                var i: u64 = 0;
                while (i < b.len) : (i += 1) try out.append(gpa, b.start + i);
            },
            .gap => {},
            .commit => {},
        };
    }
};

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

/// An observer on a filesystem of `blocks` blocks.
const Watch = struct {
    img: []u8,
    mr: MemReader,
    heard: Heard = .{},
    obs: observer.Observer,

    fn init(w: *Watch, blocks: u64) !void {
        w.img = try gpa.alloc(u8, blocks * bs);
        errdefer gpa.free(w.img);
        try image.format(w.img, true);
        w.mr = .{ .img = w.img };
        w.heard = .{};
        w.obs = try observer.Observer.init(gpa, w.mr.reader(), w.heard.sink(), 7, .{});
    }

    fn deinit(w: *Watch) void {
        w.obs.deinit();
        w.heard.deinit();
        gpa.free(w.img);
    }
};

test "a write of more than a MiB reaches the observer in its pieces, each at its own blocks" {
    var r: Rig = undefined;
    try r.init(1024, true);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(1024);
    defer w.deinit();
    r.hook.observer = &w.obs;
    const first = image.first_data;
    const len = 384 * bs;
    const data = try gpa.alloc(u8, len);
    defer gpa.free(data);
    @memset(data, 0x61);
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, first * bs, len));
    try r.land(first * bs, data, true);
    try testing.expectEqual(@as(u64, 2), r.hook.stats.written_calls);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.heard.blocks(&got);
    try testing.expectEqual(@as(usize, 384), got.items.len);
    for (got.items, 0..) |b, i| try testing.expectEqual(first + i, b);
    try testing.expectEqual(@as(usize, 0), w.heard.gaps(.partial_block));
    try testing.expect(!r.hook.in_flight);
}

test "a write that does not start or end on a block says each part as a gap, never as another block" {
    var r: Rig = undefined;
    try r.init(64, false);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(64);
    defer w.deinit();
    r.hook.observer = &w.obs;
    const at = image.first_data * bs + 100;
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, at, 2 * bs));
    try r.land(at, &@as([2 * bs]u8, @splat(0x62)), true);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.heard.blocks(&got);
    // The head of block 25 and the tail in block 27 are gaps; block 26 is read whole.
    try testing.expectEqualSlices(u64, &.{image.first_data + 1}, got.items);
    try testing.expectEqual(@as(usize, 2), w.heard.gaps(.partial_block));
    try testing.expectEqual(@as(u64, 2), r.hook.stats.partial_block_gaps);
    // A write inside one block is a gap and nothing else.
    w.heard.events.clearRetainingCapacity();
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, at, 10));
    try r.land(at, "0123456789", true);
    try testing.expectEqual(@as(usize, 1), w.heard.events.items.len);
    try testing.expectEqual(@as(usize, 1), w.heard.gaps(.partial_block));
}

test "the filesystem starts where it starts on the disk: bytes before it are not its blocks" {
    var r: Rig = undefined;
    try r.init(80, false);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(64);
    defer w.deinit();
    r.hook.observer = &w.obs;
    r.hook.fs_offset = 16 * bs;
    // A write across the filesystem's start: its first block is the disk's own, the second the
    // filesystem's block 0.
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, 15 * bs, 2 * bs));
    try r.land(15 * bs, w.img[0 .. 2 * bs], true);
    try testing.expectEqual(@as(u64, bs), r.hook.stats.outside_fs);
    w.heard.events.clearRetainingCapacity();
    // Data at the filesystem's block 30 is the disk's block 46.
    try testing.expectEqual(krun.HookVerdict.capture, r.before(.write, (16 + 30) * bs, bs));
    try r.land((16 + 30) * bs, &@as([bs]u8, @splat(3)), true);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.heard.blocks(&got);
    try testing.expectEqualSlices(u64, &.{30}, got.items);
}

test "zeros reach the observer only once they landed, and never from a change that failed" {
    var r: Rig = undefined;
    try r.init(5000, false);
    defer r.deinit();
    var w: Watch = undefined;
    try w.init(64);
    defer w.deinit();
    r.hook.observer = &w.obs;
    // `before` tells the observer nothing: the zeros have not landed.
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write_zeroes, 30 * bs, 2 * bs));
    try testing.expectEqual(@as(usize, 0), w.heard.events.items.len);
    // It failed: the observer still hears nothing.
    try r.done(.write_zeroes, 30 * bs, 2 * bs, false);
    try testing.expectEqual(@as(usize, 0), w.heard.events.items.len);
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 30 * bs, 2 * bs));
    try r.done(.discard, 30 * bs, 2 * bs, false);
    try testing.expectEqual(@as(usize, 0), w.heard.events.items.len);
    try testing.expectEqual(@as(u64, 2), r.hook.stats.failed_after);
    // It landed: two blocks of zeros.
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write_zeroes, 30 * bs, 2 * bs));
    try r.done(.write_zeroes, 30 * bs, 2 * bs, true);
    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(gpa);
    try w.heard.blocks(&got);
    try testing.expectEqualSlices(u64, &.{ 30, 31 }, got.items);
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 33 * bs + 7, bs));
    try r.done(.discard, 33 * bs + 7, bs, true);
    try testing.expectEqual(@as(usize, 2), w.heard.gaps(.partial_block));
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.discard, 0, bh.zeroes_read_max + bs));
    try r.done(.discard, 0, bh.zeroes_read_max + bs, true);
    try testing.expectEqual(@as(usize, 1), w.heard.gaps(.zeroes_unread));
    try testing.expectEqual(@as(u64, 2), r.hook.stats.zeroes);
    try testing.expectEqual(@as(u64, 3), r.hook.stats.discards);
}

/// A control thread asking for a moment while the disk's worker has a change in flight.
const Asker = struct {
    hook: *bh.Hook,
    id: u64,
    result: ?storage.delta.Error!void = null,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(a: *Asker) void {
        a.result = a.hook.takeMoment(a.id);
        a.finished.store(true, .release);
    }
};

test "a moment waits for the change in flight to be done, landed or failed, and no longer" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    var out: [delta.moments_max]u64 = undefined;
    const cases = [_]struct { kind: krun.WriteKind, ok: bool }{
        .{ .kind = .write_zeroes, .ok = true },
        .{ .kind = .discard, .ok = true },
        .{ .kind = .write, .ok = false },
        .{ .kind = .discard, .ok = false },
    };
    for (cases, 0..) |case, i| {
        const id: u64 = 2 + i;
        const at = (8 + i) * bs;
        try testing.expect(r.before(case.kind, at, bs) != krun.HookVerdict.fail);
        var asker: Asker = .{ .hook = &r.hook, .id = id };
        const t = try std.Thread.spawn(.{}, Asker.run, .{&asker});
        // The worker has not said the change is done: the moment waits.
        var spins: usize = 0;
        while (spins < 50) : (spins += 1) {
            r.hook.mutex.lock();
            const waited = r.hook.stats.moments_waited;
            r.hook.mutex.unlock();
            if (waited == i + 1) break;
            std.Thread.yield() catch {};
            @import("io").sys.sleepMs(1);
        }
        try testing.expect(!asker.finished.load(.acquire));
        try testing.expectEqual(@as(?u64, id - 1), r.store.openId());
        // It is done: the moment is made at once, with no other change needed.
        try r.done(case.kind, at, bs, case.ok);
        t.join();
        try testing.expect(asker.finished.load(.acquire));
        try (asker.result orelse return error.TestUnexpectedResult);
        try testing.expectEqual(@as(?u64, id), r.store.openId());
        try testing.expectEqualSlices(u64, &.{id}, try r.hook.flushDisk(&out));
    }
    // Nothing in flight: a moment is made at once.
    try r.hook.takeMoment(10);
    try testing.expectEqualSlices(u64, &.{10}, try r.hook.flushDisk(&out));
    try testing.expectEqual(@as(u64, 4), r.hook.stats.moments_waited);
    // A moment the store refuses says why.
    try testing.expectError(error.Stale, r.hook.takeMoment(10));
}

test "a flush of the disk that fails pauses the computer" {
    var r: Rig = undefined;
    try r.init(16, true);
    defer r.deinit();
    var out: [delta.moments_max]u64 = undefined;
    r.sim.fault = .{ .at = r.fullsyncs() + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectError(error.NoSpace, r.hook.flushDisk(&out));
    try testing.expect(r.hook.paused_by_fault);
    try testing.expectEqual(krun.HookVerdict.fail, r.before(.write, 0, bs));
}

/// libkrun's disk worker: lets the in-flight change end, then asks for the next one and notes
/// which checkpoint was open when `before` let it through.
const NextWrite = struct {
    r: *Rig,
    open_at_before: ?u64 = null,

    fn run(w: *NextWrite) void {
        const done = w.r.bh_.done orelse return;
        done(w.r.bh_.ctx, .write, 8 * bs, bs, true);
        _ = w.r.before(.write, 9 * bs, bs);
        w.open_at_before = w.r.store.openId();
        done(w.r.bh_.ctx, .write, 9 * bs, bs, true);
    }
};

test "a moment waiting for the change in flight comes before the guest's next change" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    try testing.expectEqual(krun.HookVerdict.proceed, r.before(.write, 8 * bs, bs));
    var asker: Asker = .{ .hook = &r.hook, .id = 2 };
    const t = try std.Thread.spawn(.{}, Asker.run, .{&asker});
    // Until the moment is registered as waiting.
    var waited: u64 = 0;
    var spins: usize = 0;
    while (waited == 0 and spins < 5000) : (spins += 1) {
        r.hook.mutex.lock();
        waited = r.hook.stats.moments_waited;
        r.hook.mutex.unlock();
        if (waited == 0) @import("io").sys.sleepMs(1);
    }
    try testing.expectEqual(@as(u64, 1), waited);
    // The worker ends its change and at once asks for the next: the moment is made between.
    var worker: NextWrite = .{ .r = &r };
    const w = try std.Thread.spawn(.{}, NextWrite.run, .{&worker});
    t.join();
    w.join();
    try (asker.result orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?u64, 2), worker.open_at_before);
    try testing.expect(!r.hook.in_flight);
}

/// A guest that writes without a pause, on the disk's worker, until told to stop.
const Writer = struct {
    r: *Rig,
    stop: std.atomic.Value(bool) = .init(false),
    writes: u64 = 0,

    fn run(w: *Writer) void {
        const done = w.r.bh_.done orelse return;
        while (!w.stop.load(.acquire)) {
            const at = (w.writes % 16) * bs;
            switch (w.r.before(.write, at, bs)) {
                .fail => return,
                .proceed, .capture, .drop_discard => {},
            }
            done(w.r.bh_.ctx, .write, at, bs, true);
            w.writes += 1;
        }
    }
};

test "a guest writing without a pause never keeps a moment waiting" {
    var r: Rig = undefined;
    try r.init(32, true);
    defer r.deinit();
    var writer: Writer = .{ .r = &r };
    const t = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    var out: [delta.moments_max]u64 = undefined;
    var id: u64 = 2;
    while (id < 40) : (id += 1) {
        try r.hook.takeMoment(id);
        try testing.expectEqualSlices(u64, &.{id}, try r.hook.flushDisk(&out));
    }
    writer.stop.store(true, .release);
    t.join();
    try testing.expectEqual(@as(?u64, 39), r.store.openId());
    try testing.expect(!r.hook.paused_by_fault);
}
