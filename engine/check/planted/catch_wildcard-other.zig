//! Planted: a named failure, and a `switch` on something else.

pub fn pick(bytes: []const u8, flag: bool) u8 {
    return first(bytes) catch |err| switch (flag) {
        true => @intFromError(err),
        false => 0,
    };
}

fn first(bytes: []const u8) error{Empty}!u8 {
    if (bytes.len == 0) return error.Empty;
    return bytes[0];
}
