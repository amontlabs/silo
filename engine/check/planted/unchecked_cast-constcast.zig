//! Planted: a constant made writable with `@constCast`.

pub fn bump(x: *const u8) void {
    const p = @constCast(x);
    p.* = 1;
}
