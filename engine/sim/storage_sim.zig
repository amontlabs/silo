//! The storage's simulator (`zig build storage-sim`): the helper's delta store, restores, forks
//! and thinning on a simulated machine, against the rules of the trial `SiloCheckpoints` and the
//! login rules of `SiloLoginIsolation` (`checkpoints-taken-on-their-own`, "Protocol model").
//!
//! A guest runs ext4 with a journal on the disk: it writes files, renews a login token into a
//! new block and frees the old one, quotes the token in a transcript, discards and zeroes blocks,
//! commits its metadata through the journal and checkpoints it in place, and flushes. Its writes
//! go through the hook, two in flight at most. The engine takes moments, flushes the disk, drops
//! checkpoints, restores, forks and forks forks, one step at a time; the page cache writes single
//! blocks of the disk and of the deltas out on its own (`WbLive`, `WbEnt`).
//!
//! After every step it checks:
//!
//! - `checkpoints_read_back_as_taken`: every checkpoint taken and kept reads back as the disk at
//!   its moment (`CheckpointsImmutable`, `CrashImage`, `DiscardSafe`, `ThinningPreservesKept`);
//! - `restored_disk_is_the_checkpoint` (`RestoreExact`) and `restore_swaps_only_after_its_save`
//!   (`PreRestoreSaveHolds`, `NoBootOnHalfRestore`, `RNoSpace`, `RNoSpaceLate`);
//! - `fork_holds_no_login_of_main` and `fork_holds_its_source` for forks recorded made, and the
//!   same for grandchildren (`ForkDiskClean`, `ForkIsolation`, `GrandchildDiskClean`,
//!   `GrandchildIsolation`);
//! - `operations_succeed_without_faults`: with no fault, every moment is taken at the next flush,
//!   and every restore, fork and drop succeeds (`*SucceedsIfNoFault`).
//!
//! One scripted history meets every case of the table; it is struck at every call by each crash
//! (`lose_all`, `keep_first`, `zero_fill`, `out_of_order`) and by a full volume. After a crash the
//! helper starts again (`HRestart`, `RRecover`, `KRecover`, `TRecover`), every law is checked on
//! the drive's bytes, and one more checkpoint is taken and read. Random histories follow, over a
//! range of seeds, each struck at a random call or not at all. Then each planted fault must be
//! caught.

const std = @import("std");
const storage = @import("storage");

const io = storage.io;
const chain = storage.chain;
const image = storage.image;
const fork = storage.fork;
const Store = storage.Store;
const Planted = storage.Planted;
const Kind = storage.delta.Kind;

const bs = image.block_size;
const disk_blocks = 48;
const token = "SILOTOKEN-";
const tokens = [_][]const u8{token};
const login_ino = image.first_ino;
const transcript_ino = image.first_ino + 1;
const inflight_max = 2;

pub const Law = enum {
    checkpoints_read_back_as_taken,
    restored_disk_is_the_checkpoint,
    restore_swaps_only_after_its_save,
    fork_holds_no_login_of_main,
    fork_holds_its_source,
    grandchild_holds_no_login_of_main,
    grandchild_holds_its_source,
    operations_succeed_without_faults,
    helper_starts_after_a_crash,
};

pub const Violation = struct {
    law: Law,
    step: u64,
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Violation) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Fault = enum { none, no_fence, no_batch_wait, no_scrub, scrub_before_apply, grandchild_from_unmade, skip_crc };

fn plantedOf(f: Fault) Planted {
    return switch (f) {
        .none => .{},
        .no_fence => .{ .no_fence = true },
        .no_batch_wait => .{ .no_batch_wait = true },
        .no_scrub => .{ .no_scrub = true },
        .scrub_before_apply => .{ .scrub_before_apply = true },
        .grandchild_from_unmade => .{ .grandchild_from_unmade = true },
        .skip_crc => .{ .skip_crc = true },
    };
}

/// The laws a planted fault must break.
fn catchers(f: Fault) []const Law {
    return switch (f) {
        .none => &.{},
        .no_fence, .no_batch_wait, .skip_crc => &.{.checkpoints_read_back_as_taken},
        .no_scrub, .scrub_before_apply => &.{ .fork_holds_no_login_of_main, .grandchild_holds_no_login_of_main },
        .grandchild_from_unmade => &.{ .grandchild_holds_no_login_of_main, .grandchild_holds_its_source },
    };
}

const Action = enum {
    write,
    write_same_twice,
    renew,
    transcript,
    discard,
    zeroes,
    commit_meta,
    checkpoint_meta,
    submit,
    land,
    flush_batch,
    guest_flush,
    moment,
    thin,
    restore,
    fork_start,
    fork_step,
    grandchild_start,
    writeback_live,
    writeback_delta,
    unpause,
};

const Ckpt = struct { id: u64, image: []u8 };
const Out = struct { kind: Kind, block: u64, bytes: []u8 };
const InFlight = struct { id: u64, bytes: []u8 };
const ForkRec = struct {
    id: u64,
    parent: ?u64,
    /// The checkpoint it reads, kept until it is made or fails.
    pin: ?u64,
    job: ?fork.Job,
    made: bool = false,
    source: []u8,
    expected: ?[]u8 = null,
};

const Crashed = error{Crashed};

