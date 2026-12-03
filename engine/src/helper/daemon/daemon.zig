//! The helper of a Linux computer on a Mac (`computers-linux-main-on-a-mac`, Cluster A
//! `SiloHelper`; `open-limited-or-closed` and `secrets-held-outside`, Cluster B `SiloBoundary`;
//! `sign-in-from-a-computer`, `SiloSignInV2`): one process per computer, a launchd job, that holds
//! the computer's lock for as long as it lives, runs its virtual machine and its gvproxy, decides
//! each connection by the policy it applies, and reads what the computer's kernel and console
//! write.
//!
//! The root of the `helper_daemon` module. Its parts:
//!
//! - `lease`: the durable lease, the start's fence, and when a helper is proved gone;
//! - `lock`: the helper lock, a free one the only proof that a helper is gone;
//! - `launchd`: the job's plist and what the engine asks launchctl;
//! - `spawn`: how the helper starts gvproxy;
//! - `gvproxy`: gvproxy's policy on a restart, the helper's belief of it, its connections, and
//!   the engine's kill of it on a narrowing deadline;
//! - `deadline`: what a passed deadline may end;
//! - `ring_drain`: the reader of the kernel's report rings;
//! - `console`: the reader of the console, escaped and budgeted;
//! - `signin`: a sign-in's one-shot callback port;
//! - `secrets`: the secret values the helper holds;
//! - `control`: the engine's line to the helper, and SSH's way in;
//! - `krun`: libkrun, opened at run time, and the machine it builds and runs;
//! - `Helper`, here: a helper's lifecycle, rules 2 and 3.
//!
//! A helper's lifecycle:
//!
//! 1. launchd starts it with its computer and generation. It waits for the lock and, while it
//!    waits, reads the lease and exits once the lease no longer names it (rule 2): a start given
//!    up while its helper waits never boots.
//! 2. Under the lock it reads the lease again and exits unless the lease names it. It then
//!    claims its generation in the file `booted`, durably: a generation launchd starts a second
//!    time under an unchanged lease finds its own claim there and exits (BootOnce).
//! 3. It boots the machine and starts gvproxy with the newer of its policy and the lease's.
//! 4. It takes a command only when its effect is newer than the last one it took (rule 3), and a
//!    policy only when its epoch is newer than the one it applies; a status names both.
//! 5. It exits on "stop", and the kernel lets go of its lock as it ends.

const std = @import("std");
const io = @import("io");

pub const lease = @import("lease.zig");
pub const lock = @import("lock.zig");
pub const launchd = @import("launchd.zig");
pub const spawn = @import("spawn.zig");
pub const gvproxy = @import("gvproxy.zig");
pub const deadline = @import("deadline.zig");
pub const ring_drain = @import("ring_drain.zig");
pub const console = @import("console.zig");
pub const signin = @import("signin.zig");
pub const secrets = @import("secrets.zig");
pub const control = @import("control.zig");
pub const control_json = @import("control_json.zig");
pub const krun = @import("krun.zig");

const sys = io.sys;
const Lease = lease.Lease;
const Policy = lease.Policy;

pub const Helper = struct {
    computer: u64,
    generation: u64,
    phase: Phase = .waiting,
    /// The lease as the helper read it under the lock: what it boots with.
    leased: Lease,
    /// The effect of the last command taken.
    last_effect: u64 = 0,
    /// The policy the helper applies now.
    applied: Policy = .{},

    pub const Phase = enum { waiting, holding, booted, exited };

    pub fn init(computer: u64, generation: u64) Helper {
        return .{ .computer = computer, .generation = generation, .leased = .{ .computer = computer } };
    }

    pub const Decision = enum {
        /// Keep waiting for the lock.
        wait,
        /// Boot the machine with `leased`.
        boot,
        /// Exit: the lease does not name this helper.
        exit,
    };

    /// The lease read while the helper waits for the lock.
    pub fn whileWaiting(h: *Helper, l: *const Lease) Decision {
        if (l.names(h.computer, h.generation)) return .wait;
        h.phase = .exited;
        return .exit;
    }

    /// The lease read once the lock is taken.
    pub fn underLock(h: *Helper, l: *const Lease) Decision {
        if (!l.names(h.computer, h.generation)) {
            h.phase = .exited;
            return .exit;
        }
        h.phase = .holding;
        h.leased = l.*;
        h.last_effect = l.effect;
        h.applied = l.policy;
        return .boot;
    }

    pub fn didBoot(h: *Helper) void {
        h.phase = .booted;
    }

    /// Whether a command of `effect` is taken: only one newer than the last (rule 3). A repeat
    /// of the last changes nothing.
    pub fn takes(h: *Helper, effect: u64) bool {
        if (effect <= h.last_effect) return false;
        h.last_effect = effect;
        return true;
    }

    /// A policy the engine sends: applied only when newer than the one applied now.
    pub fn apply(h: *Helper, p: *const Policy) bool {
        if (p.epoch <= h.applied.epoch) return false;
        h.applied = p.*;
        return true;
    }
};

