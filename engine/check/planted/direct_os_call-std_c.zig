//! Planted: the recorder calling libc through `std.c`.

const std = @import("std");

pub fn remove(path: [*:0]const u8) bool {
    return std.c.unlink(path) == 0;
}
