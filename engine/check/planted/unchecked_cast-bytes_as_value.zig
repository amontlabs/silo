//! Planted: a value's bytes read as another type, a `@ptrCast` with no builtin.

const std = @import("std");

pub fn bits(x: *const f32) u32 {
    return std.mem.bytesAsValue(u32, std.mem.asBytes(x)).*;
}
