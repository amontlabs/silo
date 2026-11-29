//! Planted: a number that does not read taken for 0; the caller cannot tell it from a real 0.

pub fn checkpointOf(text: []const u8) u64 {
    return parseCheckpoint(text) orelse 0;
}

fn parseCheckpoint(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    return text.len;
}
