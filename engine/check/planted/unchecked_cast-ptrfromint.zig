//! Planted: a pointer made from a number, which nothing checks.

pub fn at(addr: usize) *u8 {
    return @ptrFromInt(addr);
}
