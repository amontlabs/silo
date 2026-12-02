//! Planted: an input left undefined, its type under another name.

const input = @import("input.zig");
const In = input.Input;

pub fn forge() In {
    const in: In = undefined;
    return in;
}
