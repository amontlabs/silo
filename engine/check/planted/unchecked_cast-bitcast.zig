//! Planted: `@bitCast` outside `checked.zig`.

pub fn bits(x: f32) u32 {
    return @bitCast(x);
}