const World = struct {
    a: std.mem.Allocator,
    sim: io.SimStorageIo,
    store: ?Store = null,
    fault: Fault,
    prng: std.Random.DefaultPrng,
    step_n: u64 = 0,
    violation: ?Violation = null,
    // The guest.
    logical: []u8,
    want: []u8,
    check_buf: []u8,
    check_done: std.DynamicBitSetUnmanaged,
    journal: image.Journal = .{},
    dirty: std.ArrayList(u64) = .empty,
    committed: std.ArrayList(u64) = .empty,
    login_block: u64 = image.first_data,
    login_ver: u32 = 1,
    transcript_block: u64 = image.first_data + 1,
    outbox: std.ArrayList(Out) = .empty,
    inflight: std.ArrayList(InFlight) = .empty,
    next_req: u64 = 1,
    // The engine.
    next_id: u64 = 1,
    pending: std.ArrayList(Ckpt) = .empty,
    kept: std.ArrayList(Ckpt) = .empty,
    dropping: ?u64 = null,
    restoring: ?struct { target: Ckpt, save: Ckpt } = null,
    forks: std.ArrayList(ForkRec) = .empty,
    next_fork: u64 = 1,

    /// Made in place: the store holds a pointer to the world's machine.
    fn init(w: *World, a: std.mem.Allocator, seed: u64, fault: Fault) !void {
        w.* = .{
            .a = a,
            .sim = io.SimStorageIo.init(a, seed ^ 0x5157),
            .fault = fault,
            .prng = .init(seed),
            .logical = try a.alloc(u8, disk_blocks * bs),
            .want = try a.alloc(u8, disk_blocks * bs),
            .check_buf = try a.alloc(u8, disk_blocks * bs),
            .check_done = try std.DynamicBitSetUnmanaged.initEmpty(a, disk_blocks),
        };
        try image.format(w.logical, true);
        // The login file and the transcript, made at the start.
        image.writeInode(w.logical, login_ino, 0x8180, bs, 1, w.login_block, 1, 1);
        image.writeInode(w.logical, transcript_ino, 0x8180, bs, 1, w.transcript_block, 1, 1);
        image.setInodeUsed(w.logical, login_ino, true);
        image.setInodeUsed(w.logical, transcript_ino, true);
        image.setBlockUsed(w.logical, w.login_block, true);
        image.setBlockUsed(w.logical, w.transcript_block, true);
        try image.addEntry(w.logical, image.root_block, login_ino, "login.json", 1);
        try image.addEntry(w.logical, image.root_block, transcript_ino, "transcript.jsonl", 1);
        w.putToken(w.logical, w.login_block, 100);
        w.putToken(w.logical, w.transcript_block, 300);
        @memcpy(w.want, w.logical);
        try w.sim.writeDurable(chain.disk_name, w.want);
        w.store = try Store.init(a, w.sim.storage(), plantedOf(fault), .{});
    }

    fn blk(buf: []u8, b: u64) *[bs]u8 {
        return buf[@intCast(b * bs)..][0..bs];
    }

    fn putToken(w: *World, buf: []u8, b: u64, at: usize) void {
        var t: [40]u8 = undefined;
        const s = std.fmt.bufPrint(&t, "{s}v{d:0>4}-{x:0>8}", .{ token, w.login_ver, w.prng.random().int(u32) }) catch unreachable;
        @memcpy(blk(buf, b)[at..][0..s.len], s);
    }

    fn fail(w: *World, law: Law, comptime fmt: []const u8, args: anytype) void {
        if (w.violation != null) return;
        var v: Violation = .{ .law = law, .step = w.step_n };
        const s = std.fmt.bufPrint(&v.buf, fmt, args) catch v.buf[0..0];
        v.len = s.len;
        w.violation = v;
    }

    fn st(w: *World) *Store {
        return &w.store.?;
    }

    /// An error of an operation: a crash stops the history; anything else breaks the progress
    /// law unless a fault struck.
    fn opFailed(w: *World, what: []const u8, err: anyerror) Crashed!void {
        if (err == error.Crashed) return error.Crashed;
        if (!w.sim.struck) w.fail(.operations_succeed_without_faults, "{s} failed with {s} and no fault struck", .{ what, @errorName(err) });
    }

    // --- The guest.

    fn queue(w: *World, kind: Kind, b: u64) !void {
        const bytes = try w.a.dupe(u8, blk(w.want, b));
        try w.outbox.append(w.a, .{ .kind = kind, .block = b, .bytes = bytes });
    }

    fn freeData(w: *World) ?u64 {
        const n = disk_blocks - image.first_data;
        const start = w.prng.random().uintLessThan(u64, n);
        for (0..n) |i| {
            const b = image.first_data + (start + i) % n;
            if (!image.blockUsed(w.logical, b)) return b;
        }
        return null;
    }

    fn markDirty(w: *World, b: u64) !void {
        for (w.dirty.items) |d| if (d == b) return;
        try w.dirty.append(w.a, b);
    }

    fn write(w: *World, twice: bool) !void {
        const b = w.freeData() orelse return;
        image.setBlockUsed(w.logical, b, true);
        try w.markDirty(image.bbitmap_block);
        w.prng.random().bytes(blk(w.want, b));
        try w.queue(.write, b);
        if (!twice) return;
        w.prng.random().bytes(blk(w.want, b));
        try w.queue(.write, b);
    }

    /// The login is renewed: the new token goes into a new block, the inode points at it, and the
    /// old block is freed with the old token in it.
    fn renew(w: *World) !void {
        const nb = w.freeData() orelse return;
        w.login_ver += 1;
        @memset(blk(w.want, nb), 0);
        w.putToken(w.want, nb, 100);
        try w.queue(.write, nb);
        image.setBlockUsed(w.logical, nb, true);
        image.setBlockUsed(w.logical, w.login_block, false);
        image.writeInode(w.logical, login_ino, 0x8180, bs, 1, nb, 1, 1);
        w.login_block = nb;
        try w.markDirty(image.bbitmap_block);
        try w.markDirty(image.inodeBlock(login_ino));
    }

    fn transcript(w: *World) !void {
        w.prng.random().bytes(blk(w.want, w.transcript_block));
        w.putToken(w.want, w.transcript_block, 300);
        try w.queue(.write, w.transcript_block);
    }

    fn discard(w: *World, kind: Kind) !void {
        const b = w.freeData() orelse return;
        @memset(blk(w.want, b), 0);
        try w.queue(kind, b);
    }

    fn commitMeta(w: *World) !void {
        if (w.dirty.items.len == 0) return;
        var touched: std.ArrayList(u64) = .empty;
        w.journal.commit(w.logical, w.want, w.dirty.items, &touched, w.a) catch |err| switch (err) {
            error.JournalFull => return w.checkpointMeta(),
            else => return err,
        };
        for (w.dirty.items) |d| {
            for (w.committed.items) |c| {
                if (c == d) break;
            } else try w.committed.append(w.a, d);
        }
        w.dirty.clearRetainingCapacity();
        for (touched.items) |t| try w.queue(.write, t);
    }

    fn checkpointMeta(w: *World) !void {
        var touched: std.ArrayList(u64) = .empty;
        try w.journal.checkpoint(w.logical, w.want, w.committed.items, &touched, w.a);
        w.committed.clearRetainingCapacity();
        for (touched.items) |t| try w.queue(.write, t);
    }

    fn submit(w: *World) !void {
        if (w.outbox.items.len == 0 or w.inflight.items.len >= inflight_max) return;
        const o = w.outbox.orderedRemove(0);
        const id = w.next_req;
        w.next_req += 1;
        _ = w.st().submit(id, o.kind, o.block * bs, bs) catch |err| switch (err) {
            error.Crashed => return error.Crashed,
            // The guest's write fails: ext4 would see an I/O error.
            error.Paused, error.NoSpace => return,
            else => return w.opFailed("a guest write", err),
        };
        if (o.kind != .write) @memset(o.bytes, 0);
        try w.inflight.append(w.a, .{ .id = id, .bytes = o.bytes });
    }

    fn land(w: *World) !void {
        var i: usize = 0;
        while (i < w.inflight.items.len) {
            const f = w.inflight.items[i];
            const state = w.st().state(f.id) catch {
                _ = w.inflight.orderedRemove(i);
                continue;
            };
            switch (state) {
                .waiting => i += 1,
                .failed => {
                    w.st().forget(f.id);
                    _ = w.inflight.orderedRemove(i);
                },
                .released => {
                    w.st().land(f.id, f.bytes) catch |err| switch (err) {
                        error.Crashed => return error.Crashed,
                        else => w.st().forget(f.id),
                    };
                    _ = w.inflight.orderedRemove(i);
                },
            }
        }
    }

    fn flushBatch(w: *World) !void {
        w.st().flushBatch() catch |err| switch (err) {
            error.Crashed => return error.Crashed,
            error.NoSpace => {},
            else => return w.opFailed("a batch flush", err),
        };
    }

    fn guestFlush(w: *World) !void {
        const taken = w.st().flushDisk() catch |err| switch (err) {
            error.Crashed => return error.Crashed,
            // The pages the flush dropped are never written: no moment waiting on it is taken.
            error.NoSpace => {
                w.pending.clearRetainingCapacity();
                return;
            },
            else => return w.opFailed("a flush of the disk", err),
        };
        for (taken) |id| {
            for (w.pending.items, 0..) |p, i| {
                if (p.id != id) continue;
                try w.kept.append(w.a, p);
                _ = w.pending.orderedRemove(i);
                break;
            }
        }
        // `CheckpointSucceedsIfNoFault`: a flush that succeeds takes every moment before it.
        if (w.pending.items.len != 0) w.fail(.operations_succeed_without_faults, "moment {d} was not taken by a flush that succeeded", .{w.pending.items[0].id});
    }

    fn liveImage(w: *World) ![]u8 {
        return w.a.dupe(u8, w.sim.contents(chain.disk_name) orelse return error.NoDisk);
    }

    // --- The engine.

    fn moment(w: *World) !void {
        const id = w.next_id;
        w.next_id += 1;
        const img = try w.liveImage();
        w.st().moment(id) catch |err| switch (err) {
            error.Crashed => return error.Crashed,
            error.NoSpace, error.Paused, error.DiskUnsure => return,
            else => return w.opFailed("a moment", err),
        };
        try w.pending.append(w.a, .{ .id = id, .image = img });
    }

    fn pinned(w: *const World, id: u64) bool {
        for (w.forks.items) |f| {
            const p = f.pin orelse continue;
            if (p == id and f.job != null) return true;
        }
        return false;
    }

    fn thin(w: *World) !void {
        if (w.dropping) |id| return w.drop(id);
        if (w.kept.items.len < 3) return;
        const open = w.st().openId();
        const start = w.prng.random().uintLessThan(usize, w.kept.items.len);
        const pick = for (0..w.kept.items.len) |k| {
            const i = (start + k) % w.kept.items.len;
            const id = w.kept.items[i].id;
            if (open) |o| if (id >= o) continue;
            if (w.pinned(id)) continue;
            break i;
        } else return;
        const c = w.kept.orderedRemove(pick);
        w.dropping = c.id;
        return w.drop(c.id);
    }

    fn drop(w: *World, id: u64) !void {
        storage.thin.drop(w.st(), id) catch |err| switch (err) {
            error.Crashed => return error.Crashed,
            else => return w.opFailed("a drop", err),
        };
        w.dropping = null;
        // `ThinSucceedsIfNoFault`: the dropped checkpoint's delta is gone.
        var nb: [io.name_max]u8 = undefined;
        if (w.sim.contents(chain.idx_name(&nb, id)) != null or w.sim.contents(chain.data_name(&nb, id)) != null)
            w.fail(.operations_succeed_without_faults, "the drop of {d} left its delta", .{id});
    }

    fn keptImage(w: *const World, id: u64) ?[]u8 {
        for (w.kept.items) |c| if (c.id == id) return c.image;
        return null;
    }

    fn restore(w: *World) !void {
        if (w.kept.items.len == 0) return;
        // The computer stops: its writes in flight land or fail, and it writes nothing more.
        try w.flushBatch();
        try w.land();
        for (w.inflight.items) |f| w.st().forget(f.id);
        w.inflight.clearRetainingCapacity();
        w.outbox.clearRetainingCapacity();
        w.st().unpause();
        const target = w.kept.items[w.prng.random().uintLessThan(usize, w.kept.items.len)];
        const save_id = w.next_id;
        w.next_id += 1;
        const save_img = try w.liveImage();
        w.st().moment(save_id) catch |err| switch (err) {
            error.Crashed => return error.Crashed,
            else => return w.opFailed("the save's moment", err),
        };
        try w.pending.append(w.a, .{ .id = save_id, .image = save_img });
        try w.guestFlush();
        if (w.keptImage(save_id) == null) return;
        w.restoring = .{ .target = target, .save = .{ .id = save_id, .image = save_img } };
        storage.restore.run(w.st(), target.id, save_id) catch |err| switch (err) {
            error.Crashed => return error.Crashed,
            // Committed: the engine ends the swap before the computer starts.
            error.Unfinished => storage.restore.finish(w.st()) catch |e| switch (e) {
                error.Crashed => return error.Crashed,
                else => return w.opFailed("the end of a restore", e),
            },
            else => {
                w.restoring = null;
                const live = w.sim.contents(chain.disk_name) orelse "";
                if (!std.mem.eql(u8, live, save_img)) w.fail(.restore_swaps_only_after_its_save, "the restore of {d} failed with {s} and the live disk is not its save {d}", .{ target.id, @errorName(err), save_id });
                return w.opFailed("a restore", err);
            },
        };
        w.restoring = null;
        const live = w.sim.contents(chain.disk_name) orelse "";
        if (!std.mem.eql(u8, live, target.image)) {
            w.fail(.restored_disk_is_the_checkpoint, "the disk restored to {d} differs from it", .{target.id});
            return;
        }
        try w.booted(target.image);
    }

    /// The guest boots on `disk`: its view starts again from it.
    fn booted(w: *World, disk: []const u8) !void {
        @memcpy(w.want, disk);
        @memcpy(w.logical, disk);
        w.dirty.clearRetainingCapacity();
        w.committed.clearRetainingCapacity();
        const s = image.Journal.super(w.want);
        w.journal = .{ .seq = if (s) |j| j.sequence +% 7 else 1 };
        // Its ext4 recovers a journal left full; from here on its view takes the journal as
        // empty.
        if (s) |j| {
            if (j.start != 0) {
                std.mem.writeInt(u32, blk(w.want, image.journal_block)[0x1C..0x20], 0, .big);
                std.mem.writeInt(u32, blk(w.want, image.journal_block)[0x18..0x1C], w.journal.seq, .big);
                try w.queue(.write, image.journal_block);
            }
        }
        // The login block its inode names now.
        const at = image.inodeBlock(login_ino) * bs + (login_ino - 1) % (bs / image.inode_size) * image.inode_size;
        w.login_block = std.mem.readInt(u32, w.logical[at + 40 + 20 ..][0..4], .little);
    }

    fn forkStart(w: *World) !void {
        if (w.kept.items.len == 0) return;
        const c = w.kept.items[w.prng.random().uintLessThan(usize, w.kept.items.len)];
        const id = w.next_fork;
        w.next_fork += 1;
        const job = fork.Job.start(w.st(), .{ .checkpoint = c.id }, id, &tokens) catch |err| return w.opFailed("a fork's start", err);
        try w.forks.append(w.a, .{ .id = id, .parent = null, .pin = c.id, .job = job, .source = c.image });
    }

    fn grandchildStart(w: *World) !void {
        if (w.forks.items.len == 0) return;
        const parent = w.forks.items[w.prng.random().uintLessThan(usize, w.forks.items.len)];
        if (parent.parent != null) return;
        // The engine starts a fork of a fork only from one it recorded made; it tries one of a
        // parent still being made to see it refused, and the planted fault lets it through.
        if (!parent.made and parent.job == null) return;
        const id = w.next_fork;
        w.next_fork += 1;
        var job = fork.Job.start(w.st(), .{ .fork = parent.id }, id, &tokens) catch |err| return w.opFailed("a grandchild's start", err);
        var nb: [io.name_max]u8 = undefined;
        const src = if (parent.made) try w.a.dupe(u8, w.sim.contents(chain.fork_raw(&nb, parent.id)) orelse "") else parent.source;
        // A grandchild runs to its end at once, while its parent may still be half made.
        for (0..8) |_| {
            if (job.isMade()) break;
            job.advance(w.st()) catch |err| switch (err) {
                error.Crashed => return error.Crashed,
                error.ParentNotMade => {
                    if (parent.made) return w.opFailed("a grandchild of a made fork", err);
                    return;
                },
                else => return w.opFailed("a grandchild", err),
            };
        }
        try w.forks.append(w.a, .{ .id = id, .parent = parent.id, .pin = null, .job = null, .made = true, .source = src });
    }

    fn forkStep(w: *World) !void {
        for (w.forks.items) |*f| {
            if (f.job) |*job| {
                job.advance(w.st()) catch |err| switch (err) {
                    error.Crashed => return error.Crashed,
                    else => {
                        f.job = null;
                        return w.opFailed("a fork", err);
                    },
                };
                if (job.isMade()) {
                    f.made = true;
                    f.job = null;
                }
                return;
            }
        }
    }

    // --- The laws.

    fn check(w: *World) void {
        w.sim.quiet = true;
        defer w.sim.quiet = false;
        for (w.kept.items) |c| {
            chain.readImageInto(w.sim.storage(), c.id, disk_blocks, w.check_buf, &w.check_done, plantedOf(w.fault).skip_crc) catch |err| {
                w.fail(.checkpoints_read_back_as_taken, "checkpoint {d} does not read: {s}", .{ c.id, @errorName(err) });
                return;
            };
            if (!std.mem.eql(u8, w.check_buf, c.image)) {
                const at = std.mem.indexOfDiff(u8, w.check_buf, c.image) orelse 0;
                w.fail(.checkpoints_read_back_as_taken, "checkpoint {d} reads other bytes at block {d}", .{ c.id, at / bs });
                return;
            }
        }
        var nb: [io.name_max]u8 = undefined;
        for (w.forks.items) |*f| {
            if (!f.made) continue;
            const grand = f.parent != null;
            const isolation: Law = if (grand) .grandchild_holds_its_source else .fork_holds_its_source;
            const clean: Law = if (grand) .grandchild_holds_no_login_of_main else .fork_holds_no_login_of_main;
            const disk = w.sim.contents(chain.fork_raw(&nb, f.id)) orelse {
                w.fail(isolation, "fork {d} recorded made has no disk", .{f.id});
                return;
            };
            if (storage.scrub.holdsToken(disk, &tokens)) {
                w.fail(clean, "fork {d} holds a token of main", .{f.id});
                return;
            }
            if (disk.len != f.source.len) {
                w.fail(isolation, "fork {d} is {d} bytes, its source {d}", .{ f.id, disk.len, f.source.len });
                return;
            }
            // The whole disk is its source's, as the scrub's rules make it.
            const want = f.expected orelse blk: {
                const made_want = expectedFork(w.a, f.source) catch |err| {
                    w.fail(isolation, "fork {d}'s source does not read: {s}", .{ f.id, @errorName(err) });
                    return;
                };
                f.expected = made_want;
                break :blk made_want;
            };
            if (std.mem.indexOfDiff(u8, disk, want)) |at| {
                w.fail(isolation, "fork {d}'s block {d} is not its source's", .{ f.id, at / bs });
                return;
            }
        }
    }

    /// The page cache writes out one change of any delta, the open one or an older one a drop
    /// merges into, or of a fork being made.
    fn writebackAny(w: *World) void {
        var names: [64]io.Name = undefined;
        var n: usize = 0;
        for (w.sim.entries.items) |e| {
            const name = e.name.slice();
            const delta_file = std.mem.startsWith(u8, name, "ckpt-");
            const fork_file = std.mem.startsWith(u8, name, "fork-") and std.mem.endsWith(u8, name, ".tmp");
            if (!delta_file and !fork_file) continue;
            if (n == names.len) break;
            names[n] = e.name;
            n += 1;
        }
        if (n == 0) return;
        w.sim.writeback(names[w.prng.random().uintLessThan(usize, n)].slice());
    }

    fn act(w: *World, a: Action) !void {
        w.step_n += 1;
        switch (a) {
            .write => try w.write(false),
            .write_same_twice => try w.write(true),
            .renew => try w.renew(),
            .transcript => try w.transcript(),
            .discard => try w.discard(.discard),
            .zeroes => try w.discard(.write_zeroes),
            .commit_meta => try w.commitMeta(),
            .checkpoint_meta => try w.checkpointMeta(),
            .submit => try w.submit(),
            .land => try w.land(),
            .flush_batch => try w.flushBatch(),
            .guest_flush => try w.guestFlush(),
            .moment => try w.moment(),
            .thin => try w.thin(),
            .restore => try w.restore(),
            .fork_start => try w.forkStart(),
            .fork_step => try w.forkStep(),
            .grandchild_start => try w.grandchildStart(),
            .writeback_live => w.sim.writeback(chain.disk_name),
            .writeback_delta => w.writebackAny(),
            .unpause => w.st().unpause(),
        }
        // A crash inside a cleanup that cannot fail its caller, as a failed moment's removal of
        // its files, stops the machine all the same.
        if (w.sim.crashed) return error.Crashed;
        if (w.violation == null) w.check();
    }

    /// After a crash: the helper starts again on the drive's bytes with what the engine's catalog
    /// says, the engine settles what was under way, every law is checked, one more checkpoint is
    /// taken and read, and the guest boots on the drive's disk. The history then goes on.
    fn recover(w: *World) !void {
        w.sim.restart();
        w.store = null;
        w.inflight.clearRetainingCapacity();
        w.outbox.clearRetainingCapacity();
        // Moments not yet taken are never taken.
        w.pending.clearRetainingCapacity();
        var kept: std.ArrayList(u64) = .empty;
        for (w.kept.items) |c| try kept.append(w.a, c.id);
        var made: std.ArrayList(u64) = .empty;
        for (w.forks.items) |f| if (f.made) try made.append(w.a, f.id);
        const started = storage.startup(w.a, w.sim.storage(), plantedOf(w.fault), .{ .kept = kept.items, .forks_made = made.items }) catch |err| {
            w.fail(.helper_starts_after_a_crash, "the helper does not start: {s}", .{@errorName(err)});
            return;
        };
        w.store = started.store;
        const live_now = w.sim.contents(chain.disk_name) orelse "";
        if (w.restoring) |r| {
            // `RRecover`: the start says which disk is live, and it is that one.
            const done = started.restored != null or (storage.restore.finished(w.sim.storage(), r.save.id) catch false);
            const want = if (done) r.target.image else r.save.image;
            if (!std.mem.eql(u8, live_now, want)) {
                w.fail(.restore_swaps_only_after_its_save, "a restore struck by a crash: the start says {s}, and the live disk is not that", .{if (done) "finished" else "not done"});
                return;
            }
            w.restoring = null;
        } else if (started.restored != null) {
            w.fail(.restore_swaps_only_after_its_save, "the start finished a restore no one ran", .{});
            return;
        }
        for (w.forks.items) |*f| {
            if (f.made) continue;
            f.job = null;
            // `KRecover`: a fork not recorded made leaves nothing.
            var tb: [io.name_max]u8 = undefined;
            var rb: [io.name_max]u8 = undefined;
            if (w.sim.contents(chain.fork_tmp(&tb, f.id)) != null or w.sim.contents(chain.fork_raw(&rb, f.id)) != null) {
                w.fail(.fork_holds_its_source, "fork {d}, never made, left a disk after the start", .{f.id});
                return;
            }
        }
        w.checkOrphans(kept.items);
        if (w.violation != null) return;
        w.check();
        if (w.violation != null) return;
        const live = try w.liveImage();
        const id = w.next_id;
        w.next_id += 1;
        w.st().moment(id) catch |err| {
            w.fail(.helper_starts_after_a_crash, "no moment after the start: {s}", .{@errorName(err)});
            return;
        };
        const taken = w.st().flushDisk() catch |err| {
            w.fail(.helper_starts_after_a_crash, "no flush after the start: {s}", .{@errorName(err)});
            return;
        };
        if (taken.len != 1) w.fail(.operations_succeed_without_faults, "the moment after the start was not taken", .{});
        try w.kept.append(w.a, .{ .id = id, .image = live });
        // `TRecover`: a drop under way resumes once a newer moment is open, since the crash may
        // have left the dropped checkpoint's delta the newest.
        if (w.dropping) |drop_id| {
            storage.thin.drop(w.st(), drop_id) catch |err| {
                w.fail(.helper_starts_after_a_crash, "the drop of {d} does not resume: {s}", .{ drop_id, @errorName(err) });
                return;
            };
            w.dropping = null;
        }
        w.check();
        try w.booted(live);
        // From here the machine runs with no fault: every operation must succeed.
        w.sim.struck = false;
    }

    /// `HMomentNoSpace`: after a start, every delta left is a kept checkpoint's. A moment never
    /// taken, and a checkpoint being dropped, are folded into the older delta by the start.
    fn checkOrphans(w: *World, kept: []const u64) void {
        w.sim.quiet = true;
        defer w.sim.quiet = false;
        const c = chain.Chain.load(w.sim.storage()) catch |err| {
            w.fail(.helper_starts_after_a_crash, "the folder does not read: {s}", .{@errorName(err)});
            return;
        };
        for (c.deltaIds()) |id| {
            if (std.mem.indexOfScalar(u64, kept, id) != null) continue;
            w.fail(.helper_starts_after_a_crash, "delta {d}, of a checkpoint not kept, is left after the start", .{id});
            return;
        }
    }
};

