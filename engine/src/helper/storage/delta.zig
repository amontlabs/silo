//! The delta store: copy-before-write checkpoints of `disk.raw` on libkrun's write hook
//! (`checkpoint-per-system-v2`, the trial `SiloCheckpoints`).
//!
//! A checkpoint's moment swaps the open delta between two hook calls. After it, the first change
//! to each block copies the bytes the block held at the moment into the open delta, data then
//! index entry. Copies gather in a batch of at most 16 blocks; the guest's write waits until one
//! `F_FULLFSYNC` of the delta's data and one of its index put the batch on the drive (`HFenceAny`).
//! A write to a block whose copy is in the batch and not yet flushed waits for that batch too
//! (`BatchWait`), and so does a write the moment found in flight, whose old bytes the moment
//! copies into the new delta. A checkpoint counts as taken only once an `F_FULLFSYNC` of `disk.raw`
//! follows its moment (`HFlush`).
//!
//! A copy or a flush that fails fails the writes of its batch, marks none of its blocks copied
//! and pauses the computer: no checkpoint changes (`HNoSpaceAny`). A write-zeroes or a discard
//! copies its blocks as a write does (`DiscardSafe`).
//!
//! The store keeps every request in flight in a fixed table: libkrun gives one write in flight
//! per disk, and the trial checks two.

const std = @import("std");
const io_mod = @import("io.zig");
const index = @import("index.zig");
const chain_mod = @import("chain.zig");
const crc = @import("crc.zig");
const thin = @import("thin.zig");

const StorageIo = io_mod.StorageIo;
const Handle = io_mod.Handle;
const block_size = index.block_size;

/// Faults planted on purpose, each of which `storage-sim` must catch.
pub const Planted = struct {
    /// The batch's copies are never flushed before its writes are let through.
    no_fence: bool = false,
    /// A write to a block copied but not yet flushed goes through without waiting.
    no_batch_wait: bool = false,
    /// A fork is recorded made without its login scrub.
    no_scrub: bool = false,
    /// The fork's scrub runs before the deltas are laid over its clone.
    scrub_before_apply: bool = false,
    /// A fork of a fork starts from a parent not recorded made.
    grandchild_from_unmade: bool = false,
    /// The index's CRCs are not checked: zeros read as block 0.
    skip_crc: bool = false,
};

/// The most blocks one batch copies before its flush.
pub const batch_max = 16;
/// The most requests in flight at once.
pub const inflight_max = 8;
/// The space a delta sets aside for its copies when it is made.
pub const reserve_blocks = 256;
/// The most moments waiting for the flush of `disk.raw` that takes them.
pub const moments_max = 16;

pub const Error = chain_mod.ChainError || error{
    /// A moment no newer than one the store already made: never made again.
    Stale,
    /// The computer is paused after a copy or a flush failed.
    Paused,
    /// A write landed before its copies were on the drive.
    NotReleased,
    UnknownRequest,
    TooManyInFlight,
    /// A change past the end of the disk, or of no length.
    OutOfRange,
    /// The computer runs: a restore or a fork's source needs it stopped.
    Running,
    /// A flush of `disk.raw` failed: the drive may never hold what reads see, so no moment is
    /// made until the helper starts again on what the drive holds.
    DiskUnsure,
};

/// What the engine's catalog says that the store's start needs.
pub const Known = struct {
    /// The checkpoints taken and not dropped.
    kept: []const u64 = &.{},
    /// The forks recorded made.
    forks_made: []const u64 = &.{},

    pub fn keeps(self: Known, id: u64) bool {
        return std.mem.indexOfScalar(u64, self.kept, id) != null;
    }
};

pub const Kind = enum { write, write_zeroes, discard };
pub const State = enum { waiting, released, failed };

const Req = struct {
    id: u64,
    kind: Kind,
    offset: u64,
    len: u64,
    first: u64,
    last: u64,
    /// The batch whose flush lets it through; 0 for none.
    needs: u64,
    state: State,
};

