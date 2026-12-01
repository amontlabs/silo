//! Planted: a union's tag compared through `std.meta.eql`, which forgets the cases added later.

const std = @import("std");
const Event = union(enum) { started: u8, stopped: u8 };

pub fn isStarted(e: Event, started: Event) bool {
    return std.meta.eql(std.meta.activeTag(e), std.meta.activeTag(started));
}
