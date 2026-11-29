//! Planted: a sum that stops at the largest value instead of failing, outside `checked.zig`.

pub fn due(at: u64, ttl: u64) u64 {
    return at +| ttl;
}
