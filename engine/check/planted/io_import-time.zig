//! Planted: the core reading the clock.

const std = @import("std");

pub fn now() i64 {
    return std.time.milliTimestamp();
}
