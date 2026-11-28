//! Planted: a named failure turned into one value without a `switch` over it.

pub fn count(bytes: []const u8) u8 {
    return first(bytes) catch |err| blk: {
        _ = err;
        break :blk 0;
    };
}

fn first(bytes: []const u8) error{Empty}!u8 {
    if (bytes.len == 0) return error.Empty;
    return bytes[0];
}
