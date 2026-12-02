//! A restore (`restore-to-a-checkpoint`, `PreRestoreSaveHolds`, `RestoreExact`,
//! `NoBootOnHalfRestore`, `RNoSpace`, `RNoSpaceLate`, `RRecover`).
//!
//! With the computer stopped, the engine first takes the save, `before_restore`, as an ordinary
//! checkpoint: a moment and a flush of `disk.raw`. Then `run`:
//!
//! 1. clones the target's segment disk to `restore.tmp` and lays the target's deltas over it;
//! 2. flushes `restore.tmp` and the folder;
//! 3. writes `restore.marker`, which names the save, and flushes it and the folder: the commit;
//! 4. renames `disk.raw` to `base-SAVE.raw` and flushes the folder, renames `restore.tmp` to
//!    `disk.raw` and flushes the folder, then removes the marker.
//!
//! The old disk becomes the base that ends its segment: every checkpoint up to the save still
//! reads from it and its deltas. The store opens no delta in the new segment until the next
//! moment, since no checkpoint is newer than the restored disk.
//!
//! Anything that fails before the commit removes `restore.tmp` and the marker, and the saved
//! disk stays live. After a crash, `recover` reads the marker: whole, the swap is finished, once;
//! missing or torn, the restore never happened and its file is removed.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const chain_mod = @import("chain.zig");
const crc = @import("crc.zig");
const delta = @import("delta.zig");

const StorageIo = io_mod.StorageIo;

pub const Error = delta.Error || error{
    /// The save is not the store's newest taken checkpoint.
    NoSave,
    /// The restore committed and its swap stopped part way: `finish` ends it, and the computer
    /// does not start before.
    Unfinished,
};

const marker_magic: u32 = 0x5253_5452; // "RTSR"
const marker_size = 16;

fn encodeMarker(save: u64) [marker_size]u8 {
    var m: [marker_size]u8 = undefined;
    std.mem.writeInt(u32, m[0..4], marker_magic, .little);
    std.mem.writeInt(u64, m[4..12], save, .little);
    std.mem.writeInt(u32, m[12..16], crc.of(m[0..12]), .little);
    return m;
}

fn decodeMarker(m: *const [marker_size]u8) ?u64 {
    if (std.mem.readInt(u32, m[0..4], .little) != marker_magic) return null;
    if (std.mem.readInt(u32, m[12..16], .little) != crc.of(m[0..12])) return null;
    return std.mem.readInt(u64, m[4..12], .little);
}

/// Restores checkpoint `target`, `save` being the checkpoint the engine just took of the
/// stopped computer.
pub fn run(store: *delta.Store, target: u64, save: u64) Error!void {
    const s = store.s;
    if (store.inFlight() != 0) return error.Running;
    if (store.openId() != save or store.moment_count != 0 or target > save) return error.NoSave;
    try store.flushBatch();
    // A committed restore left unfinished is ended first, never written over by another.
    if (try markedSave(s) != null) return error.Unfinished;
    // The base this restore keeps must fit in the folder, as every base after it.
    if ((try chain_mod.Chain.load(s)).base_count >= chain_mod.bases_max) return error.TooMany;
    try s.unlinkIfThere(chain_mod.restore_marker);
    try s.unlinkIfThere(chain_mod.restore_tmp);
    prepare(store, target, save) catch |err| {
        abandon(s) catch |e| return e;
        return err;
    };
    const swapped = commit(s, save) catch |err| switch (err) {
        error.Crashed => return err,
        error.NoSpace, error.NotFound, error.AlreadyExists, error.Failed => return error.Unfinished,
    };
    if (!swapped) return error.Damaged;
    reopen(store) catch |err| switch (err) {
        error.Crashed => return err,
        else => return error.Unfinished,
    };
}

/// Ends a restore that committed and stopped part way, as a start does.
pub fn finish(store: *delta.Store) Error!void {
    _ = try recover(store.s);
    try reopen(store);
}

