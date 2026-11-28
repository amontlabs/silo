//! Planted: `@ptrCast` outside `checked.zig`.

pub fn view(p: *const u32) *const [4]u8 {
    return @ptrCast(p);
}
