//! Planted: `catch null` turns every failure into "nothing".

pub fn find(bytes: []const u8) ?u8 {
    return first(bytes) catch null;
}

fn first(bytes: []const u8) error{Empty}!u8 {
    if (bytes.len == 0) return error.Empty;
    return bytes[0];
}
