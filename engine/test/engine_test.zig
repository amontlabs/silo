//! The engine's loop, through its real files and socket:
//!
//! - it refuses to start, by name, on a data directory it must not use;
//! - its saved state and log rebuild the state after any stop, drop a torn last write, and stop
//!   with a named failure rather than forget an input;
//! - random calls, driver results and restarts, checked after every step: every client that
//!   follows holds exactly the state the engine had at the same event number
//!   (`app-shows-only-real-states`), and a call is carried out once
//!   (`repeated-call-does-nothing-twice`).

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const answers = @import("answers");
const client_mod = @import("client");
const support = @import("support");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const testing = std.testing;
const gpa = testing.allocator;

fn startFails(expected: anyerror, opts: loop.Options) !void {
    if (loop.Engine.start(gpa, opts)) |e| {
        e.deinit(.crash);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(expected, err);
}

test "the engine refuses, by name, a data directory it must not use" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-start");
    defer tmp.remove();
    var buf: sys.PathBuf = undefined;

    // Open to others.
    const open_dir = try tmp.sub(&buf, "open");
    try sys.mkdirPrivate(open_dir);
    try sys.chmod(open_dir, 0o755);
    try startFails(error.InsecurePermissions, .{ .data = open_dir, .driver = mock.driver() });
    // A directory inside it open to the group.
    const inner = try tmp.sub(&buf, "inner");
    try sys.mkdirPrivate(inner);
    var rec_buf: sys.PathBuf = undefined;
    const rec = try sys.pathZ(&rec_buf, "{s}/record", .{inner});
    try sys.mkdirPrivate(rec);
    try sys.chmod(rec, 0o750);
    try startFails(error.InsecurePermissions, .{ .data = inner, .driver = mock.driver() });

    // A path too long for the socket.
    var long_buf: sys.PathBuf = undefined;
    const ds: [100]u8 = @splat('d');
    const long = try sys.pathZ(&long_buf, "{s}/{s}", .{ tmp.path(), &ds });
    try startFails(error.SocketPathTooLong, .{ .data = long, .driver = mock.driver() });

    // A layout of a later Silo.
    const later = try tmp.sub(&buf, "later");
    try sys.mkdirPrivate(later);
    try sys.writeFileAtomic(later, "LAYOUT", "silo-data 2\n");
    try startFails(error.VersionUnsupported, .{ .data = later, .driver = mock.driver() });

    // A second engine on the same data.
    const data = try tmp.sub(&buf, "data");
    const first = try loop.Engine.start(gpa, .{ .data = data, .driver = mock.driver() });
    defer first.deinit(.clean);
    try startFails(error.EngineAlreadyRunning, .{ .data = data, .driver = mock.driver() });
}

fn accepted(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => |code| {
            std.debug.print("refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    };
}

fn stateDigest(e: *const loop.Engine) [32]u8 {
    return api.digest(core.State, e.state());
}

/// A few calls that each change the state, waited on until their effects are done.
fn someCalls(cl: *client_mod.Client, data: []const u8, hosts: []const []const u8) !api.ComputerId {
    const main = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.Name.init("main"), .network_mode = .limited } } }))).computer.?;
    try support.waitIdle(data);
    for (hosts) |host| {
        _ = try accepted(try cl.call(&.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init(host) } } }));
        try support.waitIdle(data);
    }
    return main;
}

fn flipByte(path: [:0]const u8, at: u64) !void {
    const fd = try sys.open(path, .read_write_create);
    defer sys.close(fd);
    var b: [1]u8 = undefined;
    _ = try sys.preadFull(fd, &b, at);
    b[0] ^= 0xff;
    try sys.pwriteAll(fd, &b, at);
}

