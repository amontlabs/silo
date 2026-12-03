//! `silo-helper`'s runs (`computers-linux-main-on-a-mac`, Cluster A `SiloHelper`): the root of the
//! `helper_runner` module, which puts the helper's parts together into the program.
//!
//! - `prep`: one machine booted offline with its control socket, as `vm/image/prep-base.sh`
//!   prepares the base disk;
//! - `managed`: a computer's helper as the engine starts it, `silo-helper run`: its lock and lease,
//!   its storage and the matcher, its boundary and gvproxy, its machine and its control socket;
//! - `managed_record`: the computer's lines sent to the engine's recorder, and the matcher's
//!   opinions kept apart from them;
//! - `serve`: the control socket served to every connection at once;
//! - `process`: the program's own path, its libkrun, its stop signals and the console's pty.
//!
//! gvproxy's guard is `silo-helper --gvproxy-guard`: `main_helper.zig` hands it to
//! `helper_daemon.gvproxy.runGuardArgs` before anything else.

pub const process = @import("runner/process.zig");
pub const serve = @import("runner/serve.zig");
pub const prep = @import("runner/prep.zig");
pub const managed = @import("runner/managed.zig");
pub const managed_record = @import("runner/managed_record.zig");

test {
    _ = process;
    _ = serve;
    _ = prep;
    _ = managed;
    _ = @import("runner/runner_test.zig");
}
