//! Planted: failures inferred, so a new one joins the set without anyone naming it.

pub fn first(bytes: []const u8) !u8 {
    if (bytes.len == 0) return error.Empty;
    return bytes[0];
}
