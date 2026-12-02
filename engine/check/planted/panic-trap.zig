//! Planted: a stop with no named failure and no message, through `@trap`.

pub fn half(x: u8) u8 {
    if (x % 2 != 0) @trap();
    return x / 2;
}
