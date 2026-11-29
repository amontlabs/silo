//! Planted: a count taken down that stops at 0 instead of failing, outside `checked.zig`.

pub fn release(held: *u64) void {
    held.* -|= 1;
}
