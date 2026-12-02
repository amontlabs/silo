//! Planted: a tag compared by the start of its name, which forgets the cases added later as `==`
//! does, and takes a case added later whose name starts the same way.

const std = @import("std");

const State = enum { running, stopped };

pub fn isRunning(s: State) bool {
    return std.mem.startsWith(u8, @tagName(s), "run");
}
