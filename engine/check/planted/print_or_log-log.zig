//! Planted: a log in the core.

const std = @import("std");
const log = std.log.scoped(.core);

pub fn step(x: u8) u8 {
    log.info("step {d}", .{x});
    return x;
}
