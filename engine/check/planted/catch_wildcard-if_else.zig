//! Planted: a failure taken by the `else` of an `if`, as a `catch` would, without a `switch` that
//! names it: a failure added later is taken the same way, unseen.

pub fn first(bytes: []const u8) u8 {
    if (read(bytes)) |b| {
        return b;
    } else |err| {
        _ = err;
        return 1;
    }
}

fn read(bytes: []const u8) error{Empty}!u8 {
    if (bytes.len == 0) return error.Empty;
    return bytes[0];
}
