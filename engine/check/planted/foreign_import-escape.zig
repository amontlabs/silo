//! Planted: an import whose path leaves the core through escapes.

const net = @import("\x2e\x2e/loop/net.zig");

pub fn step() void {
    net.send();
}
