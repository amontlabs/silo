//! Planted: a write to standard error as a file, `std.fs.File.stderr()`.

const std = @import("std");

pub fn note(text: []const u8) void {
    _ = std.fs.File.stderr().write(text) catch |err| switch (err) {
        error.BrokenPipe => {},
    };
}