const Open = struct {
    id: u64,
    data: Handle,
    idx: Handle,
    data_off: u64,
    idx_off: u64,
    copied: std.DynamicBitSetUnmanaged,
    /// Copied into the batch, not yet flushed.
    unflushed: std.DynamicBitSetUnmanaged,
    batch_blocks: u32 = 0,
    /// Where the batch's data and entries begin: a batch that fails is written over by the
    /// next, so failures never grow the delta.
    batch_data_off: u64 = 0,
    batch_idx_off: u64 = 0,
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    s: StorageIo,
    planted: Planted,
    disk: Handle,
    disk_blocks: u64,
    open: ?Open = null,
    /// The batch copies go into now, and the last one flushed.
    batch: u64 = 1,
    flushed: u64 = 0,
    reqs: [inflight_max]?Req = @splat(null),
    /// Moments made and not yet taken, oldest first.
    moments: [moments_max]u64 = undefined,
    moment_count: usize = 0,
    taken: [moments_max]u64 = undefined,
    /// The newest id of a delta or a base: a moment must be newer.
    newest: u64 = 0,
    paused: bool = false,
    disk_unsure: bool = false,
    /// The merges whose flush has not succeeded in this run (`thin.zig`), one per checkpoint
    /// being dropped: a drop of another never clears a failed one's.
    unsynced: [chain_mod.deltas_max]u64 = undefined,
    unsynced_count: usize = 0,
    /// The deltas made, laid over and removed since the store opened: what a crash test reads.
    copies: u64 = 0,

    /// Opens the store of the folder after a start or a crash: removes data with no index and an
    /// index with no data; flushes every delta before the guest starts (`HRestart`); folds every
    /// delta of a moment the engine does not keep into the older delta of its segment and removes
    /// it; and reopens the newest delta of the last segment as the open one, its copies read back
    /// from the entries that read whole. A restore's marker and a fork's leftovers are settled
    /// first by `storage.startup`.
    ///
    /// A delta the engine does not keep is a moment never taken, or a checkpoint being dropped.
    /// Its copies are what the older checkpoints read on through it, so they go to the older
    /// delta, as a drop merges; the moment can then be made again, and no delta of it is left to
    /// fill the chain. A kept checkpoint's delta stays, empty or not: a drop of the next one merges
    /// into it.
    pub fn init(gpa: std.mem.Allocator, s: StorageIo, planted: Planted, known: Known) Error!Store {
        const disk = try s.open(chain_mod.disk_name);
        errdefer s.close(disk);
        const disk_len = try s.size(disk);
        if (disk_len % block_size != 0 or disk_len == 0) return error.Damaged;
        const disk_blocks = disk_len / block_size;
        if (disk_blocks > chain_mod.disk_blocks_max) return error.Damaged;
        var store: Store = .{ .gpa = gpa, .s = s, .planted = planted, .disk = disk, .disk_blocks = disk_blocks };
        try store.removeOrphanData();
        var chain = try chain_mod.Chain.load(s);
        var removed = false;
        for (chain.deltaIds()) |id| {
            var nb: [io_mod.name_max]u8 = undefined;
            // An index whose data the drive never named belongs to a moment whose folder flush
            // never finished: no copy of it let a write through.
            const data = s.open(chain_mod.data_name(&nb, id)) catch |err| switch (err) {
                error.NotFound => {
                    try s.unlink(chain_mod.idx_name(&nb, id));
                    removed = true;
                    continue;
                },
                error.NoSpace, error.AlreadyExists, error.Failed, error.Crashed => return err,
            };
            defer s.close(data);
            const idx = try s.open(chain_mod.idx_name(&nb, id));
            defer s.close(idx);
            try s.fullsync(data);
            try s.fullsync(idx);
        }
        // Every delta of a moment the engine does not keep goes, newest first, its copies folded
        // into the older delta of its segment for the checkpoints that read on through it.
        chain = try chain_mod.Chain.load(s);
        var i = chain.delta_count;
        while (i > 0) {
            i -= 1;
            const id = chain.deltas[i];
            if (known.keeps(id)) continue;
            try thin.fold(&store, &chain, id);
            removed = true;
        }
        if (removed) try s.syncDir();
        chain = try chain_mod.Chain.load(s);
        const nd = chain.newestDelta() orelse 0;
        const nbase = chain.newestBase() orelse 0;
        store.newest = @max(nd, nbase);
        if (chain.newestDelta()) |id| {
            if (chain.newestBase() == null or id > nbase) try store.reopen(id);
        }
        return store;
    }

    pub fn deinit(self: *Store) void {
        self.closeOpen();
        self.s.close(self.disk);
    }

    fn removeOrphanData(self: *Store) Error!void {
        var names: io_mod.Names = .{};
        try self.s.list(&names);
        var removed = false;
        for (names.slice()) |*n| {
            const id = chain_mod.idOf(n.slice(), "ckpt-", ".data") orelse continue;
            var nb: [io_mod.name_max]u8 = undefined;
            if (try self.s.exists(chain_mod.idx_name(&nb, id))) continue;
            try self.s.unlink(n.slice());
            removed = true;
        }
        if (removed) try self.s.syncDir();
    }

    fn reopen(self: *Store, id: u64) Error!void {
        var nb: [io_mod.name_max]u8 = undefined;
        const data = try self.s.open(chain_mod.data_name(&nb, id));
        errdefer self.s.close(data);
        const idx = try self.s.open(chain_mod.idx_name(&nb, id));
        errdefer self.s.close(idx);
        var copied = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        errdefer copied.deinit(self.gpa);
        var unflushed = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        errdefer unflushed.deinit(self.gpa);
        _ = try chain_mod.applyOne(self.s, idx, data, self.disk_blocks, &copied, .none, self.planted.skip_crc, null);
        const data_len = try self.s.size(data);
        const idx_len = try self.s.size(idx);
        self.open = .{
            .id = id,
            .data = data,
            .idx = idx,
            .data_off = std.mem.alignForward(u64, data_len, block_size),
            .idx_off = std.mem.alignForward(u64, idx_len, index.entry_size),
            .copied = copied,
            .unflushed = unflushed,
        };
        if (self.open) |*o| {
            o.batch_data_off = o.data_off;
            o.batch_idx_off = o.idx_off;
        }
    }

    pub fn hasUnsynced(self: *const Store, id: u64) bool {
        return std.mem.indexOfScalar(u64, self.unsynced[0..self.unsynced_count], id) != null;
    }

    /// Notes that the merge of checkpoint `id` has appended and not yet flushed.
    pub fn addUnsynced(self: *Store, id: u64) Error!void {
        if (self.hasUnsynced(id)) return;
        if (self.unsynced_count == self.unsynced.len) return error.TooMany;
        self.unsynced[self.unsynced_count] = id;
        self.unsynced_count += 1;
    }

    /// The merge of checkpoint `id`, and only it, has flushed.
    pub fn removeUnsynced(self: *Store, id: u64) void {
        const i = std.mem.indexOfScalar(u64, self.unsynced[0..self.unsynced_count], id) orelse return;
        self.unsynced[i] = self.unsynced[self.unsynced_count - 1];
        self.unsynced_count -= 1;
    }

    pub fn closeOpen(self: *Store) void {
        if (self.open) |*o| {
            self.s.close(o.data);
            self.s.close(o.idx);
            o.copied.deinit(self.gpa);
            o.unflushed.deinit(self.gpa);
        }
        self.open = null;
    }

    pub fn openId(self: *const Store) ?u64 {
        const o = self.open orelse return null;
        return o.id;
    }

    // --- The hook.

    fn slotOf(self: *Store, id: u64) Error!*Req {
        for (&self.reqs) |*r| {
            if (r.*) |*req| {
                if (req.id == id) return req;
            }
        }
        return error.UnknownRequest;
    }

    /// The hook, before a change of the guest's: copies the blocks the open delta has not, into
    /// the batch. The change may land when it is `released`; when `waiting`, after the batch's
    /// flush (`flushBatch`).
    pub fn submit(self: *Store, id: u64, kind: Kind, offset: u64, len: u64) Error!State {
        if (len == 0) return error.OutOfRange;
        const end = std.math.add(u64, offset, len) catch return error.OutOfRange;
        if (end > self.disk_blocks * block_size) return error.OutOfRange;
        if (self.paused) return error.Paused;
        for (self.reqs) |r| {
            if (r) |req| {
                if (req.id == id) return error.UnknownRequest;
            }
        }
        const slot = for (&self.reqs) |*r| {
            if (r.* == null) break r;
        } else return error.TooManyInFlight;
        var req: Req = .{
            .id = id,
            .kind = kind,
            .offset = offset,
            .len = len,
            .first = offset / block_size,
            .last = (end - 1) / block_size,
            .needs = 0,
            .state = .released,
        };
        if (self.open != null) {
            req.needs = try self.copyRange(req.first, req.last);
            req.state = if (req.needs > self.flushed) .waiting else .released;
        }
        slot.* = req;
        return req.state;
    }

    /// Copies blocks `first..=last` not yet in the open delta; returns the batch that must be
    /// flushed before a change to them lands, or 0.
    fn copyRange(self: *Store, first: u64, last: u64) Error!u64 {
        var needs: u64 = 0;
        var b = first;
        // Each step copies a run of up to a batch, or skips a block already copied.
        while (b <= last) {
            const o = if (self.open) |*open| open else return needs;
            if (o.copied.isSet(@intCast(b))) {
                if (o.unflushed.isSet(@intCast(b)) and !self.planted.no_batch_wait) needs = self.batch;
                b += 1;
                continue;
            }
            if (o.batch_blocks == batch_max) try self.flushBatch();
            var e = b;
            while (e < last and e + 1 - b < batch_max - o.batch_blocks and !o.copied.isSet(@intCast(e + 1))) e += 1;
            self.copyRun(b, e) catch |err| {
                self.failBatch();
                return err;
            };
            needs = self.batch;
            b = e + 1;
        }
        return needs;
    }

    /// Copies blocks `first..=last`, none yet copied, into the batch: data, then entries, then
    /// marks.
    fn copyRun(self: *Store, first: u64, last: u64) Error!void {
        const o = if (self.open) |*open| open else return;
        var block: [block_size]u8 = undefined;
        var entries: [batch_max * index.entry_size]u8 = undefined;
        const n: usize = @intCast(last - first + 1);
        if (n > batch_max) return error.OutOfRange;
        var data_off = o.data_off;
        for (0..n) |i| {
            const got = try self.s.pread(self.disk, &block, (first + i) * block_size);
            @memset(block[got..], 0);
            const off = if (index.isZero(&block)) index.zero else blk: {
                try self.s.pwrite(o.data, &block, data_off);
                data_off += block_size;
                break :blk data_off - block_size;
            };
            const e: index.Entry = .{ .batch = @truncate(self.batch), .block = first + i, .off = off, .data_crc = crc.of(&block) };
            entries[i * index.entry_size ..][0..index.entry_size].* = e.encode();
        }
        try self.s.pwrite(o.idx, entries[0 .. n * index.entry_size], o.idx_off);
        o.data_off = data_off;
        o.idx_off += n * index.entry_size;
        o.copied.setRangeValue(.{ .start = @intCast(first), .end = @intCast(last + 1) }, true);
        o.unflushed.setRangeValue(.{ .start = @intCast(first), .end = @intCast(last + 1) }, true);
        o.batch_blocks += @intCast(n);
        self.copies += n;
    }

    /// One `F_FULLFSYNC` of the open delta's data and one of its index, then every write waiting
    /// on the batch goes through.
    pub fn flushBatch(self: *Store) Error!void {
        const o = if (self.open) |*open| open else return;
        if (o.batch_blocks == 0 and !self.anyWaiting()) return;
        if (!self.planted.no_fence) {
            self.s.fullsync(o.data) catch |err| {
                self.failBatch();
                return err;
            };
            self.s.fullsync(o.idx) catch |err| {
                self.failBatch();
                return err;
            };
        }
        o.unflushed.unsetAll();
        o.batch_blocks = 0;
        o.batch_data_off = o.data_off;
        o.batch_idx_off = o.idx_off;
        self.flushed = self.batch;
        self.batch += 1;
        for (&self.reqs) |*r| {
            if (r.*) |*req| switch (req.state) {
                .waiting => if (req.needs <= self.flushed) {
                    req.state = .released;
                },
                .released, .failed => {},
            };
        }
    }

    fn anyWaiting(self: *const Store) bool {
        for (self.reqs) |r| {
            if (r) |req| switch (req.state) {
                .waiting => return true,
                .released, .failed => {},
            };
        }
        return false;
    }

    /// The batch could not be kept: its writes fail, none of its blocks counts as copied, and
    /// the computer pauses.
    fn failBatch(self: *Store) void {
        if (self.open) |*o| {
            var it = o.unflushed.iterator(.{});
            while (it.next()) |b| o.copied.unset(b);
            o.unflushed.unsetAll();
            o.batch_blocks = 0;
            // An entry of the failed batch that reaches the drive later names data the next
            // batch writes over: its CRC no longer matches, and a read skips it.
            o.data_off = o.batch_data_off;
            o.idx_off = o.batch_idx_off;
        }
        for (&self.reqs) |*r| {
            if (r.*) |*req| switch (req.state) {
                .waiting => req.state = .failed,
                .released, .failed => {},
            };
        }
        self.batch += 1;
        self.paused = true;
    }

    pub fn state(self: *Store, id: u64) Error!State {
        return (try self.slotOf(id)).state;
    }

    /// The guest's change lands on `disk.raw`: `bytes` for a write, zeros for the others. Only a
    /// released change lands.
    pub fn land(self: *Store, id: u64, bytes: []const u8) Error!void {
        const req = try self.slotOf(id);
        switch (req.state) {
            .released => {},
            .waiting, .failed => return error.NotReleased,
        }
        if (bytes.len != req.len) return error.OutOfRange;
        try self.s.pwrite(self.disk, bytes, req.offset);
        self.forget(id);
    }

    /// Forgets a change that failed or that the guest dropped.
    pub fn forget(self: *Store, id: u64) void {
        for (&self.reqs) |*r| {
            if (r.*) |req| {
                if (req.id == id) r.* = null;
            }
        }
    }

    pub fn inFlight(self: *const Store) usize {
        var n: usize = 0;
        for (self.reqs) |r| n += @intFromBool(r != null);
        return n;
    }

    pub fn unpause(self: *Store) void {
        self.paused = false;
    }

    // --- Moments.

    /// A checkpoint's moment: a new delta, made with `O_EXCL` and named durably, becomes the open
    /// one; the old bytes of every change in flight are copied into it and the change waits for
    /// its batch. The checkpoint is taken at the next `flushDisk`.
    pub fn moment(self: *Store, id: u64) Error!void {
        if (self.disk_unsure) return error.DiskUnsure;
        if (id <= self.newest) return error.Stale;
        if (self.moment_count == moments_max) return error.TooMany;
        // A chain reads at most `deltas_max` deltas: one more would keep the store from opening.
        const chain = try chain_mod.Chain.load(self.s);
        if (chain.delta_count >= chain_mod.deltas_max) return error.TooMany;
        try self.flushBatch();
        var nb: [io_mod.name_max]u8 = undefined;
        var nb2: [io_mod.name_max]u8 = undefined;
        const data_name = chain_mod.data_name(&nb, id);
        const idx_name = chain_mod.idx_name(&nb2, id);
        // A delta of a newer id that is not the open one belongs to a moment that failed.
        const left = (try self.s.exists(data_name)) or (try self.s.exists(idx_name));
        if (left) {
            try self.s.unlinkIfThere(idx_name);
            try self.s.unlinkIfThere(data_name);
            try self.s.syncDir();
        }
        const data = try self.s.create(data_name, true);
        var made_idx = false;
        errdefer {
            self.s.close(data);
            self.dropFailed(data_name, idx_name, made_idx);
        }
        const idx = try self.s.create(idx_name, true);
        made_idx = true;
        errdefer self.s.close(idx);
        try self.s.reserve(data, reserve_blocks * block_size);
        try self.s.syncDir();
        var copied = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        errdefer copied.deinit(self.gpa);
        const unflushed = try std.DynamicBitSetUnmanaged.initEmpty(self.gpa, @intCast(self.disk_blocks));
        self.closeOpen();
        self.open = .{ .id = id, .data = data, .idx = idx, .data_off = 0, .idx_off = 0, .copied = copied, .unflushed = unflushed };
        self.newest = id;
        self.moments[self.moment_count] = id;
        self.moment_count += 1;
        // The changes in flight land after the moment: their blocks' bytes at the moment go
        // into the new delta, and each waits for the batch that copies them. Every one waits
        // before any copy, so a copy that fails fails them all through `failBatch`: the
        // checkpoint still holds the disk at its moment, since none of them lands.
        for (&self.reqs) |*r| {
            const req = if (r.*) |*q| q else continue;
            switch (req.state) {
                .failed => continue,
                .waiting, .released => {
                    req.state = .waiting;
                    req.needs = self.batch;
                },
            }
        }
        for (&self.reqs) |*r| {
            const req = if (r.*) |*q| q else continue;
            switch (req.state) {
                .failed, .released => continue,
                .waiting => {},
            }
            const needs = self.copyRange(req.first, req.last) catch |err| switch (err) {
                error.Crashed => return err,
                else => continue,
            };
            // A batch filled during the copy was flushed and released the change: its later
            // blocks are in a newer batch, which it waits for.
            if (needs > self.flushed) {
                req.needs = needs;
                req.state = .waiting;
            }
        }
    }

    fn dropFailed(self: *Store, data_name: []const u8, idx_name: []const u8, made_idx: bool) void {
        if (made_idx) self.s.unlinkIfThere(idx_name) catch return;
        self.s.unlinkIfThere(data_name) catch return;
        self.s.syncDir() catch return;
    }

    /// `F_FULLFSYNC` of `disk.raw`, as the moments need and as a guest's flush asks
    /// (`sync = full`). Returns the moments it takes. A flush that fails pauses the computer.
    pub fn flushDisk(self: *Store) Error![]const u64 {
        self.s.fullsync(self.disk) catch |err| {
            // A failed flush may drop the pages it was to write, and no later flush writes
            // them: a moment waiting on it is never taken.
            self.paused = true;
            self.disk_unsure = true;
            self.moment_count = 0;
            return err;
        };
        const n = self.moment_count;
        @memcpy(self.taken[0..n], self.moments[0..n]);
        self.moment_count = 0;
        return self.taken[0..n];
    }
};

