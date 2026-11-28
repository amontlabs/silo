//! Planted: wrapping subtraction in place outside `checked.zig`.

pub fn back(seq: *u64) void {
    seq.* -%= 1;
}
