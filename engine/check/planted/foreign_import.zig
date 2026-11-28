//! Planted: an import from outside the core, its protocol and `std`.

const net = @import("../loop/net.zig");

pub fn step() void {
    net.send();
}
