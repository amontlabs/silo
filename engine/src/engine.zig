//! The engine's code: the protocol and the core. The root of the `engine` module.

pub const api = @import("protocol/api.zig");
pub const core = @import("core/core.zig");

test {
    _ = api;
    _ = core;
    _ = @import("core_test.zig");
}
