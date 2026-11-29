//! The engine's and the client's reach outside the process: calls to the operating system, the
//! Unix socket and its frames, and the one JSON encoder; and a simulated machine in place of the
//! operating system, for tests. The root of the `io` module.

pub const sys = @import("sys.zig");
pub const socket = @import("socket.zig");
pub const json = @import("json.zig");
pub const sim_sys = @import("sim_sys.zig");

test {
    _ = sys;
    _ = socket;
    _ = json;
    _ = sim_sys;
}