/// What waiting for the lock came to.
pub const Waited = union(enum) {
    /// The lock is held and the lease, read under it, names the helper.
    locked: struct { lock: lock.Lock, lease: Lease },
    /// The lease does not name the helper: it exits.
    exit,
    /// `polls` went by with the lock held by another helper.
    still_waiting,
};

pub const WaitError = lock.TakeError || lease.ReadError || ClaimError;

/// The file in which a helper claims its generation before it boots.
pub const boot_file = "booted";

pub const ClaimError = sys.OpenError || sys.ReadError || sys.WriteError || error{ NameTooLong, BadClaim };

/// Claims generation `generation` of the computer in `dir` for a boot: true when no generation
/// as new was claimed before, and the claim is then durable. Only under the lock.
pub fn claimBoot(dir: [:0]const u8, generation: u64) ClaimError!bool {
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, boot_file });
    var last: u64 = 0;
    if (sys.open(path, .read)) |fd| {
        defer sys.close(fd);
        var buf: [9]u8 = undefined;
        const n = try sys.preadFull(fd, &buf, 0);
        if (n != 8) return error.BadClaim;
        last = std.mem.readInt(u64, buf[0..8], .little);
    } else |err| switch (err) {
        error.NotFound => {},
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return err,
    }
    if (generation <= last) return false;
    var out: [8]u8 = undefined;
    std.mem.writeInt(u64, &out, generation, .little);
    try sys.writeFileAtomic(dir, boot_file, &out);
    return true;
}

/// Waits for computer `computer`'s lock in `dir` as helper `h`, at most `polls` times
/// `poll_ms` apart, reading the lease before each try (rule 2).
pub fn waitForLock(h: *Helper, dir: [:0]const u8, polls: u32, poll_ms: u32) WaitError!Waited {
    var path_buf: sys.PathBuf = undefined;
    const lock_path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, lock.file_name }) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };
    var i: u32 = 0;
    while (i < polls) : (i += 1) {
        if (i > 0) sys.sleepMs(poll_ms);
        const before = try lease.read(dir);
        switch (h.whileWaiting(&before)) {
            .wait => {},
            .exit, .boot => return .exit,
        }
        var held = try lock.tryTake(lock_path) orelse continue;
        const under = lease.read(dir) catch |err| {
            held.release();
            return err;
        };
        switch (h.underLock(&under)) {
            .boot => {
                const claimed = claimBoot(dir, h.generation) catch |err| {
                    held.release();
                    return err;
                };
                if (claimed) return .{ .locked = .{ .lock = held, .lease = under } };
                held.release();
                h.phase = .exited;
                return .exit;
            },
            .exit, .wait => {
                held.release();
                return .exit;
            },
        }
    }
    return .still_waiting;
}

test {
    _ = lease;
    _ = lock;
    _ = launchd;
    _ = spawn;
    _ = gvproxy;
    _ = deadline;
    _ = ring_drain;
    _ = console;
    _ = signin;
    _ = secrets;
    _ = control;
    _ = control_json;
    _ = krun;
}

const testing = std.testing;