const testing = std.testing;

/// A folder with a disk of `blocks` blocks, each filled with its number, on the drive.
pub fn testDisk(sim: *io_mod.SimStorageIo, blocks: u64) !void {
    const s = sim.storage();
    const h = try s.create(chain_mod.disk_name, true);
    defer s.close(h);
    var block: [block_size]u8 = undefined;
    for (0..blocks) |b| {
        @memset(&block, @intCast(b + 1));
        try s.pwrite(h, &block, b * block_size);
    }
    try s.fullsync(h);
    try s.syncDir();
}

test "a checkpoint holds the disk at its moment, through a batch and its flush" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 8);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    const before = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(before);
    try store.moment(1);
    try testing.expectEqualSlices(u64, &.{1}, try store.flushDisk());
    const new: [2 * block_size]u8 = @splat(0xEE);
    try testing.expectEqual(State.waiting, try store.submit(10, .write, block_size, 2 * block_size));
    try testing.expectError(error.NotReleased, store.land(10, &new));
    // A second change to a block copied in the batch waits for that batch.
    try testing.expectEqual(State.waiting, try store.submit(11, .discard, 2 * block_size, block_size));
    try store.flushBatch();
    try testing.expectEqual(State.released, try store.state(11));
    try store.land(10, &new);
    try store.land(11, &@as([block_size]u8, @splat(0)));
    // A block copied and flushed lets a change through at once.
    try testing.expectEqual(State.released, try store.submit(12, .write, block_size, block_size));
    store.forget(12);
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 8, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, before, image);
}

