//! Planted: the core shifting in place with `<<=`.

pub fn double(x: *u64) void {
    x.* <<= 1;
}
