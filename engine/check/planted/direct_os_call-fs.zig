//! Planted: the loop opening the working directory through `std.fs`.

const std = @import("std");

pub fn here() std.fs.Dir {
    return std.fs.cwd();
}
