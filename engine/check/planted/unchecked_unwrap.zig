//! Planted: the core taking an optional as present with `.?`, outside `checked.zig`.

pub fn first(items: []const u64, at: ?usize) u64 {
    return items[at.?];
}