/// A fork's disk as the scrub's rules make it from `source`, written apart from the scrub: its
/// journal's committed transactions replayed in place and the journal emptied, every block of the
/// journal past its superblock zeroed, every token overwritten, every free block zeroed.
fn expectedFork(a: std.mem.Allocator, source: []const u8) ![]u8 {
    const out = try a.dupe(u8, source);
    const jsb = out[image.journal_block * bs ..][0..bs];
    const sup = storage.jbd2.Super.parse(jsb) orelse return error.Journal;
    if (sup.start != 0) {
        const Src = struct {
            img: []const u8,
            fn get(ctx: *anyopaque, pos: u32) ?*const storage.jbd2.Block {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (pos >= image.journal_blocks) return null;
                return self.img[(image.journal_block + pos) * bs ..][0..bs];
            }
        };
        const journal = try a.dupe(u8, out);
        var src: Src = .{ .img = journal };
        const t = try a.create(storage.jbd2.Txn);
        var pos = sup.start;
        var seq = sup.sequence;
        for (0..image.journal_blocks) |_| {
            switch (storage.jbd2.parseTxn(&sup, .{ .ctx = &src, .get = Src.get }, pos, seq, t)) {
                .done => {},
                .missing, .not_here, .bad => break,
            }
            for (t.tagSlice()) |tag| {
                var data: storage.jbd2.Block = undefined;
                storage.jbd2.Txn.dataOf(tag, Src.get(&src, tag.pos).?, &data);
                @memcpy(out[tag.fs_block * bs ..][0..bs], &data);
            }
            pos = t.end;
            seq +%= 1;
        }
        std.mem.writeInt(u32, jsb[0x18..0x1C], seq, .big);
        std.mem.writeInt(u32, jsb[0x1C..0x20], 0, .big);
        if (sup.checksummed()) storage.csum.sealJournalSuper(jsb[0..1024]);
        const sb = out[1024..2048];
        std.mem.writeInt(u32, sb[0x60..0x64], std.mem.readInt(u32, sb[0x60..0x64], .little) & ~@as(u32, storage.ext4.incompat_recover), .little);
    }
    @memset(out[(image.journal_block + 1) * bs .. (image.journal_block + image.journal_blocks) * bs], 0);
    for (tokens) |tok| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, out, from, tok)) |i| {
            var end = i + tok.len;
            while (end < out.len and end - i < tok.len + storage.scrub.token_span_max and storage.scrub_files.tokenChar(out[end])) end += 1;
            @memset(out[i..end], 0);
            from = end;
        }
    }
    for (0..disk_blocks) |b| {
        if (!image.blockUsed(out, b)) @memset(out[b * bs ..][0..bs], 0);
    }
    return out;
}

