//! Planted: the core reaching an unlisted part of `std` straight from its `@import`.

pub fn sorted(items: []u64) void {
    @import("std").sort.pdq(u64, items, {}, lessThan);
}

fn lessThan(_: void, a: u64, b: u64) bool {
    return a < b;
}