/// The live disk is a new file, and its segment has no delta yet.
fn reopen(store: *delta.Store) Error!void {
    store.closeOpen();
    store.s.close(store.disk);
    store.disk = try store.s.open(chain_mod.disk_name);
}

/// Steps 1 to 3: everything up to the commit.
fn prepare(store: *delta.Store, target: u64, save: u64) Error!void {
    const s = store.s;
    const chain = try chain_mod.Chain.load(s);
    const src = chain.sourceOf(target);
    var nb: [io_mod.name_max]u8 = undefined;
    try s.clone(if (src.base) |b| chain_mod.base_name(&nb, b) else chain_mod.disk_name, chain_mod.restore_tmp);
    const out = try s.open(chain_mod.restore_tmp);
    defer s.close(out);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(store.gpa, @intCast(store.disk_blocks));
    defer done.deinit(store.gpa);
    _ = try chain_mod.apply(s, src.deltas, store.disk_blocks, &done, .{ .file = out }, store.planted.skip_crc);
    try s.fullsync(out);
    try s.syncDir();
    const m = try s.create(chain_mod.restore_marker, true);
    defer s.close(m);
    try s.pwrite(m, &encodeMarker(save), 0);
    try s.fullsync(m);
    try s.syncDir();
}

/// Removes what a restore that did not commit left.
fn abandon(s: StorageIo) io_mod.Error!void {
    try s.unlinkIfThere(chain_mod.restore_marker);
    try s.unlinkIfThere(chain_mod.restore_tmp);
    try s.syncDir();
}

/// Step 4, from wherever a crash left it. Returns whether the restored disk is live. With
/// neither `restore.tmp` nor the base, the marker is not the restore's: the old disk was never
/// moved, and the restore is abandoned.
fn commit(s: StorageIo, save: u64) io_mod.Error!bool {
    var nb: [io_mod.name_max]u8 = undefined;
    const base = chain_mod.base_name(&nb, save);
    const tmp = try s.exists(chain_mod.restore_tmp);
    const moved = try s.exists(base);
    if (!tmp and !moved) {
        try abandon(s);
        return false;
    }
    if (tmp) {
        if (!moved) {
            try s.rename(chain_mod.disk_name, base);
            try s.syncDir();
        }
        try s.rename(chain_mod.restore_tmp, chain_mod.disk_name);
        try s.syncDir();
    }
    try s.unlink(chain_mod.restore_marker);
    try s.syncDir();
    return true;
}

/// After a start or a crash, before the store opens: finishes a committed restore, or removes
/// one that did not commit. Returns the save of a restore it finished.
pub fn recover(s: StorageIo) io_mod.Error!?u64 {
    if (try markedSave(s)) |id| {
        if (try commit(s, id)) return id;
        return null;
    }
    if ((try s.exists(chain_mod.restore_marker)) or (try s.exists(chain_mod.restore_tmp))) try abandon(s);
    return null;
}

/// Whether the restore with save `save` finished its swap: the engine's question after a start
/// that found no marker, since a restore that finished removed its own.
pub fn finished(s: StorageIo, save: u64) io_mod.Error!bool {
    var nb: [io_mod.name_max]u8 = undefined;
    if (try markedSave(s) != null) return false;
    return s.exists(chain_mod.base_name(&nb, save));
}

/// The save a whole marker names, or null when there is none or it is torn.
fn markedSave(s: StorageIo) io_mod.Error!?u64 {
    const m = s.open(chain_mod.restore_marker) catch |err| switch (err) {
        error.NotFound => return null,
        error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
    };
    defer s.close(m);
    var bytes: [marker_size]u8 = @splat(0);
    if (try s.pread(m, &bytes, 0) != marker_size) return null;
    return decodeMarker(&bytes);
}

const testing = std.testing;

