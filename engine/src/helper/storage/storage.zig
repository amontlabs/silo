//! The helper's storage (`checkpoints-taken-on-their-own`, `restore-to-a-checkpoint`,
//! `forking-a-computer`, `file-changes-from-outside-v2`): the root of the `storage` module.
//! `delta.zig` keeps checkpoints as copy-before-write deltas of `disk.raw`; `restore.zig`,
//! `fork.zig` and `thin.zig` restore, fork and drop them; `observer.zig` reads ext4's journal off
//! the write hook and says what changed as `matcher.FileFact`s. `storage-sim`
//! (`engine/sim/storage_sim.zig`) checks the rules of the trial `SiloCheckpoints` on them.

const std = @import("std");

pub const io = @import("io.zig");
pub const crc = @import("crc.zig");
pub const csum = @import("csum.zig");
pub const index = @import("index.zig");
pub const chain = @import("chain.zig");
pub const delta = @import("delta.zig");
pub const thin = @import("thin.zig");
pub const restore = @import("restore.zig");
pub const ext4 = @import("ext4.zig");
pub const jbd2 = @import("jbd2.zig");
pub const image = @import("image.zig");
pub const scrub = @import("scrub.zig");
pub const scrub_files = @import("scrub_files.zig");
pub const fork = @import("fork.zig");
pub const observer = @import("observer.zig");

pub const Store = delta.Store;
pub const Planted = delta.Planted;

pub const StartupError = delta.Error;

pub const Started = struct {
    store: Store,
    /// The save of a committed restore the start finished: the live disk is its target.
    restored: ?u64,
};

/// The helper starts, or starts again after a crash, before the guest: a restore's marker
/// decides its swap, forks not recorded made are removed, and the store opens its chain and
/// flushes it (`HRestart`, `RRecover`, `KRecover`). `known` is what the engine's catalog says.
pub fn startup(gpa: std.mem.Allocator, s: io.StorageIo, planted: Planted, known: delta.Known) StartupError!Started {
    const restored = try restore.recover(s);
    try fork.cleanup(s, known.forks_made);
    return .{ .store = try Store.init(gpa, s, planted, known), .restored = restored };
}

test {
    _ = io;
    _ = crc;
    _ = csum;
    _ = index;
    _ = chain;
    _ = delta;
    _ = thin;
    _ = restore;
    _ = ext4;
    _ = jbd2;
    _ = image;
    _ = scrub;
    _ = scrub_files;
    _ = fork;
    _ = observer;
    _ = @import("fuzz_test.zig");
}