/// The scripted history: every case of the table, in an order that reaches them.
const script = [_]Action{
    // Checkpoint 1, then writes across a batch, two to one block in flight, a discard and zeroes.
    .moment,           .guest_flush,
    // Two writes to one block in one batch: the second waits for the first's copy, so a flush
    // of the disk before the batch's holds neither.
    .write_same_twice, .submit,
    .submit,           .land,
    .guest_flush,      .flush_batch,
    .land,             .guest_flush,
    .write,            .write_same_twice,
    .submit,           .submit,
    .land,             .writeback_delta,
    .flush_batch,      .land,
    .discard,          .zeroes,
    .submit,           .submit,
    .guest_flush,      .flush_batch,
    .land,             .writeback_live,
    .commit_meta,      .submit,
    .submit,           .submit,
    .flush_batch,      .land,
    .submit,           .land,
    .guest_flush,
    // Checkpoint 2, a renewal after it, a moment with a write in flight, checkpoint 3.
         .moment,
    .guest_flush,      .renew,
    .transcript,       .commit_meta,
    .submit,           .submit,
    .moment,           .flush_batch,
    .land,             .submit,
    .submit,           .flush_batch,
    .land,             .submit,
    .submit,           .flush_batch,
    .land,             .guest_flush,
    .checkpoint_meta,  .submit,
    .submit,           .flush_batch,
    .land,             .submit,
    .flush_batch,      .land,
    .submit,           .flush_batch,
    .land,             .guest_flush,
    // A fork of an older checkpoint, a grandchild tried while it is half made, the fork
    // finished, then a grandchild of it.
    .fork_start,       .fork_step,
    .grandchild_start, .fork_step,
    .fork_step,        .fork_step,
    .fork_step,        .fork_step,
    .grandchild_start,
    // More writes, checkpoint 4, drops, a restore and writes after it.
    .write,
    .renew,            .commit_meta,
    .submit,           .submit,
    .flush_batch,      .land,
    .submit,           .submit,
    .flush_batch,      .land,
    .moment,           .guest_flush,
    .thin,             .thin,
    .write,            .submit,
    .flush_batch,      .land,
    .restore,          .write,
    .submit,           .flush_batch,
    .land,             .moment,
    .guest_flush,      .write,
    .submit,           .flush_batch,
    .land,             .guest_flush,
};

