//! Planted: the core logging, with `std` under another name.

const zstd = @import("std");

pub fn note(x: u64) void {
    zstd.log.info("x = {d}", .{x});
}