test "a helper waiting for the lock exits once its start is fenced, and never boots" {
    const dir = try lock.TestDir.make();
    defer dir.remove();
    var buf: sys.PathBuf = undefined;
    const lock_path = try sys.pathZ(&buf, "{s}/{s}", .{ dir.path(), lock.file_name });
    var l: Lease = .{ .computer = 9, .generation = 2, .run = true, .effect = 4 };
    try lease.write(dir.path(), &l);
    // Generation 1 still holds the lock.
    var old = try lock.tryTake(lock_path) orelse return error.TestUnexpectedResult;
    var h2: Helper = .init(9, 2);
    try testing.expect(try waitForLock(&h2, dir.path(), 2, 1) == .still_waiting);
    // The engine gives the start up: the fence is flushed, then the lock read, which is held.
    var fenced: Lease = undefined;
    try testing.expect(try lease.giveUpStart(dir.path(), &l, 5, &fenced) == .helper_may_live);
    try testing.expect(!fenced.run);
    try testing.expect(try waitForLock(&h2, dir.path(), 2, 1) == .exit);
    try testing.expect(h2.phase == .exited);
    // Once generation 1 is gone the lock is free: the start can be recorded as failed.
    old.release();
    var again: Lease = undefined;
    try testing.expect(try lease.giveUpStart(dir.path(), &fenced, 5, &again) == .failed);
    // A new generation, leased and flushed before launchd starts it, takes the lock and boots.
    l = .{ .computer = 9, .generation = 3, .run = true, .effect = 6 };
    try lease.write(dir.path(), &l);
    var h3: Helper = .init(9, 3);
    switch (try waitForLock(&h3, dir.path(), 2, 1)) {
        .locked => |got| {
            var held = got.lock;
            defer held.release();
            try testing.expectEqual(@as(u64, 3), got.lease.generation);
            try testing.expect(h3.phase == .holding);
            // Generation 2, started late, reads a lease that does not name it.
            var late: Helper = .init(9, 2);
            try testing.expect(try waitForLock(&late, dir.path(), 1, 1) == .exit);
        },
        .exit, .still_waiting => return error.TestUnexpectedResult,
    }
}

test "a command older than the last one taken, or a policy not newer, changes nothing" {
    var h: Helper = .init(1, 1);
    var l: Lease = .{ .computer = 1, .generation = 1, .run = true, .effect = 5 };
    l.policy = .{ .epoch = 3, .mode = .limited };
    try testing.expect(h.underLock(&l) == .boot);
    try testing.expect(!h.takes(4));
    try testing.expect(!h.takes(5));
    try testing.expect(h.takes(6));
    try testing.expect(!h.takes(6));
    const older: Policy = .{ .epoch = 2, .mode = .open };
    try testing.expect(!h.apply(&older));
    try testing.expect(h.applied.mode == .limited);
    const newer: Policy = .{ .epoch = 4, .mode = .closed };
    try testing.expect(h.apply(&newer));
    try testing.expect(h.applied.mode == .closed);
    var other = l;
    other.computer = 2;
    var h2: Helper = .init(1, 1);
    try testing.expect(h2.underLock(&other) == .exit);
}

test "launchd starting the same generation again never boots it twice" {
    const dir = try lock.TestDir.make();
    defer dir.remove();
    const l: Lease = .{ .computer = 9, .generation = 3, .run = true, .effect = 4 };
    try lease.write(dir.path(), &l);
    var first: Helper = .init(9, 3);
    switch (try waitForLock(&first, dir.path(), 1, 1)) {
        .locked => |got| {
            var held = got.lock;
            // It boots, then ends: the kernel lets go of its lock.
            held.release();
        },
        .exit, .still_waiting => return error.TestUnexpectedResult,
    }
    // The lease is unchanged; launchd starts generation 3 once more.
    var again: Helper = .init(9, 3);
    try testing.expect(try waitForLock(&again, dir.path(), 1, 1) == .exit);
    // A new generation boots.
    const next: Lease = .{ .computer = 9, .generation = 4, .run = true, .effect = 5 };
    try lease.write(dir.path(), &next);
    var fourth: Helper = .init(9, 4);
    switch (try waitForLock(&fourth, dir.path(), 1, 1)) {
        .locked => |got| {
            var held = got.lock;
            held.release();
        },
        .exit, .still_waiting => return error.TestUnexpectedResult,
    }
}
