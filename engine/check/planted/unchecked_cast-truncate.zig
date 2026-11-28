//! Planted: `@truncate` outside `checked.zig` drops bits silently.

pub fn low(x: u64) u8 {
    return @truncate(x);
}