test "a restore lays the checkpoint over the disk and keeps the save" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const bs = index.block_size;
    try store.moment(1);
    _ = try store.flushDisk();
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    _ = try store.submit(1, .write, 0, bs);
    try store.flushBatch();
    try store.land(1, &@as([bs]u8, @splat(0xA1)));
    try store.moment(2);
    _ = try store.flushDisk();
    const two = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(two);
    try run(&store, 1, 2);
    try testing.expectEqualSlices(u8, one, sim.contents(chain_mod.disk_name).?);
    const saved = try chain_mod.readImage(testing.allocator, sim.storage(), 2, 4, false);
    defer testing.allocator.free(saved);
    try testing.expectEqualSlices(u8, two, saved);
    const back = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(back);
    try testing.expectEqualSlices(u8, one, back);
    // Writes after the restore copy nothing until the next moment.
    try testing.expectEqual(delta.State.released, try store.submit(3, .write, 0, bs));
    store.forget(3);
    try testing.expectError(error.Stale, store.moment(2));
    try store.moment(3);
}

test "a crash at every call of a restore leaves the save or the target, never half" {
    const bs = index.block_size;
    var call: u64 = 1;
    while (call < 200) : (call += 1) {
        var sim = io_mod.SimStorageIo.init(testing.allocator, call);
        defer sim.deinit();
        try delta.testDisk(&sim, 4);
        var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
        try store.moment(1);
        _ = try store.flushDisk();
        const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        defer testing.allocator.free(one);
        _ = try store.submit(1, .write, 0, bs);
        try store.flushBatch();
        try store.land(1, &@as([bs]u8, @splat(0xA1)));
        try store.moment(2);
        _ = try store.flushDisk();
        const two = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        defer testing.allocator.free(two);
        sim.fault = .{ .at = sim.calls + call, .effect = .crash, .crash = .out_of_order };
        const ran = run(&store, 1, 2);
        store.deinit();
        if (!sim.struck) {
            try ran;
            break;
        }
        sim.restart();
        _ = try recover(sim.storage());
        const live = sim.contents(chain_mod.disk_name).?;
        try testing.expect(std.mem.eql(u8, live, one) or std.mem.eql(u8, live, two));
        const saved = try chain_mod.readImage(testing.allocator, sim.storage(), 2, 4, false);
        defer testing.allocator.free(saved);
        try testing.expectEqualSlices(u8, two, saved);
    } else return error.TestUnexpectedResult;
}

test "a marker with neither the restored disk nor the base is no finished restore" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    const before = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(before);
    try sim.writeDurable(chain_mod.restore_marker, &encodeMarker(7));
    try testing.expectEqual(@as(?u64, null), try recover(sim.storage()));
    try testing.expect(sim.contents(chain_mod.restore_marker) == null);
    try testing.expectEqualSlices(u8, before, sim.contents(chain_mod.disk_name).?);
}

test "a restore does not start over a committed one left unfinished" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    try store.moment(2);
    _ = try store.flushDisk();
    try sim.writeDurable(chain_mod.restore_marker, &encodeMarker(2));
    try sim.writeDurable(chain_mod.restore_tmp, sim.contents(chain_mod.disk_name).?);
    try testing.expectError(error.Unfinished, run(&store, 1, 2));
    try testing.expect(sim.contents(chain_mod.restore_marker) != null);
}

test "a restore stops cleanly at the most bases a folder holds" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try delta.testDisk(&sim, 4);
    var nb: [io_mod.name_max]u8 = undefined;
    for (1..chain_mod.bases_max + 1) |b| try sim.writeDurable(chain_mod.base_name(&nb, b), "old");
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const first = chain_mod.bases_max + 1;
    try store.moment(first);
    _ = try store.flushDisk();
    try store.moment(first + 1);
    _ = try store.flushDisk();
    try testing.expectError(error.TooMany, run(&store, first, first + 1));
    try testing.expect(sim.contents(chain_mod.restore_tmp) == null);
}
