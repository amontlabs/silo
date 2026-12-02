//! Planted: the wrapped sum of `@addWithOverflow`, its overflow bit dropped, outside
//! `checked.zig`.

pub fn next(seq: u64) u64 {
    return @addWithOverflow(seq, 1)[0];
}
