//! Planted: a bare `unreachable` is a stop with no name.

pub fn half(x: u8) u8 {
    if (x % 2 != 0) unreachable;
    return x / 2;
}