const Outcome = struct { v: ?Violation, calls: u64 };

/// Runs the script on `seed`, struck as `strike` says, its call counted from the start of the
/// history; a crash ends it and the helper starts again.
fn runScript(a: std.mem.Allocator, planted: Fault, seed: u64, strikes: [2]?io.Fault) !Outcome {
    const w = try a.create(World);
    try w.init(a, seed, planted);
    if (strikes[0]) |f| w.sim.fault = .{ .at = w.sim.calls + f.at, .op = f.op, .effect = f.effect, .crash = f.crash };
    if (strikes[1]) |f| w.sim.fault2 = .{ .at = w.sim.calls + f.at, .op = f.op, .effect = f.effect, .crash = f.crash };
    // After a crash the helper starts again and the history goes on from the next action.
    for (script) |action| {
        w.act(action) catch |err| switch (err) {
            error.Crashed => try w.recover(),
            else => return err,
        };
        if (w.violation) |v| return .{ .v = v, .calls = w.sim.calls };
    }
    return .{ .v = w.violation, .calls = w.sim.calls };
}

fn randomAction(r: std.Random) Action {
    const weighted = [_]struct { Action, u32 }{
        .{ .write, 10 },    .{ .write_same_twice, 3 }, .{ .renew, 3 },          .{ .transcript, 3 },
        .{ .discard, 2 },   .{ .zeroes, 2 },           .{ .commit_meta, 4 },    .{ .checkpoint_meta, 2 },
        .{ .submit, 16 },   .{ .land, 12 },            .{ .flush_batch, 8 },    .{ .guest_flush, 4 },
        .{ .moment, 3 },    .{ .thin, 2 },             .{ .restore, 1 },        .{ .fork_start, 1 },
        .{ .fork_step, 4 }, .{ .grandchild_start, 1 }, .{ .writeback_live, 2 }, .{ .writeback_delta, 2 },
        .{ .unpause, 2 },
    };
    var total: u32 = 0;
    for (weighted) |x| total += x[1];
    var pick = r.uintLessThan(u32, total);
    for (weighted) |x| {
        if (pick < x[1]) return x[0];
        pick -= x[1];
    }
    return .write;
}

