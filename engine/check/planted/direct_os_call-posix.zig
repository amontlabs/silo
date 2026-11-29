//! Planted: the loop reading the clock through `std.posix`.

const std = @import("std");

pub fn now() std.posix.timespec {
    return std.posix.clock_gettime(.REALTIME) catch |err| switch (err) {
        error.UnsupportedClock, error.Unexpected => .{ .sec = 0, .nsec = 0 },
    };
}