test "the log and the saves rebuild the state, drop a torn write, and never forget an input" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-durable");
    defer tmp.remove();
    var buf: sys.PathBuf = undefined;
    const log_path = try tmp.sub(&buf, "engine/log");
    var a_buf: sys.PathBuf = undefined;
    const state_a = try tmp.sub(&a_buf, "engine/state.a");
    var b_buf: sys.PathBuf = undefined;
    const state_b = try tmp.sub(&b_buf, "engine/state.b");
    const opts: loop.Options = .{ .data = tmp.path(), .driver = mock.driver(), .save_every = 1000 };

    // A crash: the inputs replay from the log alone.
    var r = try support.Running.start(gpa, opts);
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    _ = try someCalls(cl, tmp.path(), &.{ "pypi.org", "api.github.com" });
    const digest = stateDigest(r.engine);
    const last_input = r.engine.state().last_input;
    cl.close();
    try r.kill(gpa);
    r = try support.Running.start(gpa, opts);
    try testing.expectEqualSlices(u8, &digest, &stateDigest(r.engine));
    try testing.expectEqual(last_input, r.engine.store.replayed);
    try r.kill(gpa);

    // A torn last slot is dropped, and only it.
    const size = (try sys.stat(log_path)).size;
    {
        const fd = try sys.open(log_path, .read_write_create);
        defer sys.close(fd);
        // The write stopped 50 bytes into the last slot's content.
        try sys.truncate(fd, size - core.limits.log_slot_size + 50);
    }
    r = try support.Running.start(gpa, opts);
    try testing.expect(r.engine.store.dropped_torn_tail);
    try testing.expectEqual(last_input - 1, r.engine.state().last_input);
    try testing.expectEqual(size - core.limits.log_slot_size, (try sys.stat(log_path)).size);
    try r.kill(gpa);

    // A damaged slot with a good one after it is not a torn write: the engine stops.
    try flipByte(log_path, core.limits.log_slot_size + 100);
    try startFails(error.LogDamaged, opts);
    try flipByte(log_path, core.limits.log_slot_size + 100);

    // A clean stop saves. If that save is found damaged, the save before and the slots kept since
    // rebuild the same state.
    r = try support.Running.start(gpa, opts);
    const before_save = stateDigest(r.engine);
    try r.stop(gpa);
    const newest = if ((try sys.stat(state_b)).size > 0) state_b else state_a;
    try flipByte(newest, 300);
    r = try support.Running.start(gpa, opts);
    try testing.expectEqualSlices(u8, &before_save, &stateDigest(r.engine));
    try r.stop(gpa);

    // A damaged save with inputs written after it: the engine stops rather than forget them.
    r = try support.Running.start(gpa, opts);
    const cl2 = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 0 });
    _ = try accepted(try cl2.call(&.{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("crates.io") } } }));
    try support.waitIdle(tmp.path());
    cl2.close();
    const newest_save = r.engine.store.newest;
    try r.kill(gpa);
    try flipByte(if (newest_save == .b) state_b else state_a, 300);
    try startFails(error.StateDamaged, opts);

    // Both saves damaged.
    try flipByte(if (newest_save == .b) state_a else state_b, 300);
    try startFails(error.StateDamaged, opts);
}

test "a saved state of a later format is refused by name" {
    var mock: drivers.MockDriver = .{};
    var tmp = try support.TmpDir.make("eng-format");
    defer tmp.remove();
    const opts: loop.Options = .{ .data = tmp.path(), .driver = mock.driver() };
    const e = try loop.Engine.start(gpa, opts);
    e.deinit(.clean);
    var buf: sys.PathBuf = undefined;
    const p = try tmp.sub(&buf, "engine/state.a");
    const fd = try sys.open(p, .read_write_create);
    defer sys.close(fd);
    var v: [2]u8 = undefined;
    std.mem.writeInt(u16, &v, 2, .little);
    try sys.pwriteAll(fd, &v, 8);
    try startFails(error.VersionUnsupported, opts);
}

// ---------------------------------------------------------------------------------------------
// Random histories
// ---------------------------------------------------------------------------------------------

const hosts_pool = [_][]const u8{ "pypi.org", "api.github.com", "registry.npmjs.org", "crates.io", "8.8.8.8" };