/// A random history of `steps`, struck at a random call by a random crash, by a full volume, or
/// not at all.
fn runRandom(a: std.mem.Allocator, planted: Fault, seed: u64, steps: u64) !?Violation {
    const w = try a.create(World);
    try w.init(a, seed, planted);
    var r = std.Random.DefaultPrng.init(seed *% 0x9E37_79B9_7F4A_7C15);
    const rr = r.random();
    const at = w.sim.calls + 1 + rr.uintLessThan(u64, steps * 8);
    switch (rr.uintLessThan(u8, 5)) {
        0 => {},
        1 => w.sim.fault = .{ .at = at, .effect = .crash, .crash = rr.enumValue(io.Crash) },
        2 => w.sim.fault = .{ .at = at, .effect = .short_write },
        3 => w.sim.fault = .{ .at = at, .effect = .fail_dropping },
        else => w.sim.fault = .{ .at = at, .effect = .no_space },
    }
    if (rr.boolean()) {
        // A second strike a few calls later: a full volume, then a power cut.
        w.sim.fault2 = .{ .at = at + 1 + rr.uintLessThan(u64, 16), .effect = .crash, .crash = rr.enumValue(io.Crash) };
    }
    for (0..steps) |_| {
        w.act(randomAction(rr)) catch |err| switch (err) {
            error.Crashed => try w.recover(),
            else => return err,
        };
        if (w.violation) |v| return v;
    }
    return w.violation;
}