test "a full volume fails the change, marks nothing copied and pauses" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .no_space };
    try testing.expectEqual(State.waiting, try store.submit(1, .write, 0, block_size));
    try testing.expectError(error.NoSpace, store.flushBatch());
    try testing.expectEqual(State.failed, try store.state(1));
    try testing.expect(store.paused);
    try testing.expectError(error.Paused, store.submit(2, .write, 0, block_size));
    store.forget(1);
    store.unpause();
    try testing.expectEqual(State.waiting, try store.submit(2, .write, 0, block_size));
}

test "moments only move forward, and a moment copies the change in flight" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(2);
    try testing.expectError(error.Stale, store.moment(2));
    try testing.expectError(error.Stale, store.moment(1));
    try testing.expectEqual(State.waiting, try store.submit(5, .write, 0, block_size));
    try store.flushBatch();
    try testing.expectEqual(State.released, try store.state(5));
    const before = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(before);
    try store.moment(3);
    try testing.expectEqual(State.waiting, try store.state(5));
    try store.flushBatch();
    try store.land(5, &@as([block_size]u8, @splat(0x55)));
    try testing.expectEqualSlices(u64, &.{ 2, 3 }, try store.flushDisk());
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 3, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, before, image);
}

test "a store reopened after a crash keeps its copies and removes the empty delta of a dropped checkpoint" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        try store.moment(2);
        _ = try store.submit(1, .write, 0, block_size);
        try store.flushBatch();
        try store.land(1, &@as([block_size]u8, @splat(0x77)));
        _ = try store.flushDisk();
        sim.crashAs(.lose_all);
    }
    sim.restart();
    // Checkpoint 1 was dropped since: its empty delta goes.
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{2} });
    defer store.deinit();
    try testing.expectEqual(@as(?u64, 2), store.openId());
    var nb: [io_mod.name_max]u8 = undefined;
    try testing.expect(!try sim.storage().exists(chain_mod.idx_name(&nb, 1)));
    try testing.expectEqual(State.released, try store.submit(9, .write, 0, block_size));
}

