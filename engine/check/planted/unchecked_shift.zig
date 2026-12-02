//! Planted: the core shifting a value known only at run time with `<<`, which drops the bits
//! shifted out.

pub fn mask(bits: u6) u64 {
    return @as(u64, 1) << bits;
}
