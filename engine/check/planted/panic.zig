//! Planted: a stop with no named failure.

pub fn half(x: u8) u8 {
    if (x % 2 != 0) @panic("odd");
    return x / 2;
}