test "a moment never taken leaves no delta that blocks it being made again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        // Moment 2 is made, and the helper dies before the flush that would take it.
        try store.moment(2);
    }
    sim.crashAs(.lose_all);
    sim.restart();
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
    defer store.deinit();
    try store.moment(2);
    try testing.expectEqualSlices(u64, &.{2}, try store.flushDisk());
}

test "moments stop cleanly at the most deltas a chain reads, and the store opens again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 2);
    var kept: std.ArrayList(u64) = .empty;
    defer kept.deinit(testing.allocator);
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        for (1..chain_mod.deltas_max + 8) |id| {
            store.moment(id) catch |err| switch (err) {
                error.TooMany => continue,
                else => return err,
            };
            _ = try store.flushDisk();
            try kept.append(testing.allocator, id);
        }
    }
    try testing.expectEqual(@as(usize, chain_mod.deltas_max), kept.items.len);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = kept.items });
    store.deinit();
}

test "batches that fail again and again do not grow the index past what a read accepts" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 2);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    const one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
    defer testing.allocator.free(one);
    for (0..100) |i| {
        _ = try store.submit(i, .write, 0, block_size);
        sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .no_space };
        try testing.expectError(error.NoSpace, store.flushBatch());
        store.forget(i);
        store.unpause();
    }
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 2, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
}

