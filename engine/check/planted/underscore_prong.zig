//! Planted: a `_` prong takes every case added to a non-exhaustive enum later.

const Kind = enum(u8) { a, b, _ };

pub fn known(k: Kind) bool {
    return switch (k) {
        .a, .b => true,
        _ => false,
    };
}
