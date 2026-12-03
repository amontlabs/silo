//! `silo-helper`'s prep boot: one Linux machine booted offline, as `vm/image/prep-base.sh` runs it
//! to prepare the base disk.
//!
//! ```
//! silo-helper --kernel <path> --cmdline <str> --disk <path> [--seed <iso>] --ssh-sock <path>
//!             --ctl-sock <path> [--cpus <n>] [--mem <mib>] [--libkrun <path>]
//! ```
//!
//! The machine has the raw kernel and its command line, the root disk read-write and flushed in
//! full (`root`), the cloud-init seed read-only when one is given (`seed`), vsock with the guest's
//! port 22 at `--ssh-sock`, hvc0 written to libkrun's log, no network, a balloon, a random number
//! device and the stop device. The control socket at `--ctl-sock` answers the plain line
//! `shutdown`, and `{"stop":{}}`, by asking the guest to power off. Once it does, libkrun ends the
//! process; when the machine's loop ends any other way, everything is torn down and the run
//! fails.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const serve = @import("serve.zig");
const process = @import("process.zig");

const c = std.c;
const sys = io.sys;
const krun = daemon.krun;
const control = daemon.control;

pub const Config = struct {
    kernel: []const u8,
    cmdline: []const u8,
    disk: []const u8,
    seed: ?[]const u8 = null,
    ssh_sock: []const u8,
    ctl_sock: []const u8,
    cpus: u8 = 4,
    mem: u32 = 4096,
};

/// How a prep boot ended, once the machine's loop returned.
pub const Ended = enum {
    /// The guest was asked to power off first.
    stopped,
    /// The machine's loop ended with no stop asked.
    failed,
};

pub const Error = krun.BuildError || krun.HandleError || krun.CallError || control.Listener.OpenError || serve.StartError || error{ NoWake, ThreadFailed };

/// What the control socket of a prep boot does with each command.
const Prep = struct {
    handle: krun.Handle,
    ssh_sock: []const u8,
    /// A stop was asked, by the control socket or a signal.
    stop_asked: std.atomic.Value(bool) = .init(false),
    /// How the last stop asked went.
    stop_failed: std.atomic.Value(bool) = .init(false),

    fn target(p: *Prep) serve.Target {
        return .{ .ctx = p, .command_fn = command, .connect_fn = connect };
    }

    fn stop(p: *Prep) bool {
        p.stop_asked.store(true, .release);
        p.handle.shutdown(null) catch |err| switch (err) {
            error.Withdrawn, error.LeftRunning, error.ResumeLate, error.FeatureDisabled, error.Failed => {
                p.stop_failed.store(true, .release);
                return false;
            },
        };
        return true;
    }

    fn command(ctx: *anyopaque, conn: *serve.Conn, cmd: *const control.Command) control.Reply {
        const p: *Prep = @ptrCast(@alignCast(ctx));
        return switch (cmd.*) {
            .stop => if (p.stop()) .ok else .{ .err = .{ .code = .failed } },
            .ping => blk: {
                conn.watch();
                break :blk .ok;
            },
            .status => .{ .status = .{ .generation = 0, .phase = if (p.stop_asked.load(.acquire)) .exited else .booted, .policy_epoch = 0 } },
            .apply_policy, .attach_secret, .detach_secret, .wipe_secret, .pause, .@"resume", .checkpoint, .restore, .fork, .open_port, .close_port, .connect => .{ .err = .{ .code = .refused } },
        };
    }

    fn connect(ctx: *anyopaque, port: u16) ?sys.Fd {
        const p: *Prep = @ptrCast(@alignCast(ctx));
        if (port != 22) return null;
        return io.socket.connect(p.ssh_sock) catch null;
    }
};

/// Watches the stop signals' pipe and asks the guest to power off once one comes.
fn watchSignals(p: *Prep, wake: *sys.Wake, done: *std.atomic.Value(bool)) void {
    var fds = [_]io.socket.PollFd{.{ .fd = wake.read_fd, .events = io.socket.poll_in, .revents = 0 }};
    while (!done.load(.acquire)) {
        const ready = io.socket.pollMany(&fds, 500) catch |err| switch (err) {
            error.PollFailed => {
                sys.sleepMs(100);
                continue;
            },
        };
        if (ready == 0) continue;
        wake.drain();
        if (done.load(.acquire)) return;
        _ = p.stop();
    }
}

/// Builds the machine `cfg` describes on `lib`, publishes its control socket, and runs it on
/// this thread. libkrun's log, and so hvc0, goes to `log_fd`.
pub fn run(gpa: std.mem.Allocator, lib: *krun.Lib, cfg: Config, log_fd: c_int, diag: ?*krun.Diag) Error!Ended {
    try lib.initLog(log_fd, krun.log_level_warn, diag);
    var disks: [2]krun.Disk = undefined;
    disks[0] = .{ .id = "root", .path = cfg.disk, .sync_mode = krun.sync_mode_full };
    var n_disks: usize = 1;
    if (cfg.seed) |seed| {
        disks[1] = .{ .id = "seed", .path = seed, .read_only = true };
        n_disks = 2;
    }
    const ports = [_]krun.VsockPort{.{ .port = 22, .path = cfg.ssh_sock, .listen = true }};
    const vm_cfg: krun.VmConfig = .{
        .vcpus = cfg.cpus,
        .ram_mib = cfg.mem,
        .kernel_path = cfg.kernel,
        .cmdline = cfg.cmdline,
        .console = .log,
        .disks = disks[0..n_disks],
        .net = null,
        .vsock = .{ .ports = &ports },
    };
    var vm = try krun.Vm.build(lib, &vm_cfg, diag);
    defer vm.deinit();
    const handle = try vm.handle(diag);
    defer handle.deinit();

    var prep: Prep = .{ .handle = handle, .ssh_sock = cfg.ssh_sock };
    var server: serve.Server = .{
        .gpa = gpa,
        .listener = try control.Listener.open(cfg.ctl_sock),
        .target = prep.target(),
        .uid = sys.geteuid(),
    };
    server.start() catch |err| {
        server.listener.close();
        return err;
    };
    defer server.stop();

    var signals = sys.Wake.init() catch return error.NoWake;
    defer signals.deinit();
    process.catchStopSignals(&signals);
    defer process.releaseStopSignals();
    var done = std.atomic.Value(bool).init(false);
    const watcher = std.Thread.spawn(.{}, watchSignals, .{ &prep, &signals, &done }) catch return error.ThreadFailed;
    defer {
        done.store(true, .release);
        signals.signal();
        watcher.join();
    }

    // Once the guest powers off, libkrun ends the process here; a return is its loop failing,
    // or, with a stand-in for libkrun, the machine stopping.
    vm.run() catch |err| switch (err) {
        error.EventLoopExited, error.AlreadyRun => {},
    };
    return if (prep.stop_asked.load(.acquire)) .stopped else .failed;
}
