//! The engine's and the client's reach outside the process: calls to the operating system, the
//! Unix socket and its frames, the one JSON encoder, which characters of a text reach a terminal
//! as they are, and where the engine's data is when no directory is given; and a simulated machine
//! in place of the operating system, for tests. The root of the `io` module.

pub const sys = @import("sys.zig");
pub const socket = @import("socket.zig");
pub const fdpass = @import("fdpass.zig");
pub const json = @import("json.zig");
pub const sim_sys = @import("sim_sys.zig");
pub const default_data = @import("default_data.zig");
pub const printable = @import("printable.zig");
pub const keychain = @import("keychain.zig");
pub const macos = @import("macos.zig");
pub const peer_auth = @import("peer_auth.zig");

test {
    _ = sys;
    _ = socket;
    _ = fdpass;
    _ = json;
    _ = sim_sys;
    _ = default_data;
    _ = printable;
    _ = keychain;
    _ = macos;
    _ = peer_auth;
}
