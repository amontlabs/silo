//! Thinning: a checkpoint dropped (`ThinningPreservesKept`, `TNoSpace`, `TNoSpaceLate`,
//! `TRecover`).
//!
//! Checkpoint j's delta holds blocks the next older checkpoint of its segment reads from it. The
//! drop appends to the older delta every block of j's that the older one does not hold, data
//! then entry; flushes the older delta's data, then its index; then removes j's index, then its
//! data, and flushes the folder. The older delta's entries already there never change, and each
//! block appended holds the bytes the older checkpoint read from j's delta: at every point of
//! the drop, and after a crash at any of them, every kept checkpoint reads as before. A torn
//! append is skipped by its CRC, and a drop run again appends only what is still missing. With
//! no older delta in the segment, nothing reads j's delta but j, and it is removed.
//!
//! The newest delta, which the hook writes to, is never dropped. A volume that fills fails the
//! drop and leaves j taken.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const chain_mod = @import("chain.zig");
const delta = @import("delta.zig");

pub const Error = delta.Error || error{
    /// The open delta, or the newest of the folder: never dropped.
    Newest,
};

/// Drops checkpoint `id`. Run again after a crash, it finishes what it started.
pub fn drop(store: *delta.Store, id: u64) Error!void {
    const s = store.s;
    if (store.openId()) |open| {
        if (id >= open) return error.Newest;
    }
    const chain = try chain_mod.Chain.load(s);
    if (chain.newestDelta()) |newest| {
        if (id == newest and store.openId() != null) return error.Newest;
    }
    var found = false;
    for (chain.deltaIds()) |d| found = found or d == id;
    // Removed already by a drop that stopped after its unlink: its folder flush is made again.
    if (!found) {
        var nb: [io_mod.name_max]u8 = undefined;
        try s.unlinkIfThere(chain_mod.data_name(&nb, id));
    } else {
        try fold(store, &chain, id);
    }
    try s.syncDir();
    // The drop is done, with or without a merge: a failed merge of it has nothing left to redo.
    store.removeUnsynced(id);
}

/// The delta that checkpoint `id`'s older neighbour in its segment reads: the newest delta older
/// than `id` with no base between them, or null.
fn olderInSegment(chain: *const chain_mod.Chain, id: u64) ?u64 {
    var older: ?u64 = null;
    for (chain.deltaIds()) |d| {
        if (d < id) older = d;
    }
    // A base between the older delta and `id` ends the older one's segment: it reads its own base.
    if (older) |o| {
        for (chain.baseIds()) |b| {
            if (b >= o and b < id) older = null;
        }
    }
    return older;
}

/// Folds delta `id` into the older delta of its segment and removes it, the folder not yet
/// flushed: every older checkpoint reads as before. With no older delta, nothing reads it.
pub fn fold(store: *delta.Store, chain: *const chain_mod.Chain, id: u64) delta.Error!void {
    const s = store.s;
    var nb: [io_mod.name_max]u8 = undefined;
    if (olderInSegment(chain, id)) |o| try mergeInto(store, o, id);
    try s.unlink(chain_mod.idx_name(&nb, id));
    try s.unlinkIfThere(chain_mod.data_name(&nb, id));
}

/// The batch number a merge of checkpoint `id` gives the entries it appends. A merge run again
/// in the same run after a failed flush appends them once more: the flush may have dropped the
/// pages that held them, and no later flush writes those. After a start they are kept: the start
/// flushed them, so a merge cut short again and again by crashes appends each block once. The older entry wins a read when it reached the drive;
/// when it did not, its CRC fails and the new one is read. The store's own batches count from 1
/// and never reach the top bit.
fn mergeTag(id: u64) u32 {
    return 0x8000_0000 | @as(u32, @truncate(id & 0x7FFF_FFFF));
}

fn mergeInto(store: *delta.Store, older: u64, id: u64) delta.Error!void {
    const s = store.s;
    var nb: [io_mod.name_max]u8 = undefined;
    const odata = try s.open(chain_mod.data_name(&nb, older));
    defer s.close(odata);
    const oidx = try s.open(chain_mod.idx_name(&nb, older));
    defer s.close(oidx);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(store.gpa, @intCast(store.disk_blocks));
    defer done.deinit(store.gpa);
    // After a flush of this merge failed in this run, its own appends may be pages the flush
    // dropped: they count as absent and are appended again. After a start, every entry is one
    // the start flushed, and counts.
    _ = try chain_mod.applyOne(s, oidx, odata, store.disk_blocks, &done, .none, store.planted.skip_crc, if (store.hasUnsynced(id)) mergeTag(id) else null);
    try store.addUnsynced(id);
    var append: chain_mod.Append = .{
        .data = odata,
        .idx = oidx,
        .data_off = std.mem.alignForward(u64, try s.size(odata), index.block_size),
        .idx_off = std.mem.alignForward(u64, try s.size(oidx), index.entry_size),
        .batch = mergeTag(id),
    };
    const jdata = s.open(chain_mod.data_name(&nb, id)) catch |err| switch (err) {
        error.NotFound => {
            try s.fullsync(odata);
            try s.fullsync(oidx);
            store.removeUnsynced(id);
            return;
        },
        error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
    };
    defer s.close(jdata);
    const jidx = try s.open(chain_mod.idx_name(&nb, id));
    defer s.close(jidx);
    _ = try chain_mod.applyOne(s, jidx, jdata, store.disk_blocks, &done, .{ .append = &append }, store.planted.skip_crc, null);
    // Always: a drop run again finds the blocks an earlier run appended, which the page cache may
    // hold alone.
    try s.fullsync(odata);
    try s.fullsync(oidx);
    store.removeUnsynced(id);
}

