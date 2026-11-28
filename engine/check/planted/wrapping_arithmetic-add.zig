//! Planted: wrapping addition outside `checked.zig` hides an overflow.

pub fn next(seq: u64) u64 {
    return seq +% 1;
}
