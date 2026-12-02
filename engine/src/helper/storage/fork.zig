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

/// Makes fork `id` from `source`, scrubbed of `tokens`.
pub fn make(store: *delta.Store, source: Source, id: u64, tokens: []const []const u8) Error!void {
    const s = store.s;
    var tb: [io_mod.name_max]u8 = undefined;
    var rb: [io_mod.name_max]u8 = undefined;
    const tmp = chain_mod.fork_tmp(&tb, id);
    const raw = chain_mod.fork_raw(&rb, id);
    if (try s.exists(raw)) return error.Made;
    try s.unlinkIfThere(tmp);
    build(store, source, tmp, tokens) catch |err| {
        s.unlinkIfThere(tmp) catch |e| return e;
        return err;
    };
    try s.rename(tmp, raw);
    try s.syncDir();
}

fn build(store: *delta.Store, source: Source, tmp: []const u8, tokens: []const []const u8) Error!void {
    const s = store.s;
    var nb: [io_mod.name_max]u8 = undefined;
    var deltas: []const u64 = &.{};
    var chain: chain_mod.Chain = undefined;
    switch (source) {
        .checkpoint => |k| {
            chain = try chain_mod.Chain.load(s);
            const src = chain.sourceOf(k);
            deltas = src.deltas;
            try s.clone(if (src.base) |b| chain_mod.base_name(&nb, b) else chain_mod.disk_name, tmp);
        },
        .fork => |p| {
            const parent = chain_mod.fork_raw(&nb, p);
            if (try s.exists(parent)) {
                try s.clone(parent, tmp);
            } else if (store.planted.grandchild_from_unmade) {
                var pb: [io_mod.name_max]u8 = undefined;
                try s.clone(chain_mod.fork_tmp(&pb, p), tmp);
            } else return error.ParentNotMade;
        },
    }
    const h = try s.open(tmp);
    defer s.close(h);
    const scrub_first = store.planted.scrub_before_apply;
    if (scrub_first and !store.planted.no_scrub) try scrub_mod.scrub(store.gpa, s, h, tokens);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(store.gpa, @intCast(store.disk_blocks));
    defer done.deinit(store.gpa);
    _ = try chain_mod.apply(s, deltas, store.disk_blocks, &done, .{ .file = h }, store.planted.skip_crc);
    if (!scrub_first and !store.planted.no_scrub) try scrub_mod.scrub(store.gpa, s, h, tokens);
    try s.fullsync(h);
}

/// Removes the forks a crash left half made.
pub fn cleanup(s: StorageIo) io_mod.Error!void {
    var names: io_mod.Names = .{};
    try s.list(&names);
    var removed = false;
    for (names.slice()) |*n| {
        if (chain_mod.idOf(n.slice(), "fork-", ".tmp") == null) continue;
        try s.unlink(n.slice());
        removed = true;
    }
    if (removed) try s.syncDir();
}
