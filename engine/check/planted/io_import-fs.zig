//! Planted: the core reaching the disk.

const std = @import("std");

pub fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}
