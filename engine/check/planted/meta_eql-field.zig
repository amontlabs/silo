//! Planted: a tag compared as a value through `@field(std.meta, ...)` with a name built at
//! compile time.

const std = @import("std");
const State = enum { running, paused };

pub fn running(s: State) bool {
    return @field(std.meta, "e" ++ "ql")(s, State.running);
}
