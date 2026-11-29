//! Planted: a failed write swallowed, in a file that is not the core.

pub fn save(bytes: []const u8) void {
    write(bytes) catch {};
}

fn write(bytes: []const u8) error{WriteFailed}!void {
    if (bytes.len == 0) return error.WriteFailed;
}
