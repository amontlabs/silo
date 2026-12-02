//! Planted: the core starting a thread, with `std` under another name.

const zstd = @import("std");

pub fn spawn(f: fn () void) error{ SystemResources, ThreadQuotaExceeded, LockedMemoryLimitExceeded, OutOfMemory, Unexpected }!zstd.Thread {
    return zstd.Thread.spawn(.{}, f, .{});
}