const World = struct {
    rng: std.Random,
    tmp: *const support.TmpDir,
    mock: *drivers.MockDriver,
    running: *support.Running,
    cl: *client_mod.Client,
    followers: [2]*client_mod.Follower,
    secrets_named: u32 = 0,

    fn pick(w: *World, comptime T: type, n: usize) T {
        return w.rng.uintLessThan(T, @intCast(@max(n, 1)));
    }

    fn snapshot(w: *World) !*client_mod.Projection {
        return switch (try w.cl.readValue(client_mod.Projection, &.{ .engine = .snapshot })) {
            .ok => |p| p,
            .refused => error.TestUnexpectedResult,
        };
    }

    fn status(w: *World) !answers.Status {
        const s = switch (try w.cl.readValue(answers.Status, &.{ .engine = .status })) {
            .ok => |p| p,
            .refused => return error.TestUnexpectedResult,
        };
        defer gpa.destroy(s);
        return s.*;
    }

    /// Waits until no operation is under way, then holds every follower against the engine's
    /// own state at the same event number.
    fn check(w: *World) !void {
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            const s = try w.status();
            if (s.operations == 0) break;
            if (tries > 400) return error.Timeout;
            sys.sleepMs(5);
        }
        const snap = try w.snapshot();
        defer gpa.destroy(snap);
        const want = core.projection.digest(snap);
        for (w.followers) |f| {
            tries = 0;
            while (@backingInt(f.projection.seq) != @backingInt(snap.seq) or f.projection.history != snap.history) : (tries += 1) {
                if (tries > 400) return error.Timeout;
                switch (try f.poll(20)) {
                    .none, .events, .resynced => {},
                }
                // A follower never runs ahead of the engine.
                try testing.expect(@backingInt(f.projection.seq) <= @backingInt(snap.seq) or f.projection.history != snap.history);
            }
            if (!std.mem.eql(u8, &want, &core.projection.digest(f.projection))) {
                const sj = try io.json.alloc(gpa, client_mod.Projection, snap);
                defer gpa.free(sj);
                const fj = try io.json.alloc(gpa, client_mod.Projection, f.projection);
                defer gpa.free(fj);
                if (sys.getenv("SILO_DUMP")) |d| {
                    var b1: sys.PathBuf = undefined;
                    var b2: sys.PathBuf = undefined;
                    try sys.writeFileAtomic(try sys.pathZ(&b1, "{s}", .{d}), "engine.json", sj);
                    try sys.writeFileAtomic(try sys.pathZ(&b2, "{s}", .{d}), "follower.json", fj);
                }
                return error.FollowerDiffers;
            }
        }
    }

    fn anyComputer(w: *World, snap: *const client_mod.Projection) api.ComputerId {
        if (snap.computers.len == 0) return @fromBackingInt(1 + w.pick(u64, 3));
        return snap.computers.items[w.pick(usize, snap.computers.len)].id;
    }

    fn step(w: *World) !void {
        const snap = try w.snapshot();
        defer gpa.destroy(snap);
        const computer = w.anyComputer(snap);
        var call: api.Call = undefined;
        switch (w.pick(u8, 14)) {
            0 => call = .{ .computers = .{ .setup = .{ .name = try api.Name.init("main"), .network_mode = .limited } } },
            1 => call = .{ .network = .{ .allow_host = .{ .computer = computer, .host = try api.Host.init(hosts_pool[w.pick(usize, hosts_pool.len)]) } } },
            2 => call = .{ .network = .{ .revoke_host = .{ .computer = computer, .host = try api.Host.init(hosts_pool[w.pick(usize, hosts_pool.len)]) } } },
            3 => call = .{ .network = .{ .set_mode = .{ .computer = computer, .mode = std.enums.values(api.NetworkMode)[w.pick(usize, 3)] } } },
            4 => {
                w.secrets_named += 1;
                var name_buf: [16]u8 = undefined;
                var hosts: api.SecretHosts = .{};
                try hosts.append(try api.Host.init(hosts_pool[w.pick(usize, hosts_pool.len)]));
                call = .{ .secrets = .{ .add = .{
                    .name = try api.SecretName.init(try std.fmt.bufPrint(&name_buf, "s{d}", .{w.secrets_named % 6})),
                    .allowed_hosts = hosts,
                    .value = try api.SecretValue.init("value"),
                } } };
            },
            5, 6 => {
                const secret: api.SecretId = if (snap.secrets.len == 0) @fromBackingInt(1) else snap.secrets.items[w.pick(usize, snap.secrets.len)].id;
                call = switch (w.pick(u8, 3)) {
                    0 => .{ .secrets = .{ .attach = .{ .secret = secret, .computer = computer, .env_var = try api.EnvVar.init("TOKEN") } } },
                    1 => .{ .secrets = .{ .detach = .{ .secret = secret, .computer = computer } } },
                    else => .{ .secrets = .{ .delete = .{ .secret = secret } } },
                };
            },
            7 => call = .{ .checkpoints = .{ .create = .{ .computer = computer, .label = null } } },
            8 => {
                var name_buf: [16]u8 = undefined;
                call = .{ .checkpoints = .{ .fork = .{
                    .computer = computer,
                    .checkpoint = @fromBackingInt(1 + w.pick(u64, 3)),
                    .name = try api.Name.init(try std.fmt.bufPrint(&name_buf, "fork-{d}", .{w.pick(u8, 4)})),
                } } };
            },
            9 => call = switch (w.pick(u8, 4)) {
                0 => .{ .computers = .{ .start = .{ .computer = computer } } },
                1 => .{ .computers = .{ .stop = .{ .computer = computer } } },
                2 => .{ .computers = .{ .pause = .{ .computer = computer } } },
                else => .{ .computers = .{ .drop = .{ .computer = computer } } },
            },
            10 => call = .{ .ports = .{ .open = .{ .computer = computer, .guest_port = 3000 + w.pick(u16, 3), .kind = .oneshot_callback } } },
            11 => {
                const port: api.PortId = if (snap.ports.len == 0) @fromBackingInt(1) else snap.ports.items[0].id;
                call = .{ .ports = .{ .close = .{ .port = port } } };
            },
            12 => {
                // A program inside asks to open a link; the user answers it.
                w.mock.observe(.{ .link_requested = .{ .computer = computer, .url = try api.Url.init("https://example.com/auth"), .callback_port = null } }) catch |err| switch (err) {
                    error.NoSink, error.Full => {},
                };
                try w.check();
                const s2 = try w.snapshot();
                defer gpa.destroy(s2);
                const link: api.LinkId = if (s2.links.len == 0) @fromBackingInt(1) else s2.links.items[0].id;
                call = if (w.pick(u8, 2) == 0) .{ .links = .{ .approve = .{ .link = link } } } else .{ .links = .{ .deny = .{ .link = link } } };
            },
            else => return w.restart(),
        }
        const number = w.cl.next_number;
        const reply = try w.cl.call(&call);
        try w.check();
        if (w.cl.next_number == number + 1) {
            // The same call again, with the same number, is answered the same and changes nothing.
            const before = try w.status();
            const again = try w.cl.send(try api.encodeToBuffer(api.Call, &call, &repeat_buf), number);
            try testing.expectEqualDeep(reply, again);
            const after = try w.status();
            try testing.expectEqual(before.last_input, after.last_input);
            try testing.expectEqual(before.last_event, after.last_event);
        }
    }

    fn restart(w: *World) !void {
        const how = w.pick(u8, 2);
        if (how == 0) try w.running.stop(gpa) else try w.running.kill(gpa);
        w.running = try support.Running.start(gpa, .{ .data = w.tmp.path(), .driver = w.mock.driver(), .clock_interval_ms = no_clock });
        try w.check();
    }
};

var repeat_buf: [api.body_size_max]u8 = undefined;
/// No tick of the clock during the test: every input is one the test made.
const no_clock = 3_600_000;

test "random calls, driver results and restarts: followers hold only states the engine had" {
    var tmp = try support.TmpDir.make("eng-random");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const seed = testing.random_seed;
    var prng: std.Random.DefaultPrng = .init(seed);
    var w: World = .{
        .rng = prng.random(),
        .tmp = &tmp,
        .mock = &mock,
        .running = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = no_clock }),
        .cl = undefined,
        .followers = undefined,
    };
    defer w.running.stop(gpa) catch {};
    w.cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer w.cl.close();
    w.followers[0] = try client_mod.Follower.open(gpa, tmp.path(), .{});
    defer w.followers[0].close();
    w.followers[1] = try client_mod.Follower.open(gpa, tmp.path(), .{});
    defer w.followers[1].close();
    errdefer std.debug.print("seed {d}\n", .{seed});

    var i: usize = 0;
    while (i < 60) : (i += 1) try w.step();
}
