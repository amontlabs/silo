const Pair = struct { a: u32, b: u32 };
pub fn pairOf(b: *u32) *Pair {
    return @fieldParentPtr("b", b);
}
