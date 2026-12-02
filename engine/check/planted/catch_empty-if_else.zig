//! Planted: a failed write swallowed by the empty `else` of an `if` on its result, which is a
//! `catch {}` written another way.

pub fn save(bytes: []const u8) void {
    if (write(bytes)) |_| {} else |_| {}
}

fn write(bytes: []const u8) error{WriteFailed}!void {
    if (bytes.len == 0) return error.WriteFailed;
}
