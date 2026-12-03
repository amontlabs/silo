//! A fork's disk (`fork-shares-disk-blocks-v2`, `ForkIsolation`, `ForkDiskClean`,
//! `GrandchildIsolation`, `GrandchildDiskClean`, `KNoSpace`, `KNoSpaceLate`, `KRecover`,
//! `K2Fail`).
//!
//! From a checkpoint: `fork-ID.tmp` is a block-sharing clone of the checkpoint's segment disk;
//! the checkpoint's deltas are laid over it, oldest first (`KApply`); the login scrub runs on it
//! (`KScrub`, `scrub.zig`), after the last delta, since a delta brings back blocks from before a
//! renewal that may hold an earlier token; then it is flushed, renamed `fork-ID.raw` and the folder
//! flushed (`KSync`). Only then is the fork made, and only a made fork, its `.raw`, is the source
//! of a fork of a fork: one being made may be in the page cache, unscrubbed, or not yet flushed.
//!
//! Anything that fails removes `fork-ID.tmp`; the source never changes. After a crash, `cleanup`
//! removes every `.tmp` left: a fork not made is never one.

const std = @import("std");
const io_mod = @import("io.zig");
const chain_mod = @import("chain.zig");
const delta = @import("delta.zig");
const scrub_mod = @import("scrub.zig");

const StorageIo = io_mod.StorageIo;

pub const Error = delta.Error || scrub_mod.Error || error{
    /// The parent of a fork of a fork is not made.
    ParentNotMade,
    /// A fork of this id is already made.
    Made,
};

pub const Source = union(enum) {
    /// A taken checkpoint of this computer.
    checkpoint: u64,
    /// A fork of this computer already made: a grandchild.
    fork: u64,
};

/// The steps of a fork, in order. The planted `scrub_before_apply` swaps apply and scrub.
pub const Step = enum { clone, apply, scrub, sync, rename, made };

/// A fork being made, one step at a time: the engine may do other work between two steps, and
/// a crash may strike at any of them.
pub const Job = struct {
    id: u64,
    source: Source,
    tokens: []const []const u8,
    step: Step = .clone,

    /// Starts fork `id` from `source`, scrubbed of `tokens`.
    pub fn start(store: *delta.Store, source: Source, id: u64, tokens: []const []const u8) Error!Job {
        const s = store.s;
        var tb: [io_mod.name_max]u8 = undefined;
        var rb: [io_mod.name_max]u8 = undefined;
        if (try s.exists(chain_mod.fork_raw(&rb, id))) return error.Made;
        try roomForOne(s);
        try s.unlinkIfThere(chain_mod.fork_tmp(&tb, id));
        return .{ .id = id, .source = source, .tokens = tokens };
    }

    pub fn isMade(self: *const Job) bool {
        return switch (self.step) {
            .made => true,
            .clone, .apply, .scrub, .sync, .rename => false,
        };
    }

    /// Runs the next step. A step that fails removes the fork's file: the job is over.
    pub fn advance(self: *Job, store: *delta.Store) Error!void {
        self.runStep(store) catch |err| {
            self.abandon(store) catch |e| return e;
            return err;
        };
    }

    fn runStep(self: *Job, store: *delta.Store) Error!void {
        const s = store.s;
        var tb: [io_mod.name_max]u8 = undefined;
        const tmp = chain_mod.fork_tmp(&tb, self.id);
        const scrub_first = store.planted.scrub_before_apply;
        switch (self.step) {
            .clone => {
                // Again as its file is made: another fork started since may have made its own.
                try roomForOne(s);
                try clone(store, self.source, tmp);
                self.step = if (scrub_first) .scrub else .apply;
            },
            .apply => {
                switch (self.source) {
                    .checkpoint => |k| {
                        const chain = try chain_mod.Chain.load(s);
                        const h = try s.open(tmp);
                        defer s.close(h);
                        var done = try std.DynamicBitSetUnmanaged.initEmpty(store.gpa, @intCast(store.disk_blocks));
                        defer done.deinit(store.gpa);
                        _ = try chain_mod.apply(s, chain.sourceOf(k).deltas, store.disk_blocks, &done, .{ .file = h }, store.planted.skip_crc);
                    },
                    .fork => {},
                }
                self.step = if (scrub_first) .sync else .scrub;
            },
            .scrub => {
                if (!store.planted.no_scrub) {
                    const h = try s.open(tmp);
                    defer s.close(h);
                    try scrub_mod.scrub(store.gpa, s, h, self.tokens);
                }
                self.step = if (scrub_first) .apply else .sync;
            },
            .sync => {
                const h = try s.open(tmp);
                defer s.close(h);
                try s.fullsync(h);
                self.step = .rename;
            },
            .rename => {
                var rb: [io_mod.name_max]u8 = undefined;
                try s.rename(tmp, chain_mod.fork_raw(&rb, self.id));
                try s.syncDir();
                self.step = .made;
            },
            .made => {},
        }
    }

    /// Removes what the fork made so far: its file, and its made name when the step that
    /// failed is the rename, which may have landed before the folder flush failed.
    pub fn abandon(self: *Job, store: *delta.Store) io_mod.Error!void {
        var tb: [io_mod.name_max]u8 = undefined;
        try store.s.unlinkIfThere(chain_mod.fork_tmp(&tb, self.id));
        switch (self.step) {
            .rename => {
                try store.s.unlinkIfThere(chain_mod.fork_raw(&tb, self.id));
                try store.s.syncDir();
            },
            .clone, .apply, .scrub, .sync, .made => {},
        }
        self.step = .clone;
    }
};

