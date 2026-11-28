//! Planted: turning off runtime safety checks.

pub fn add(a: u8, b: u8) u8 {
    @setRuntimeSafety(false);
    return a + b;
}