const Sweep = struct { runs: u64 = 0, crashes: u64 = 0, full: u64 = 0, twice: u64 = 0, v: ?Violation = null, strike: [2]?io.Fault = .{ null, null } };

const workers_max: usize = 16;

fn workerCount(tasks: usize) usize {
    const cpus = std.Thread.getCpuCount() catch 1;
    return @min(workers_max, @min(@max(tasks, 1), @max(cpus, 1)));
}

fn strikeOf(at: u64, k: usize) [2]?io.Fault {
    const crash_kinds = std.enums.values(io.Crash);
    const second: io.Fault = .{ .at = at + 1 + at % 8, .effect = .crash, .crash = crash_kinds[at % crash_kinds.len] };
    const strikes = [_][2]?io.Fault{
        .{ .{ .at = at, .effect = .crash, .crash = .lose_all }, null },
        .{ .{ .at = at, .effect = .crash, .crash = .keep_first }, null },
        .{ .{ .at = at, .effect = .crash, .crash = .zero_fill }, null },
        .{ .{ .at = at, .effect = .crash, .crash = .out_of_order }, null },
        .{ .{ .at = at, .effect = .no_space }, null },
        .{ .{ .at = at, .effect = .short_write }, null },
        .{ .{ .at = at, .effect = .fail_dropping }, null },
        // Struck twice: a full volume, then a power cut a few calls later.
        .{ .{ .at = at, .effect = .no_space }, second },
        .{ .{ .at = at, .effect = .fail_dropping }, second },
    };
    return strikes[k];
}

const strikes_per_call: usize = 9;

/// The script struck at every `stride`-th call by each crash and by a full volume.
fn sweep(gpa: std.mem.Allocator, planted: Fault, seed: u64, stride: u64) !Sweep {
    var out: Sweep = .{};
    const calls = blk: {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const o = try runScript(arena.allocator(), planted, seed, .{ null, null });
        if (o.v) |v| {
            out.v = v;
            return out;
        }
        break :blk o.calls;
    };
    if (calls == 0) return out;
    const call_slots: usize = @intCast((calls - 1) / stride + 1);
    const total_tasks = call_slots * strikes_per_call;
    const n_workers = workerCount(total_tasks);
    var next_task: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));
    const Ctx = struct {
        planted: Fault,
        seed: u64,
        stride: u64,
        total_tasks: usize,
        next_task: *std.atomic.Value(usize),
        stop_at: *std.atomic.Value(usize),
    };
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local: Sweep = .{},
        fail_idx: usize = std.math.maxInt(usize),
        err: ?anyerror = null,

        fn run(self: *@This(), ctx: *const Ctx) void {
            var arena = std.heap.ArenaAllocator.init(self.dbg.allocator());
            defer arena.deinit();
            while (true) {
                const idx = ctx.next_task.fetchAdd(1, .monotonic);
                if (idx >= ctx.total_tasks or idx >= ctx.stop_at.load(.acquire)) return;
                const at: u64 = 1 + @as(u64, @intCast(idx / strikes_per_call)) * ctx.stride;
                const f = strikeOf(at, idx % strikes_per_call);
                _ = arena.reset(.retain_capacity);
                const o = runScript(arena.allocator(), ctx.planted, ctx.seed, f) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = ctx.stop_at.fetchMin(idx, .acq_rel);
                    return;
                };
                self.local.runs += 1;
                if (f[1] != null) {
                    self.local.twice += 1;
                } else switch (f[0].?.effect) {
                    .crash => self.local.crashes += 1,
                    .no_space, .short_write, .fail_dropping => self.local.full += 1,
                }
                if (o.v) |v| {
                    self.local.v = v;
                    self.local.strike = f;
                    self.fail_idx = idx;
                    _ = ctx.stop_at.fetchMin(idx, .acq_rel);
                    return;
                }
            }
        }
    };
    const ctx: Ctx = .{
        .planted = planted,
        .seed = seed,
        .stride = stride,
        .total_tasks = total_tasks,
        .next_task = &next_task,
        .stop_at = &stop_at,
    };
    var states: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], &ctx }) catch null;
    }
    states[0].run(&ctx);
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }
    var leaked = false;
    for (states[0..n_workers]) |*s| {
        if (s.dbg.deinit() == .leak) leaked = true;
    }
    var best_idx: usize = std.math.maxInt(usize);
    var best_err_idx: usize = std.math.maxInt(usize);
    var first_err: ?anyerror = null;
    for (states[0..n_workers]) |*s| {
        out.runs += s.local.runs;
        out.crashes += s.local.crashes;
        out.full += s.local.full;
        out.twice += s.local.twice;
        if (s.err) |err| {
            if (s.fail_idx < best_err_idx or (first_err == null and s.fail_idx == best_err_idx)) {
                best_err_idx = s.fail_idx;
                first_err = err;
            }
        }
        if (s.local.v != null and s.fail_idx < best_idx) {
            best_idx = s.fail_idx;
            out.v = s.local.v;
            out.strike = s.local.strike;
        }
    }
    if (first_err) |err| return err;
    if (leaked) return error.MemoryLeak;
    return out;
}

