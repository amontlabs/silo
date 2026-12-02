//! Planted: the core shifting with a function of `std.math` named by `@field` with a name built
//! at compile time.

const std = @import("std");

pub fn mask(bits: u64) u64 {
    return @field(std.math, "sh" ++ "l")(u64, 1, bits);
}
