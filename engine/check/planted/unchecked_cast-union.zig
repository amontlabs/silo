//! Planted: a value's bits read as another type through an extern union, a `@bitCast` with no
//! builtin.

const Bits = extern union { float: f32, int: u32 };

pub fn bits(x: f32) u32 {
    const b: Bits = .{ .float = x };
    return b.int;
}
