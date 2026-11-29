//! Planted: the recorder reaching a directory through `std.Io`, past the machine it was given.

const std = @import("std");

pub fn here() std.Io.Dir {
    return std.Io.Dir.cwd();
}
