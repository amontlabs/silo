//! Planted: a narrowing `@intCast` outside `checked.zig`.

pub fn narrow(x: u64) u16 {
    return @intCast(x);
}