const testing = std.testing;

test "a dropped checkpoint's blocks stay readable from the older one" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const bs = index.block_size;
    try store.moment(1);
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    _ = try store.submit(1, .write, 0, bs);
    try store.flushBatch();
    try store.land(1, &@as([bs]u8, @splat(0xA1)));
    try store.moment(2);
    _ = try store.submit(2, .write, bs, bs);
    try store.flushBatch();
    try store.land(2, &@as([bs]u8, @splat(0xA2)));
    try store.moment(3);
    _ = try store.flushDisk();
    try testing.expectError(error.Newest, drop(&store, 3));
    try drop(&store, 2);
    try drop(&store, 2);
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
    try drop(&store, 1);
    var nb: [io_mod.name_max]u8 = undefined;
    try testing.expect(!try sim.storage().exists(chain_mod.idx_name(&nb, 1)));
}

/// Lands a write of `fill` to block `b` through the store's hook.
fn writeBlock(store: *delta.Store, id: u64, b: u64, fill: u8) !void {
    const bs = index.block_size;
    _ = try store.submit(id, .write, b * bs, bs);
    try store.flushBatch();
    try store.land(id, &@as([bs]u8, @splat(fill)));
}

test "a drop after a restart keeps a checkpoint whose delta is empty" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var two: []u8 = undefined;
    {
        var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        try writeBlock(&store, 1, 0, 0xA1);
        try store.moment(2);
        _ = try store.flushDisk();
        two = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        // No write between checkpoints 2 and 3: delta 2 stays empty.
        try store.moment(3);
        _ = try store.flushDisk();
        try writeBlock(&store, 2, 1, 0xA3);
        _ = try store.flushDisk();
    }
    defer testing.allocator.free(two);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{ 1, 2, 3 } });
    defer store.deinit();
    try store.moment(4);
    _ = try store.flushDisk();
    try drop(&store, 3);
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 2, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, two, image);
}

test "a drop run again after a full volume flushes what it merged before removing" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    try store.moment(1);
    _ = try store.flushDisk();
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    try writeBlock(&store, 1, 0, 0xA1);
    try store.moment(2);
    _ = try store.flushDisk();
    try writeBlock(&store, 2, 1, 0xA2);
    try store.moment(3);
    _ = try store.flushDisk();
    // The merge's first flush fails, then the drop runs again and the power goes.
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectError(error.NoSpace, drop(&store, 2));
    try drop(&store, 2);
    store.deinit();
    sim.crashAs(.lose_all);
    sim.restart();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "a drop run again after a flush that dropped its pages appends its blocks again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    try store.moment(1);
    _ = try store.flushDisk();
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    try writeBlock(&store, 1, 0, 0xA1);
    try store.moment(2);
    _ = try store.flushDisk();
    try writeBlock(&store, 2, 1, 0xA2);
    try store.moment(3);
    _ = try store.flushDisk();
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .fail_dropping };
    try testing.expectError(error.NoSpace, drop(&store, 2));
    try drop(&store, 2);
    store.deinit();
    sim.crashAs(.lose_all);
    sim.restart();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "crashes again and again between a merge's flush and its unlink append nothing twice" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var one: []u8 = undefined;
    {
        var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        try store.moment(2);
        _ = try store.flushDisk();
        try writeBlock(&store, 1, 0, 0xA2);
        try writeBlock(&store, 2, 1, 0xA2);
        try store.moment(3);
        _ = try store.flushDisk();
    }
    defer testing.allocator.free(one);
    var nb: [io_mod.name_max]u8 = undefined;
    var sizes: [13]usize = undefined;
    // Checkpoint 2 is being dropped: each start folds it, and dies just before its unlink.
    for (&sizes) |*size| {
        sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.unlink)] + 1, .op = .unlink, .effect = .crash, .crash = .lose_all };
        try testing.expectError(error.Crashed, delta.Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{ 1, 3 } }));
        sim.restart();
        size.* = sim.contents(chain_mod.idx_name(&nb, 1)).?.len;
    }
    for (sizes[1..]) |s| try testing.expectEqual(sizes[0], s);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{ 1, 3 } });
    defer store.deinit();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "a drop that succeeds between a failed drop and its retry leaves the retry's state alone" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    try store.moment(1);
    _ = try store.flushDisk();
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    try writeBlock(&store, 1, 0, 0xA1);
    try store.moment(2);
    _ = try store.flushDisk();
    try writeBlock(&store, 2, 1, 0xA2);
    try store.moment(3);
    _ = try store.flushDisk();
    try writeBlock(&store, 3, 2, 0xA3);
    try store.moment(4);
    _ = try store.flushDisk();
    // Drop 2's flush drops its pages; drop 3 succeeds; drop 2 runs again; the power goes.
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .fail_dropping };
    try testing.expectError(error.NoSpace, drop(&store, 2));
    try drop(&store, 3);
    try drop(&store, 2);
    store.deinit();
    sim.crashAs(.lose_all);
    sim.restart();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "a drop that ends with no older delta forgets its failed merge" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    try writeBlock(&store, 1, 0, 0xA1);
    try store.moment(2);
    _ = try store.flushDisk();
    try writeBlock(&store, 2, 1, 0xA2);
    try store.moment(3);
    _ = try store.flushDisk();
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .fail_dropping };
    try testing.expectError(error.NoSpace, drop(&store, 2));
    try drop(&store, 1);
    try drop(&store, 2);
    try testing.expectEqual(@as(usize, 0), store.unsynced_count);
    // And a drop of one already gone.
    try store.addUnsynced(2);
    try drop(&store, 2);
    try testing.expectEqual(@as(usize, 0), store.unsynced_count);
}
