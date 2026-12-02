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
    var older: ?u64 = null;
    for (chain.deltaIds()) |d| {
        if (d == id) found = true;
        if (d < id) older = d;
    }
    if (!found) return;
    // A base between the older delta and j ends the older one's segment: it reads its own base.
    if (older) |o| {
        for (chain.baseIds()) |b| {
            if (b >= o and b < id) older = null;
        }
    }
    var nb: [io_mod.name_max]u8 = undefined;
    if (older) |o| try mergeInto(store, o, id);
    try s.unlink(chain_mod.idx_name(&nb, id));
    try s.unlinkIfThere(chain_mod.data_name(&nb, id));
    try s.syncDir();
}

fn mergeInto(store: *delta.Store, older: u64, id: u64) Error!void {
    const s = store.s;
    var nb: [io_mod.name_max]u8 = undefined;
    const odata = try s.open(chain_mod.data_name(&nb, older));
    defer s.close(odata);
    const oidx = try s.open(chain_mod.idx_name(&nb, older));
    defer s.close(oidx);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(store.gpa, @intCast(store.disk_blocks));
    defer done.deinit(store.gpa);
    _ = try chain_mod.applyOne(s, oidx, odata, store.disk_blocks, &done, .none, store.planted.skip_crc);
    var append: chain_mod.Append = .{
        .data = odata,
        .idx = oidx,
        .data_off = std.mem.alignForward(u64, try s.size(odata), index.block_size),
        .idx_off = std.mem.alignForward(u64, try s.size(oidx), index.entry_size),
        .batch = 0,
    };
    const jdata = s.open(chain_mod.data_name(&nb, id)) catch |err| switch (err) {
        error.NotFound => return,
        error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
    };
    defer s.close(jdata);
    const jidx = try s.open(chain_mod.idx_name(&nb, id));
    defer s.close(jidx);
    const added = try chain_mod.applyOne(s, jidx, jdata, store.disk_blocks, &done, .{ .append = &append }, store.planted.skip_crc);
    if (added == 0) return;
    try s.fullsync(odata);
    try s.fullsync(oidx);
}

const testing = std.testing;

test "a dropped checkpoint's blocks stay readable from the older one" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{});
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
