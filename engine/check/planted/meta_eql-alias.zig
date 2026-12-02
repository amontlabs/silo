//! Planted: a tag compared as a value through a name given to `std.meta`.

const std = @import("std");
const inspect = std.meta;
const State = enum { running, paused };

pub fn running(s: State) bool {
    return inspect.eql(s, State.running);
}
