//! Planted: `anyerror`, a set that names no failure, in place of an inferred one: a new failure
//! joins it without anyone naming it.

pub fn first(bytes: []const u8) anyerror!u8 {
    if (bytes.len == 0) return error.Empty;
    return bytes[0];
}
