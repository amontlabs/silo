//! Planted: a `switch` over failures with an `else` prong.

pub fn code(err: error{ A, B }) u8 {
    return switch (err) {
        error.A => 1,
        else => 0,
    };
}
