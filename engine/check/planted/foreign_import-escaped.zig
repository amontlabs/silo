//! Planted: an import that leaves the core through the protocol's folder.

const net = @import("../protocol/../loop/net.zig");

pub fn step() void {
    net.send();
}