/// Refuses a fork more than the folder holds, which would keep the store from listing it: every
/// fork's file counts, made or being made.
fn roomForOne(s: StorageIo) Error!void {
    var names: io_mod.Names = .{};
    try s.list(&names);
    var forks: usize = 0;
    for (names.slice()) |*n| forks += @intFromBool(std.mem.startsWith(u8, n.slice(), "fork-"));
    if (forks >= chain_mod.forks_max) return error.TooMany;
}

fn clone(store: *delta.Store, source: Source, tmp: []const u8) Error!void {
    const s = store.s;
    var nb: [io_mod.name_max]u8 = undefined;
    switch (source) {
        .checkpoint => |k| {
            const chain = try chain_mod.Chain.load(s);
            const src = chain.sourceOf(k);
            try s.clone(if (src.base) |b| chain_mod.base_name(&nb, b) else chain_mod.disk_name, tmp);
        },
        .fork => |p| {
            if (try s.exists(chain_mod.fork_raw(&nb, p))) return s.clone(chain_mod.fork_raw(&nb, p), tmp);
            if (!store.planted.grandchild_from_unmade) return error.ParentNotMade;
            var pb: [io_mod.name_max]u8 = undefined;
            try s.clone(chain_mod.fork_tmp(&pb, p), tmp);
        },
    }
}

/// Makes fork `id` from `source`, scrubbed of `tokens`, every step at once.
pub fn make(store: *delta.Store, source: Source, id: u64, tokens: []const []const u8) Error!void {
    var job = try Job.start(store, source, id, tokens);
    for (0..std.enums.values(Step).len) |_| {
        if (job.isMade()) return;
        try job.advance(store);
    }
}

/// Removes the forks a crash left half made, and the disks of forks the engine never recorded
/// made: a fork renamed before a crash or a failed folder flush is not one.
pub fn cleanup(s: StorageIo, made: []const u64) io_mod.Error!void {
    var names: io_mod.Names = .{};
    try s.list(&names);
    var removed = false;
    for (names.slice()) |*n| {
        const half = chain_mod.idOf(n.slice(), "fork-", ".tmp") != null;
        const unrecorded = if (chain_mod.idOf(n.slice(), "fork-", ".raw")) |id| std.mem.indexOfScalar(u64, made, id) == null else false;
        if (!half and !unrecorded) continue;
        try s.unlink(n.slice());
        removed = true;
    }
    if (removed) try s.syncDir();
}

const testing = std.testing;
const image = @import("image.zig");
const forks_max = chain_mod.forks_max;

fn testFolder(sim: *io_mod.SimStorageIo) !void {
    const disk = try testing.allocator.alloc(u8, 40 * image.block_size);
    defer testing.allocator.free(disk);
    try image.format(disk, true);
    try sim.writeDurable(chain_mod.disk_name, disk);
}

test "a fork that fails after its rename leaves no made disk" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    var job = try Job.start(&store, .{ .checkpoint = 1 }, 9, &.{"SILOTOKEN-"});
    for (0..4) |_| try job.advance(&store);
    // The rename lands; the folder flush after it fails.
    sim.fault = .{ .at = sim.op_calls[@backingInt(io_mod.Op.sync_dir)] + 1, .op = .sync_dir, .effect = .no_space };
    try testing.expectError(error.NoSpace, job.advance(&store));
    var rb: [io_mod.name_max]u8 = undefined;
    try testing.expect(sim.contents(chain_mod.fork_raw(&rb, 9)) == null);
}

test "a start removes the disks of forks the engine never recorded made" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var rb: [io_mod.name_max]u8 = undefined;
    try sim.writeDurable(chain_mod.fork_raw(&rb, 3), "made");
    try sim.writeDurable(chain_mod.fork_raw(&rb, 4), "not recorded");
    try sim.writeDurable(chain_mod.fork_tmp(&rb, 5), "half");
    try cleanup(sim.storage(), &.{3});
    try testing.expect(sim.contents(chain_mod.fork_raw(&rb, 3)) != null);
    try testing.expect(sim.contents(chain_mod.fork_raw(&rb, 4)) == null);
    try testing.expect(sim.contents(chain_mod.fork_tmp(&rb, 5)) == null);
}

test "a fork stops cleanly at the most forks a folder holds" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var rb: [io_mod.name_max]u8 = undefined;
    for (1..forks_max + 1) |f| try sim.writeDurable(chain_mod.fork_raw(&rb, f), "made");
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    try testing.expectError(error.TooMany, Job.start(&store, .{ .checkpoint = 1 }, forks_max + 1, &.{"SILOTOKEN-"}));
}

test "two forks started at one short of the most cannot both be made" {
    var sim = io_mod.SimStorageIo.init(testing.allocator, 1);
    defer sim.deinit();
    try testFolder(&sim);
    var rb: [io_mod.name_max]u8 = undefined;
    for (1..forks_max) |f| try sim.writeDurable(chain_mod.fork_raw(&rb, f), "made");
    var store = try delta.Store.init(testing.allocator, sim.storage(), .{}, .{});
    defer store.deinit();
    try store.moment(1);
    _ = try store.flushDisk();
    var a = try Job.start(&store, .{ .checkpoint = 1 }, 500, &.{"SILOTOKEN-"});
    var b = try Job.start(&store, .{ .checkpoint = 1 }, 501, &.{"SILOTOKEN-"});
    try a.advance(&store);
    try testing.expectError(error.TooMany, b.advance(&store));
    try testing.expect(sim.contents(chain_mod.fork_tmp(&rb, 501)) == null);
}