fn caughtBy(f: Fault, v: Violation) bool {
    for (catchers(f)) |law| if (law == v.law) return true;
    return false;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const number = struct {
        fn of(a: []const [:0]const u8, i: usize, default: u64) u64 {
            if (a.len <= i) return default;
            return std.fmt.parseInt(u64, a[i], 10) catch usage();
        }
    }.of;
    const first = number(args, 1, 1);
    const seeds = number(args, 2, 32);
    const steps = number(args, 3, 300);
    if (seeds == 0 or steps == 0) usage();
    const gpa = init.gpa;

    const swept = try sweep(gpa, .none, first, 1);
    if (swept.v) |v| {
        const f = swept.strike[0] orelse io.Fault{ .at = 0, .effect = .no_space };
        const g = swept.strike[1] orelse io.Fault{ .at = 0, .effect = .no_space };
        std.debug.print("storage-sim: the script struck at call {d} by {t} {t}, then {s} at {d} by {t}, broke {t} at step {d}: {s}\n", .{ f.at, f.effect, f.crash, if (swept.strike[1] != null) "a crash" else "nothing", g.at, g.crash, v.law, v.step, v.text() });
        std.process.exit(1);
    }
    std.debug.print("storage-sim: the script struck at every call: {d} runs, {d} crashes of each of 4 kinds, {d} full volumes, short writes and dropped flushes, {d} struck twice: every law held\n", .{ swept.runs, swept.crashes / 4, swept.full, swept.twice });

    // Random histories, parallel across seeds, reporting the earliest failing seed.
    {
        const n_workers = workerCount(@intCast(@min(seeds, workers_max)));
        var next_seed: std.atomic.Value(u64) = .init(0);
        var stop_at: std.atomic.Value(u64) = .init(std.math.maxInt(u64));
        const RCtx = struct {
            first: u64,
            seeds: u64,
            steps: u64,
            next_seed: *std.atomic.Value(u64),
            stop_at: *std.atomic.Value(u64),
        };
        const RWorker = struct {
            dbg: std.heap.DebugAllocator(.{}) = .init,
            fail_seed: u64 = std.math.maxInt(u64),
            v: ?Violation = null,
            err: ?anyerror = null,

            fn run(self: *@This(), ctx: *const RCtx) void {
                var arena = std.heap.ArenaAllocator.init(self.dbg.allocator());
                defer arena.deinit();
                while (true) {
                    const offset = ctx.next_seed.fetchAdd(1, .monotonic);
                    if (offset >= ctx.seeds or offset >= ctx.stop_at.load(.acquire)) return;
                    _ = arena.reset(.retain_capacity);
                    const s = ctx.first + offset;
                    const maybe_v = runRandom(arena.allocator(), .none, s, ctx.steps) catch |err| {
                        self.err = err;
                        _ = ctx.stop_at.fetchMin(offset, .acq_rel);
                        return;
                    };
                    if (maybe_v) |v| {
                        self.v = v;
                        self.fail_seed = s;
                        _ = ctx.stop_at.fetchMin(offset, .acq_rel);
                        return;
                    }
                }
            }
        };
        const rctx: RCtx = .{
            .first = first,
            .seeds = seeds,
            .steps = steps,
            .next_seed = &next_seed,
            .stop_at = &stop_at,
        };
        var rstates: [workers_max]RWorker = @splat(.{});
        var rthreads: [workers_max - 1]?std.Thread = @splat(null);
        for (1..n_workers) |i| {
            rthreads[i - 1] = std.Thread.spawn(.{}, RWorker.run, .{ &rstates[i], &rctx }) catch null;
        }
        rstates[0].run(&rctx);
        for (rthreads) |maybe_t| {
            if (maybe_t) |t| t.join();
        }
        var leaked = false;
        for (rstates[0..n_workers]) |*s| {
            if (s.dbg.deinit() == .leak) leaked = true;
        }
        var best_seed: u64 = std.math.maxInt(u64);
        var best_v: ?Violation = null;
        for (rstates[0..n_workers]) |*s| {
            if (s.err) |err| return err;
            if (s.v != null and s.fail_seed < best_seed) {
                best_seed = s.fail_seed;
                best_v = s.v;
            }
        }
        if (leaked) return error.MemoryLeak;
        if (best_v) |v| {
            std.debug.print("storage-sim: seed {d}: {t} broken at step {d}: {s}\n", .{ best_seed, v.law, v.step, v.text() });
            std.process.exit(1);
        }
    }
    std.debug.print("storage-sim: seeds {d} to {d}, {d} steps each: every law held\n", .{ first, first + seeds - 1, steps });

    var missed = false;
    inline for (comptime std.enums.values(Fault)) |p| {
        if (p == .none) continue;
        if (try findFault(gpa, p, first, seeds, steps)) |v| {
            const ok = caughtBy(p, v);
            std.debug.print("storage-sim: planted {t}: {s} {t} at step {d}: {s}\n", .{ p, if (ok) "caught by" else "broke only", v.law, v.step, v.text() });
            if (!ok) missed = true;
        } else {
            std.debug.print("storage-sim: planted {t}: caught by nothing\n", .{p});
            missed = true;
        }
    }
    if (missed) std.process.exit(1);
    std.debug.print("storage-sim: every planted fault caught\n", .{});
}

/// The first violation a planted fault causes: on the script, then struck at every call, then
/// on random histories.
fn findFault(gpa: std.mem.Allocator, p: Fault, first: u64, seeds: u64, steps: u64) !?Violation {
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const o = try runScript(arena.allocator(), p, first, .{ null, null });
        if (o.v) |v| return v;
    }
    const s = try sweep(gpa, p, first, 1);
    if (s.v) |v| return v;
    var seed = first;
    while (seed < first + seeds * 4) : (seed += 1) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        if (try runRandom(arena.allocator(), p, seed, steps)) |v| return v;
    }
    return null;
}

fn usage() noreturn {
    std.debug.print("usage: storage-sim [first seed] [seeds] [steps]\n", .{});
    std.process.exit(2);
}

const testing = std.testing;

test "the script keeps every law with no fault" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const o = try runScript(arena.allocator(), .none, 1, .{ null, null });
    if (o.v) |v| {
        std.debug.print("{t} at step {d}: {s}\n", .{ v.law, v.step, v.text() });
        return error.TestUnexpectedResult;
    }
}

test "a few random histories keep every law" {
    for (1..4) |seed| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        if (try runRandom(arena.allocator(), .none, seed, 120)) |v| {
            std.debug.print("seed {d}: {t} at step {d}: {s}\n", .{ seed, v.law, v.step, v.text() });
            return error.TestUnexpectedResult;
        }
    }
}

test "the planted faults the script reaches without a crash are caught" {
    for ([_]Fault{ .no_scrub, .scrub_before_apply, .grandchild_from_unmade }) |p| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const o = try runScript(arena.allocator(), p, 1, .{ null, null });
        const v = o.v orelse return error.TestUnexpectedResult;
        try testing.expect(caughtBy(p, v));
    }
}
