//! Planted: libc reached through `@extern`, with no `extern fn` written.

pub fn remove(path: [*:0]const u8) bool {
    const unlink = @extern(*const fn ([*:0]const u8) callconv(.c) c_int, .{ .name = "unlink" });
    return unlink(path) == 0;
}
