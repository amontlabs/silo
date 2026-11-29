//! Planted: a read that fails taken for 0 bytes.

pub fn size(path: []const u8) u64 {
    return readSize(path) catch 0;
}

fn readSize(path: []const u8) error{ReadFailed}!u64 {
    if (path.len == 0) return error.ReadFailed;
    return path.len;
}