test "after a flush of the disk drops its pages, no moment is taken until the helper starts again" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    _ = try store.submit(1, .write, 0, block_size);
    try store.flushBatch();
    try store.land(1, &@as([block_size]u8, @splat(0x77)));
    try store.moment(2);
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.fullsync)] + 1, .op = .fullsync, .effect = .fail_dropping };
    try testing.expectError(error.NoSpace, store.flushDisk());
    store.unpause();
    try testing.expectEqual(@as(usize, 0), (try store.flushDisk()).len);
    try testing.expectError(error.DiskUnsure, store.moment(3));
}

test "a moment never taken that holds copies is folded into the older delta at the start" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testDisk(&sim, 4);
    var one: []u8 = undefined;
    {
        var store = try Store.init(testing.allocator, sim.storage(), .{}, .{});
        defer store.deinit();
        try store.moment(1);
        _ = try store.flushDisk();
        one = try testing.allocator.dupe(u8, sim.contents(chain_mod.disk_name).?);
        try store.moment(2);
        _ = try store.submit(1, .write, 0, block_size);
        try store.flushBatch();
        try store.land(1, &@as([block_size]u8, @splat(0x55)));
        // The disk's flush lands; the helper dies before it reports moment 2 taken.
        try sim.storage().fullsync(store.disk);
    }
    defer testing.allocator.free(one);
    sim.crashAs(.lose_all);
    sim.restart();
    var store = try Store.init(testing.allocator, sim.storage(), .{}, .{ .kept = &.{1} });
    defer store.deinit();
    const image = try chain_mod.readImage(testing.allocator, sim.storage(), 1, 4, false);
    defer testing.allocator.free(image);
    try testing.expectEqualSlices(u8, one, image);
    try store.moment(2);
    try testing.expectEqualSlices(u64, &.{2}, try store.flushDisk());
}
