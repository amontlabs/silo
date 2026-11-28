//! Planted: `catch unreachable` stops the engine when the failure happens.

pub fn parse(bytes: []const u8) u8 {
    return first(bytes) catch unreachable;
}

fn first(bytes: []const u8) error{Empty}!u8 {
    if (bytes.len == 0) return error.Empty;
    return bytes[0];
}
