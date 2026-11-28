//! Planted: a union read by comparing its active tag.

const std = @import("std");
const Event = union(enum) { started: u8, stopped: u8 };

pub fn isStarted(e: Event) bool {
    return std.meta.activeTag(e) == .started;
}
