//! Planted: a tag compared by its name, which forgets the cases added later as `==` does.

const std = @import("std");

const State = enum { running, stopped };

pub fn isRunning(s: State) bool {
    return std.mem.eql(u8, @tagName(s), "running");
}
