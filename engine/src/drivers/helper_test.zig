//! The helper driver against fake helpers: each one holds its computer's lock and serves its
//! control socket in this process, as a booted `silo-helper` does, and answers as each test says.
//! The tests that launch a helper as a process of its own run only on a Mac, where the helper's
//! `posix_spawn` runs.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const storage = @import("storage");
const signin = @import("signin");
const driver_mod = @import("driver.zig");
const helper = @import("helper.zig");

const core = engine.core;
const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const c = std.c;
const lease_mod = helper_daemon.lease;
const lock_mod = helper_daemon.lock;
const control = helper_daemon.control;
const control_json = helper_daemon.control_json;
const testing = std.testing;

const Sink = driver_mod.Sink;
const EffectRow = driver_mod.EffectRow;
const Outcome = core.effects.DriverOutcome;
const HelperDriver = helper.HelperDriver;
const CommandTag = std.meta.Tag(control.Command);

// ---------------------------------------------------------------------------------------------
// A data directory of its own
// ---------------------------------------------------------------------------------------------

const Tmp = struct {
    buf: sys.PathBuf = undefined,
    len: usize = 0,

    /// A private directory short enough for the helpers' sockets under it.
    fn make() !Tmp {
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const env = sys.getenv("ATELIER_TMP");
        const base = if (env) |e| (if (e.len <= 48) e else "/tmp") else "/tmp";
        var t: Tmp = .{};
        const p = try sys.pathZ(&t.buf, "{s}/shd-{x}", .{ std.mem.trimEnd(u8, base, "/"), std.mem.readInt(u64, &rnd, .little) });
        t.len = p.len;
        try sys.mkdirExclusive(p);
        return t;
    }

    fn path(t: *const Tmp) [:0]const u8 {
        return t.buf[0..t.len :0];
    }

    fn sub(t: *const Tmp, buf: *sys.PathBuf, name: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ t.path(), name });
    }

    fn remove(t: *const Tmp) void {
        helper.removeTree(testing.allocator, t.path(), 6) catch |err| switch (err) {
            error.Failed => std.debug.print("the test directory {s} was not removed\n", .{t.path()}),
        };
    }
};

fn computerDir(buf: *sys.PathBuf, data: []const u8, id: u64) ![:0]const u8 {
    var name: [18]u8 = undefined;
    return sys.pathZ(buf, "{s}/computers/{s}", .{ data, lease_mod.folderName(&name, id) });
}

fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch return false;
    return true;
}

/// The generation the computer's lease names, or null when it does not read.
fn leasedGeneration(data: []const u8, id: u64) ?u64 {
    var buf: sys.PathBuf = undefined;
    const dir = computerDir(&buf, data, id) catch return null;
    const l = lease_mod.read(dir) catch return null;
    return l.generation;
}

/// A disk that formats as ext4, as a fork's scrub reads it.
fn writeBaseDisk(tmp: *const Tmp, buf: *sys.PathBuf) ![:0]const u8 {
    const img = try testing.allocator.alloc(u8, 40 * storage.image.block_size);
    defer testing.allocator.free(img);
    try storage.image.format(img, true);
    const p = try tmp.sub(buf, "base.raw");
    try sys.writeFileAtomic(tmp.path(), "base.raw", img);
    return p;
}

// ---------------------------------------------------------------------------------------------
// The engine's state, as a test makes it
// ---------------------------------------------------------------------------------------------

const Value = struct { id: core.ids.SecretId, value: []const u8 };

const World = struct {
    state: *core.State,
    values: [8]Value = undefined,
    n_values: usize = 0,

    fn make() !World {
        const st = try testing.allocator.create(core.State);
        st.init(@fromBackingInt(1));
        return .{ .state = st };
    }

    fn deinit(w: *World) void {
        testing.allocator.destroy(w.state);
    }

    fn view(w: *World) driver_mod.EngineView {
        return .{ .ctx = w, .state_fn = stateOf, .secret_value_fn = valueOf };
    }

    fn stateOf(ctx: *anyopaque) *const core.State {
        const w: *World = @ptrCast(@alignCast(ctx));
        return w.state;
    }

    fn valueOf(ctx: *anyopaque, id: core.ids.SecretId, out: []u8) ?[]const u8 {
        const w: *World = @ptrCast(@alignCast(ctx));
        for (w.values[0..w.n_values]) |v| if (v.id == id) {
            @memcpy(out[0..v.value.len], v.value);
            return out[0..v.value.len];
        };
        return null;
    }

    fn computer(w: *World, id: u64, name: []const u8, state: api.ComputerState, mode: api.NetworkMode, gen: u32) !void {
        try w.state.computers.append(.{
            .id = @fromBackingInt(id),
            .name = try api.ComputerName.init(name),
            .state = state,
            .network_mode = mode,
            .last_checkpoint = null,
            .parent_computer = null,
            .parent_checkpoint = null,
            .op = null,
            .hosts = .{},
            .helper_gen = gen,
            .policy_epoch = 1,
            .acked_epoch = 1,
        });
    }

    fn secret(w: *World, id: u64, name: []const u8, value: []const u8, host: []const u8) !void {
        var hosts: api.SecretHosts = .{};
        try hosts.append(try api.Host.init(host));
        try w.state.secrets.append(.{ .id = @fromBackingInt(id), .name = try api.SecretName.init(name), .hosts = hosts });
        w.values[w.n_values] = .{ .id = @fromBackingInt(id), .value = value };
        w.n_values += 1;
    }

    fn attach(w: *World, secret_id: u64, computer_id: u64) !void {
        try w.state.attachments.append(.{ .secret = @fromBackingInt(secret_id), .computer = @fromBackingInt(computer_id), .env_var = try api.EnvVar.init("TOKEN") });
    }

    fn operation(w: *World, id: u64, work: core.Work) !void {
        try w.state.operations.append(.{ .id = @fromBackingInt(id), .effect = @fromBackingInt(id), .work = work });
    }
};

var next_effect: u64 = 1000;

fn rowOf(effect: core.Effect) EffectRow {
    next_effect += 1;
    return .{ .id = @fromBackingInt(next_effect), .op = @fromBackingInt(next_effect), .effect = effect };
}

// ---------------------------------------------------------------------------------------------
// What the driver hands the sink
// ---------------------------------------------------------------------------------------------

const Seen = struct {
    observations: [32]driver_mod.Observation = undefined,
    n: usize = 0,

    fn add(s: *Seen, o: driver_mod.Observation) void {
        if (s.n < s.observations.len) s.observations[s.n] = o;
        s.n += 1;
    }

    fn all(s: *const Seen) []const driver_mod.Observation {
        return s.observations[0..@min(s.n, s.observations.len)];
    }

    fn exitOf(s: *const Seen, computer: u64) ?u32 {
        for (s.all()) |o| switch (o) {
            .computer_exited => |e| if (e.computer == cid(computer)) return e.helper_gen,
            .link_requested, .port_finished => {},
        };
        return null;
    }
};

/// The outcome of `row`, once the driver answered; what it saw meanwhile goes into `seen`.
fn outcomeOf(sink: *Sink, row: *const EffectRow, seen: *Seen) !Outcome {
    var waited: u32 = 0;
    while (waited < 20_000) : (waited += 5) {
        while (sink.take()) |p| switch (p) {
            .driver => |d| if (d.effect == row.id) return d.outcome,
            .observation => |o| seen.add(o),
        };
        sys.sleepMs(5);
    }
    std.debug.print("no answer to effect {d}\n", .{@backingInt(row.id)});
    return error.TestUnexpectedResult;
}

/// Waits until `want` holds of what the sink handed out, taking every observation into `seen`.
fn waitSeen(sink: *Sink, seen: *Seen, comptime want: fn (*const Seen) bool) !void {
    var waited: u32 = 0;
    while (waited < 10_000) : (waited += 5) {
        while (sink.take()) |p| switch (p) {
            .driver => {},
            .observation => |o| seen.add(o),
        };
        if (want(seen)) return;
        sys.sleepMs(5);
    }
    return error.TestUnexpectedResult;
}

// ---------------------------------------------------------------------------------------------
// A fake helper
// ---------------------------------------------------------------------------------------------

/// A booted helper of one computer, in this process: it holds the computer's lock, listens on
/// its socket, records each command, answers as the test set it, reports the generation its
/// lease names, and on `stop` lets its socket and its lock go. With `relaunch`, it comes up again
/// once the lease names a newer generation that may run and `needs` is there, as a helper
/// launched by the driver does.
const Fake = struct {
    data: []const u8,
    id: u64,
    relaunch: bool = false,
    /// A file that must exist before the helper comes up again: what its launch writes. With
    /// `needs_generation`, it must also name the generation the lease lets run, as
    /// `--generation <n>`.
    needs: ?[:0]const u8 = null,
    needs_generation: bool = false,

    mutex: sys.Mutex = .{},
    up: bool = false,
    held: ?lock_mod.Lock = null,
    listener: ?control.Listener = null,
    /// Counts each time the helper went down: a connection of an earlier run ends.
    run: u64 = 0,
    down_generation: u64 = 0,
    quit: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,
    conns: [32]?std.Thread = @splat(null),
    /// Set by a connection's thread as it ends: its place is taken again once joined.
    ended: [32]std.atomic.Value(bool) = @splat(.init(false)),
    events: [4]?sys.Fd = @splat(null),
    /// Failures the helper met on its own side: a test that sees one is not about the driver.
    troubles: u64 = 0,

    // What the helper answers.
    apply_reply: control.Reply = .ok,
    checkpoint_reply: control.Reply = .ok,
    open_port_reply: control.Reply = .ok,
    wipe_reply: control.Reply = .ok,
    pause_reply: control.Reply = .ok,
    fork_reply: control.Reply = .ok,
    /// Whether it hands the engine its lifeline, once per run, keeping the read end as
    /// gvproxy's guard does.
    gives_lifeline: bool = true,
    line_read: ?sys.Fd = null,
    /// Asks for a lifeline it refuses first, as while its gvproxy starts again.
    refuse_lifelines: u32 = 0,
    /// Lines handed over, and those of them the engine ended that were replaced since.
    lines_given: usize = 0,
    lines_ended: usize = 0,

    // What the helper was asked.
    counts: std.EnumArray(CommandTag, usize) = .initFill(0),
    policy: ?lease_mod.Policy = null,
    secret_id: u64 = 0,
    secret_value: [64]u8 = undefined,
    secret_len: usize = 0,
    secret_name: [64]u8 = undefined,
    secret_name_len: usize = 0,
    secret_placeholder: [64]u8 = undefined,
    secret_placeholder_len: usize = 0,
    secret_epoch: u64 = 0,
    detached: ?control.DetachSecret = null,
    wiped: u64 = 0,
    checkpointed: u64 = 0,
    port: u64 = 0,
    port_url: [256]u8 = undefined,
    port_url_len: usize = 0,
    fork_checkpoint: u64 = 0,
    fork_dir: [256]u8 = undefined,
    fork_dir_len: usize = 0,

    /// Starts the helper up, and its loop of connections.
    fn start(f: *Fake) !void {
        f.mutex.lock();
        const came = f.comeUp();
        f.mutex.unlock();
        if (!came) return error.HelperDidNotStart;
        try f.loop();
    }

    /// Starts the loop alone: the helper comes up once it is launched.
    fn loop(f: *Fake) !void {
        f.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{f});
    }

    fn lockPath(f: *const Fake, buf: *sys.PathBuf) ?[:0]const u8 {
        var dir_buf: sys.PathBuf = undefined;
        const dir = computerDir(&dir_buf, f.data, f.id) catch return null;
        return sys.pathZ(buf, "{s}/{s}", .{ dir, lock_mod.file_name }) catch null;
    }

    /// Takes the lock and listens; false when either fails. Under the mutex.
    fn comeUp(f: *Fake) bool {
        var lb: sys.PathBuf = undefined;
        const lp = f.lockPath(&lb) orelse return false;
        const taken = lock_mod.tryTake(lp) catch return false;
        var held = taken orelse return false;
        var sb: [socket.path_len_max + 1]u8 = undefined;
        const sp = control.socketPath(&sb, f.data, f.id) catch {
            held.release();
            return false;
        };
        f.listener = control.Listener.open(sp) catch {
            held.release();
            return false;
        };
        f.held = held;
        f.up = true;
        return true;
    }

    /// Goes down as a helper that exits: its socket, then its lock.
    fn goDown(f: *Fake) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.goDownLocked();
    }

    fn goDownLocked(f: *Fake) void {
        if (!f.up) return;
        if (f.listener) |*l| l.close();
        f.listener = null;
        if (f.held) |*h| h.release();
        f.held = null;
        f.up = false;
        f.run += 1;
        if (leasedGeneration(f.data, f.id)) |g| f.down_generation = g;
    }

    fn stop(f: *Fake) void {
        f.quit.store(true, .release);
        if (f.accept_thread) |t| t.join();
        for (&f.conns) |*t| if (t.*) |th| {
            th.join();
            t.* = null;
        };
        f.goDown();
        if (f.line_read) |fd| sys.close(fd);
        f.line_read = null;
    }

    /// Sends `r` on every connection that pinged, as a helper tells what it saw.
    fn emit(f: *Fake, r: control.Reply) !void {
        f.mutex.lock();
        defer f.mutex.unlock();
        var out: [1024]u8 = undefined;
        const line = try control_json.writeLine(&out, r);
        var sent = false;
        for (f.events) |e| if (e) |fd| {
            socket.sendAll(fd, line) catch continue;
            sent = true;
        };
        if (!sent) return error.NoListener;
    }

    fn pinged(f: *Fake) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        for (f.events) |e| if (e != null) return true;
        return false;
    }

    fn acceptLoop(f: *Fake) void {
        while (!f.quit.load(.acquire)) {
            f.mutex.lock();
            const conn = if (f.listener) |*l| (l.accept() catch null) else null;
            if (!f.up and f.relaunch) {
                if (leasedRun(f.data, f.id)) |g| if (g > f.down_generation and f.launched(g) and !f.comeUp()) {
                    f.troubles += 1;
                };
            }
            f.mutex.unlock();
            if (conn) |fd| {
                const placed = for (&f.conns, &f.ended, 0..) |*t, *done, i| {
                    if (t.*) |th| {
                        if (!done.load(.acquire)) continue;
                        th.join();
                        t.* = null;
                    }
                    done.store(false, .release);
                    t.* = std.Thread.spawn(.{}, serveAt, .{ f, fd, i }) catch null;
                    break t.* != null;
                } else false;
                if (!placed) sys.close(fd);
                continue;
            }
            sys.sleepMs(2);
        }
    }

    fn launched(f: *const Fake, generation: u64) bool {
        const p = f.needs orelse return true;
        if (!f.needs_generation) return exists(p);
        const text = sys.readFileAlloc(testing.allocator, p, 4096) catch return false;
        defer testing.allocator.free(text);
        var want_buf: [40]u8 = undefined;
        const want = std.fmt.bufPrint(&want_buf, "--generation {d} ", .{generation}) catch return false;
        return holds(text, want);
    }

    fn serveAt(f: *Fake, fd: sys.Fd, i: usize) void {
        defer f.ended[i].store(true, .release);
        f.serve(fd);
    }

    fn serve(f: *Fake, fd: sys.Fd) void {
        defer sys.close(fd);
        f.mutex.lock();
        const my_run = f.run;
        f.mutex.unlock();
        const buf = testing.allocator.alloc(u8, control.frame_max) catch return;
        defer testing.allocator.free(buf);
        const scratch = testing.allocator.alignedAlloc(u8, .fromByteUnits(control_json.scratch_align), control.scratch_size) catch return;
        defer testing.allocator.free(scratch);
        var len: usize = 0;
        defer f.forgetEvents(fd);
        while (!f.quit.load(.acquire)) {
            f.mutex.lock();
            const same = f.run == my_run;
            f.mutex.unlock();
            if (!same) return;
            var pfd = [_]socket.PollFd{.{ .fd = fd, .events = socket.poll_in, .revents = 0 }};
            if (c.poll(&pfd, 1, 10) <= 0) continue;
            const got = socket.recvSome(fd, buf[len..]) catch return;
            const n = got orelse continue;
            if (n == 0) return;
            len += n;
            while (std.mem.indexOfScalar(u8, buf[0..len], '\n')) |nl| {
                const cmd = control_json.parse(control.Command, buf[0..nl], scratch) catch return;
                switch (cmd) {
                    // Answered with a descriptor, which ends the connection.
                    .lifeline => return f.giveLifeline(fd),
                    else => {},
                }
                const ends = f.handle(fd, cmd);
                std.mem.copyForwards(u8, buf[0 .. len - nl - 1], buf[nl + 1 .. len]);
                len -= nl + 1;
                if (ends) {
                    f.goDown();
                    return;
                }
            }
        }
    }

    /// Hands the write end of a new lifeline over `fd`, or refuses with one byte. A line is
    /// handed over once; once the engine ended it, gvproxy starts again on a fresh one, which
    /// is handed over in its turn.
    fn giveLifeline(f: *Fake, fd: sys.Fd) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.counts.getPtr(.lifeline).* += 1;
        if (f.refuse_lifelines > 0) f.refuse_lifelines -= 1 else if (f.gives_lifeline) {
            const free = if (f.line_read) |old| lineDone(old) else true;
            if (free) return f.handOver(fd);
        }
        socket.sendAll(fd, "x") catch |err| switch (err) {
            error.SendFailed => f.troubles += 1,
        };
    }

    fn handOver(f: *Fake, fd: sys.Fd) void {
        if (f.line_read) |old| {
            sys.close(old);
            f.line_read = null;
            f.lines_ended += 1;
        }
        var pipe: [2]sys.Fd = undefined;
        if (c.pipe(&pipe) != 0) {
            f.troubles += 1;
            return;
        }
        // The helper keeps no copy of the write end once it is sent.
        defer sys.close(pipe[1]);
        control.sendFd(fd, pipe[1]) catch |err| switch (err) {
            error.SendFailed => {
                f.troubles += 1;
                sys.close(pipe[0]);
                return;
            },
        };
        f.line_read = pipe[0];
        f.lines_given += 1;
    }

    /// Whether the line whose read end is `fd` ended: the engine closed its end.
    fn lineDone(fd: sys.Fd) bool {
        const ready = socket.pollReadable(fd, 0) catch return false;
        if (!ready) return false;
        var b: [1]u8 = undefined;
        return c.read(fd, &b, 1) == 0;
    }

    /// How many lines the engine ended, waiting up to `wait_ms` for there to be `want`.
    fn linesEnded(f: *Fake, want: usize, wait_ms: u32) usize {
        var waited: u32 = 0;
        while (true) : (waited += 5) {
            f.mutex.lock();
            const now = f.lines_ended + @intFromBool(if (f.line_read) |fd| lineDone(fd) else false);
            f.mutex.unlock();
            if (now >= want or waited >= wait_ms) return now;
            sys.sleepMs(5);
        }
    }

    /// How many lines were handed over, waiting up to `wait_ms` for there to be `want`.
    fn linesGiven(f: *Fake, want: usize, wait_ms: u32) usize {
        var waited: u32 = 0;
        while (true) : (waited += 5) {
            f.mutex.lock();
            const now = f.lines_given;
            f.mutex.unlock();
            if (now >= want or waited >= wait_ms) return now;
            sys.sleepMs(5);
        }
    }

    fn forgetEvents(f: *Fake, fd: sys.Fd) void {
        f.mutex.lock();
        defer f.mutex.unlock();
        for (&f.events) |*e| if (e.*) |held| if (held == fd) {
            e.* = null;
        };
    }

    /// Records `cmd` and answers it; true when the helper then exits.
    fn handle(f: *Fake, fd: sys.Fd, cmd: control.Command) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        f.counts.getPtr(std.meta.activeTag(cmd)).* += 1;
        var r: control.Reply = .ok;
        switch (cmd) {
            .ping => for (&f.events) |*e| if (e.* == null) {
                e.* = fd;
                break;
            },
            .status => r = if (leasedGeneration(f.data, f.id)) |gen|
                .{ .status = .{ .generation = gen, .phase = .booted, .policy_epoch = if (f.policy) |p| p.epoch else 1 } }
            else
                .{ .err = .{ .code = .failed } },
            .apply_policy => |a| {
                r = f.apply_reply;
                switch (r) {
                    .ok => f.policy = a.policy(),
                    .err, .status, .link_requested, .port_finished => {},
                }
            },
            .attach_secret => |a| {
                f.secret_id = a.id;
                f.secret_epoch = a.epoch;
                @memcpy(f.secret_value[0..a.value.len], a.value);
                f.secret_len = a.value.len;
                @memcpy(f.secret_name[0..a.name.len], a.name);
                f.secret_name_len = a.name.len;
                @memcpy(f.secret_placeholder[0..a.placeholder.len], a.placeholder);
                f.secret_placeholder_len = a.placeholder.len;
            },
            .detach_secret => |d| f.detached = d,
            .wipe_secret => |w| {
                r = f.wipe_reply;
                f.wiped = w.id;
            },
            .checkpoint => |k| {
                r = f.checkpoint_reply;
                f.checkpointed = k.id;
            },
            .open_port => |o| {
                r = f.open_port_reply;
                f.port = o.port_id;
                @memcpy(f.port_url[0..o.link_url.len], o.link_url);
                f.port_url_len = o.link_url.len;
            },
            .close_port => |k| f.port = k.port_id,
            .fork => |k| {
                r = f.fork_reply;
                f.fork_checkpoint = k.target_id;
                @memcpy(f.fork_dir[0..k.dest_dir.len], k.dest_dir);
                f.fork_dir_len = k.dest_dir.len;
            },
            .pause => r = f.pause_reply,
            .@"resume", .restore, .connect, .stop, .lifeline => {},
        }
        var out: [1024]u8 = undefined;
        const line = control_json.writeLine(&out, r) catch |err| switch (err) {
            error.TooLong, error.BadText => {
                f.troubles += 1;
                return false;
            },
        };
        socket.sendAll(fd, line) catch |err| switch (err) {
            error.SendFailed => f.troubles += 1,
        };
        return switch (cmd) {
            .stop => true,
            .ping, .status, .apply_policy, .attach_secret, .detach_secret, .wipe_secret, .checkpoint => false,
            .open_port, .close_port, .pause, .@"resume", .restore, .fork, .connect, .lifeline => false,
        };
    }

    fn asked(f: *Fake, tag: CommandTag) usize {
        f.mutex.lock();
        defer f.mutex.unlock();
        return f.counts.get(tag);
    }

    fn isUp(f: *Fake) bool {
        f.mutex.lock();
        defer f.mutex.unlock();
        return f.up;
    }
};

/// The generation the lease lets run, or null when it lets none run or does not read.
fn leasedRun(data: []const u8, id: u64) ?u64 {
    var buf: sys.PathBuf = undefined;
    const dir = computerDir(&buf, data, id) catch return null;
    const l = lease_mod.read(dir) catch return null;
    return if (l.run) l.generation else null;
}

/// A runner that records the link it was asked to open, and opens nothing.
const Opened = struct {
    calls: usize = 0,
    args: [2][512]u8 = undefined,
    lens: [2]usize = .{ 0, 0 },
    path: [64]u8 = undefined,
    path_len: usize = 0,

    fn runner(o: *Opened) signin.opener.Runner {
        return .{ .ctx = o, .run = run };
    }

    fn run(ctx: *anyopaque, path: []const u8, args: []const []const u8) signin.opener.RunError!void {
        const o: *Opened = @ptrCast(@alignCast(ctx));
        o.calls += 1;
        @memcpy(o.path[0..path.len], path);
        o.path_len = path.len;
        for (args[0..@min(args.len, 2)], 0..) |a, i| {
            @memcpy(o.args[i][0..a.len], a);
            o.lens[i] = a.len;
        }
    }
};

/// One test's world: a data directory, a base disk, the engine's state, a sink and a driver.
const Bench = struct {
    tmp: Tmp,
    base_buf: sys.PathBuf = undefined,
    world: World,
    sink: *Sink,
    driver: *HelperDriver,
    opened: Opened = .{},
    seen: Seen = .{},

    fn make(self: *Bench, tune: anytype) !void {
        self.* = .{ .tmp = try Tmp.make(), .world = undefined, .sink = undefined, .driver = undefined };
        errdefer self.tmp.remove();
        const base = try writeBaseDisk(&self.tmp, &self.base_buf);
        self.world = try World.make();
        errdefer self.world.deinit();
        self.sink = try testing.allocator.create(Sink);
        errdefer testing.allocator.destroy(self.sink);
        self.sink.* = .{};
        var config: helper.Config = .{
            .data_dir = self.tmp.path(),
            .helper_bin = "/usr/bin/false",
            .base_disk_path = base,
            .opener_runner = self.opened.runner(),
            .start_timeout_ms = 3_000,
            .cmd_timeout_ms = 2_000,
            .poll_ms = 5,
            .workers = 3,
        };
        inline for (@typeInfo(@TypeOf(tune)).@"struct".field_names) |name| @field(config, name) = @field(tune, name);
        self.driver = try HelperDriver.init(testing.allocator, config);
        self.driver.driver().attach(self.sink);
        self.driver.driver().setView(self.world.view());
    }

    fn deinit(self: *Bench) void {
        self.driver.driver().setView(null);
        self.driver.driver().attach(null);
        self.driver.deinit();
        testing.allocator.destroy(self.sink);
        self.world.deinit();
        self.tmp.remove();
    }

    fn run(self: *Bench, effect: core.Effect) !Outcome {
        const r = rowOf(effect);
        return self.runRow(&r);
    }

    fn runRow(self: *Bench, r: *const EffectRow) !Outcome {
        self.driver.driver().issue(r, self.sink);
        return outcomeOf(self.sink, r, &self.seen);
    }

    /// Sets computer `id` up through the driver, as the engine does first.
    fn setUp(self: *Bench, id: u64, name: []const u8, mode: api.NetworkMode) !void {
        try self.world.computer(id, name, .setting_up, mode, 0);
        try testing.expectEqual(ok, try self.run(.{ .setup_computer = .{ .computer = @fromBackingInt(id), .name = try api.ComputerName.init(name), .network_mode = mode } }));
    }

    fn fake(self: *Bench, f: *Fake, id: u64) !void {
        f.* = .{ .data = self.tmp.path(), .id = id };
        try f.start();
    }

    fn leaseOf(self: *Bench, id: u64) !lease_mod.Lease {
        var buf: sys.PathBuf = undefined;
        return lease_mod.read(try computerDir(&buf, self.tmp.path(), id));
    }

    fn computerRow(self: *Bench, i: usize) *api.ComputerRow {
        return &self.world.state.computers.items[i];
    }
};

const ok: Outcome = .ok;
const failed: Outcome = .{ .failed = .failed };

fn cid(n: u64) core.ids.ComputerId {
    return @fromBackingInt(n);
}

fn readAll(path: [:0]const u8) ![]u8 {
    return sys.readFileAlloc(testing.allocator, path, 1 << 24);
}

fn holds(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

test "a setup makes the computer's private folder, its disk from the base, its lease and its SSH entry" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(7, "main", .limited);
    var buf: sys.PathBuf = undefined;
    const dir = try computerDir(&buf, b.tmp.path(), 7);
    try testing.expectEqual(@as(u32, 0o700), (try sys.stat(dir)).mode & 0o777);
    var h_buf: sys.PathBuf = undefined;
    try testing.expectEqual(@as(u32, 0o700), (try sys.stat(try b.tmp.sub(&h_buf, "h"))).mode & 0o777);
    // The disk is the base's, byte for byte.
    var disk_buf: sys.PathBuf = undefined;
    const disk = try readAll(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir}));
    defer testing.allocator.free(disk);
    var base_buf: sys.PathBuf = undefined;
    const base = try readAll(try b.tmp.sub(&base_buf, "base.raw"));
    defer testing.allocator.free(base);
    try testing.expectEqualSlices(u8, base, disk);
    // The lease names the computer, lets no helper run yet, and holds its mode.
    const l = try b.leaseOf(7);
    try testing.expectEqual(@as(u64, 7), l.computer);
    try testing.expect(!l.run);
    switch (l.policy.mode) {
        .limited => {},
        .closed, .open => return error.TestUnexpectedResult,
    }
    // The managed SSH entries hold the computer, through `silo proxy`.
    var ssh_buf: sys.PathBuf = undefined;
    const text = try readAll(try sys.pathZ(&ssh_buf, "{s}/ssh/config", .{b.tmp.path()}));
    defer testing.allocator.free(text);
    try testing.expect(holds(text, "\nHost main\n"));
    try testing.expect(holds(text, "proxy 7 --data"));
    // The same setup again, after a restart, is the same request: done, and nothing changes.
    try testing.expectEqual(ok, try b.run(.{ .setup_computer = .{ .computer = cid(7), .name = try api.ComputerName.init("main"), .network_mode = .limited } }));
}

test "a setup whose base disk does not read fails, and leaves no disk" {
    var b: Bench = undefined;
    try b.make(.{ .base_disk_path = "/nonexistent/base.raw" });
    defer b.deinit();
    try b.world.computer(1, "main", .setting_up, .open, 0);
    try testing.expectEqual(failed, try b.run(.{ .setup_computer = .{ .computer = cid(1), .name = try api.ComputerName.init("main"), .network_mode = .open } }));
    var buf: sys.PathBuf = undefined;
    const dir = try computerDir(&buf, b.tmp.path(), 1);
    var disk_buf: sys.PathBuf = undefined;
    try testing.expect(!exists(try sys.pathZ(&disk_buf, "{s}/disk.raw", .{dir})));
}

test "a start leases the generation and its policy, finds its helper booted, and hands it every secret attached" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(3, "main", .limited);
    try b.computerRow(0).hosts.append(try api.Host.init("example.com"));
    b.computerRow(0).state = .starting;
    try b.world.secret(5, "gh", "ghp_value", "api.github.com");
    try b.world.attach(5, 3);
    var f: Fake = undefined;
    try b.fake(&f, 3);
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(3), .helper_gen = 4, .policy_epoch = 2 } }));
    const l = try b.leaseOf(3);
    try testing.expectEqual(@as(u64, 4), l.generation);
    try testing.expect(l.run);
    try testing.expectEqual(@as(u64, 2), l.policy.epoch);
    try testing.expect(l.policy.allows("example.com"));
    try testing.expect(!l.policy.allows("other.example.com"));
    try testing.expect(l.attaches(5));
    // The secret reached the helper with its name and placeholder, before the start was done.
    try testing.expectEqual(@as(u64, 5), f.secret_id);
    try testing.expectEqualStrings("ghp_value", f.secret_value[0..f.secret_len]);
    try testing.expectEqualStrings("gh", f.secret_name[0..f.secret_name_len]);
    try testing.expectEqualStrings("silo-secret-5", f.secret_placeholder[0..f.secret_placeholder_len]);
    try testing.expectEqual(@as(?u32, 4), b.driver.watching(3));
}

test "a start whose helper cannot be launched is given up, its lease fenced, and fails since the lock is free" {
    var b: Bench = undefined;
    try b.make(.{ .start_timeout_ms = 200, .helper_bin = "/nonexistent/silo-helper" });
    defer b.deinit();
    try b.setUp(2, "main", .open);
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(2), .helper_gen = 1, .policy_epoch = 1 } }));
    const l = try b.leaseOf(2);
    try testing.expect(!l.run);
    try testing.expect(l.fence_effect != 0);
    try testing.expect(b.driver.watching(2) == null);
}

test "a policy reaches the lease and the running helper; a stopped computer's lease alone, read when it starts" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .limited);
    try b.setUp(2, "work", .limited);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    b.computerRow(0).state = .starting;
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    // Allowed: in the lease and applied.
    try testing.expectEqual(ok, try b.run(.{ .allow_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("example.com") }, .epoch = 3 } }));
    try testing.expect((try b.leaseOf(1)).policy.allows("example.com"));
    try testing.expectEqual(@as(u64, 3), f.policy.?.epoch);
    try testing.expect(f.policy.?.allows("example.com"));
    // The engine's row holds the host from now on.
    try b.computerRow(0).hosts.append(try api.Host.init("example.com"));
    // Revoked: gone from both.
    try testing.expectEqual(ok, try b.run(.{ .revoke_host = .{ .change = .{ .computer = cid(1), .host = try api.Host.init("example.com") }, .epoch = 4, .narrowing = true } }));
    try testing.expect(!(try b.leaseOf(1)).policy.allows("example.com"));
    try testing.expect(!f.policy.?.allows("example.com"));
    // A mode set.
    try testing.expectEqual(ok, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 5, .narrowing = true } }));
    try testing.expect(!(try b.leaseOf(1)).policy.allows("anything.example.com"));
    try testing.expectEqual(@as(u64, 5), f.policy.?.epoch);
    // A narrowing the helper does not apply fails; its lease holds it all the same.
    f.apply_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 6, .narrowing = true } }));
    try testing.expectEqual(@as(u64, 6), (try b.leaseOf(1)).policy.epoch);
    // A stopped computer: its lease alone.
    try testing.expectEqual(ok, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(2), .mode = .open }, .epoch = 2 } }));
    const l2 = try b.leaseOf(2);
    try testing.expect(l2.policy.allows("anything.example.com"));
    try testing.expectEqual(@as(u64, 2), l2.policy.epoch);
    // An older policy never takes the place of a newer one in a lease.
    try testing.expectEqual(ok, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(2), .mode = .closed }, .epoch = 1 } }));
    try testing.expect((try b.leaseOf(2)).policy.allows("anything.example.com"));
}

test "a secret is attached, detached and deleted on every holder, and a holder that fails the wipe fails the delete" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "one", .open);
    try b.setUp(2, "two", .open);
    try b.setUp(3, "three", .open);
    try b.world.secret(9, "key", "sk-ant-secret", "api.anthropic.com");
    var f1: Fake = undefined;
    try b.fake(&f1, 1);
    defer f1.stop();
    var f2: Fake = undefined;
    try b.fake(&f2, 2);
    defer f2.stop();
    // Attached to a running computer: leased and handed over at once.
    try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } }));
    try testing.expectEqualStrings("sk-ant-secret", f1.secret_value[0..f1.secret_len]);
    try testing.expectEqual(@as(u64, 2), f1.secret_epoch);
    try testing.expect((try b.leaseOf(1)).attaches(9));
    // Attached to a stopped one: leased, for its start.
    try testing.expectEqual(ok, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(3), .env_var = try api.EnvVar.init("KEY") }, .epoch = 2 } }));
    try testing.expect((try b.leaseOf(3)).attaches(9));
    try testing.expectEqual(@as(usize, 0), f2.asked(.attach_secret));
    // A secret whose value the engine does not hold is never attached.
    try b.world.state.secrets.append(.{ .id = @fromBackingInt(10), .name = try api.SecretName.init("gone"), .hosts = .{} });
    try testing.expectEqual(failed, try b.run(.{ .attach_secret = .{ .change = .{ .secret = @fromBackingInt(10), .computer = cid(1), .env_var = try api.EnvVar.init("GONE") }, .epoch = 3 } }));
    try testing.expect(!(try b.leaseOf(1)).attaches(10));
    // Detached: out of the lease, and the helper told with its epoch.
    try testing.expectEqual(ok, try b.run(.{ .detach_secret = .{ .change = .{ .secret = @fromBackingInt(9), .computer = cid(1) }, .epoch = 4 } }));
    try testing.expect(!(try b.leaseOf(1)).attaches(9));
    try testing.expectEqual(@as(u64, 4), f1.detached.?.epoch);
    // Deleted from every holder: the running ones wipe it, the stopped one's lease drops it.
    var holders: api.List(core.ids.ComputerId, core.limits.computers) = .{};
    for ([_]u64{ 1, 2, 3 }) |h| try holders.append(cid(h));
    try testing.expectEqual(ok, try b.run(.{ .delete_secret = .{ .secret = @fromBackingInt(9), .holders = holders } }));
    try testing.expectEqual(@as(u64, 9), f1.wiped);
    try testing.expectEqual(@as(u64, 9), f2.wiped);
    try testing.expect(!(try b.leaseOf(3)).attaches(9));
    // A running holder that fails the wipe has not confirmed it.
    f2.wipe_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .delete_secret = .{ .secret = @fromBackingInt(9), .holders = holders } }));
}

test "pause, resume, a checkpoint by the running helper, a stop, a checkpoint of the stopped disk, a restore, a fork and a drop" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .pause_computer = .{ .computer = cid(1) } }));
    try testing.expectEqual(ok, try b.run(.{ .resume_computer = .{ .computer = cid(1) } }));
    try testing.expectEqual(@as(usize, 1), f.asked(.pause));
    try testing.expectEqual(@as(usize, 1), f.asked(.@"resume"));
    // Running: the helper takes the checkpoint.
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(3), .label = null, .trigger = .asked } }));
    try testing.expectEqual(@as(u64, 3), f.checkpointed);
    f.checkpoint_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .label = null, .trigger = .asked } }));
    // Stopped: its lock is free, and its lease lets no helper run.
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    try testing.expect(!f.isUp());
    try testing.expect(!(try b.leaseOf(1)).run);
    try testing.expect(b.driver.watching(1) == null);
    // A paused computer's helper that is gone cannot be resumed.
    try testing.expectEqual(failed, try b.run(.{ .resume_computer = .{ .computer = cid(1) } }));
    // A stopped computer's checkpoint is taken of its disk here, once.
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));
    var buf: sys.PathBuf = undefined;
    const dir = try computerDir(&buf, b.tmp.path(), 1);
    var idx_buf: sys.PathBuf = undefined;
    try testing.expect(exists(try sys.pathZ(&idx_buf, "{s}/ckpt-000000000007.idx", .{dir})));
    // The save a restore takes first, then the restore: the swap is marked by its effect.
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .label = null, .trigger = .before_restore } }));
    try b.world.operation(50, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .before = .stopped, .save = .{ .checkpoint = @fromBackingInt(8), .taken = true }, .helper_gen = 2 } });
    const restore: EffectRow = .{ .id = @fromBackingInt(50), .op = @fromBackingInt(50), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .save = @fromBackingInt(8), .helper_gen = 2 } } };
    try testing.expectEqual(ok, try b.runRow(&restore));
    try testing.expectEqual(@as(u64, 50), (try b.leaseOf(1)).disk);
    try testing.expect(!(try b.leaseOf(1)).run);
    var base_buf: sys.PathBuf = undefined;
    try testing.expect(exists(try sys.pathZ(&base_buf, "{s}/base-000000000008.raw", .{dir})));
    // Asked again, the swap is not run twice.
    try testing.expectEqual(ok, try b.runRow(&restore));
    // A checkpoint it never took is unknown.
    try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.run(.{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(99), .save = @fromBackingInt(8), .helper_gen = 3 } }));
    // A fork of the stopped computer from its checkpoint: its own folder, disk and lease.
    try b.world.computer(2, "fork", .setting_up, .open, 0);
    try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(2), .name = try api.ComputerName.init("fork") } }));
    var fork_buf: sys.PathBuf = undefined;
    const fork_dir = try computerDir(&fork_buf, b.tmp.path(), 2);
    var fork_disk: sys.PathBuf = undefined;
    try testing.expect(exists(try sys.pathZ(&fork_disk, "{s}/disk.raw", .{fork_dir})));
    try testing.expectEqual(@as(u64, 2), (try b.leaseOf(2)).computer);
    try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(98), .fork = cid(3), .name = try api.ComputerName.init("other") } }));
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_path = try sys.pathZ(&ssh_buf, "{s}/ssh/config", .{b.tmp.path()});
    {
        const text = try readAll(ssh_path);
        defer testing.allocator.free(text);
        try testing.expect(holds(text, "\nHost fork\n"));
    }
    // Dropped: its folder gone, and its SSH entry.
    try testing.expectEqual(ok, try b.run(.{ .drop_computer = .{ .computer = cid(2) } }));
    try testing.expect(!exists(fork_dir));
    const text = try readAll(ssh_path);
    defer testing.allocator.free(text);
    try testing.expect(!holds(text, "\nHost fork\n"));
    try testing.expect(holds(text, "\nHost main\n"));
}

test "a fork of a running source is made by its helper, from the checkpoint asked, in the fork's own folder" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    try b.world.computer(2, "fork", .setting_up, .open, 0);
    try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(2), .name = try api.ComputerName.init("fork") } }));
    var buf: sys.PathBuf = undefined;
    const fork_dir = try computerDir(&buf, b.tmp.path(), 2);
    try testing.expectEqual(@as(u64, 7), f.fork_checkpoint);
    try testing.expectEqualStrings(fork_dir, f.fork_dir[0..f.fork_dir_len]);
    try testing.expectEqual(@as(u32, 0o700), (try sys.stat(fork_dir)).mode & 0o777);
    try testing.expectEqual(@as(u64, 2), (try b.leaseOf(2)).computer);
    var ssh_buf: sys.PathBuf = undefined;
    const text = try readAll(try sys.pathZ(&ssh_buf, "{s}/ssh/config", .{b.tmp.path()}));
    defer testing.allocator.free(text);
    try testing.expect(holds(text, "\nHost fork\n"));
    // A fork the helper does not make fails, and no lease is written for it.
    f.fork_reply = .{ .err = .{ .code = .failed } };
    try b.world.computer(3, "other", .setting_up, .open, 0);
    try testing.expectEqual(failed, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(3), .name = try api.ComputerName.init("other") } }));
    try testing.expectError(error.NotFound, b.leaseOf(3));
    try testing.expectEqual(@as(usize, 2), f.asked(.fork));
}

test "a restore whose swap committed before the engine stopped, its lease not yet written, is the same request" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .open);
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } }));
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(8), .label = null, .trigger = .before_restore } }));
    // The swap runs and commits; the engine stops before the lease takes the restore's effect.
    var buf: sys.PathBuf = undefined;
    const dir = try computerDir(&buf, b.tmp.path(), 1);
    try helper.markRestore(dir, 80, 8);
    {
        var posix = try storage.io.PosixStorageIo.init(dir);
        defer posix.deinit();
        const s = posix.storage();
        const chain = try storage.chain.Chain.load(s);
        var store = try storage.Store.init(testing.allocator, s, .{}, .{ .kept = chain.deltaIds() });
        defer store.deinit();
        try storage.restore.run(&store, 7, 8);
    }
    try testing.expectEqual(@as(u64, 0), (try b.leaseOf(1)).disk);
    // Issued again after the restart: the swap is not run twice, and the lease takes it.
    try b.world.operation(80, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .before = .stopped, .save = .{ .checkpoint = @fromBackingInt(8), .taken = true }, .helper_gen = 2 } });
    const restore: EffectRow = .{ .id = @fromBackingInt(80), .op = @fromBackingInt(80), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(7), .save = @fromBackingInt(8), .helper_gen = 2 } } };
    try testing.expectEqual(ok, try b.runRow(&restore));
    try testing.expectEqual(@as(u64, 80), (try b.leaseOf(1)).disk);
    var mark_buf: sys.PathBuf = undefined;
    try testing.expect(!exists(try sys.pathZ(&mark_buf, "{s}/{s}", .{ dir, helper.restore_mark_name })));
    // Another restore that names the same save is not taken for this one's swap.
    try testing.expectEqual(Outcome{ .failed = .unknown_checkpoint }, try b.run(.{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(99), .save = @fromBackingInt(8), .helper_gen = 3 } }));
}

test "a port opens with its sign-in's link, a port taken is port_busy, a port closes, and a link opens in the browser" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    const link = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcb&state=s";
    const open_link: core.effects.OpenLink = .{ .link = @fromBackingInt(1), .computer = cid(1), .url = try api.Url.init(link) };
    const port: core.effects.OpenPort = .{ .port = @fromBackingInt(6), .computer = cid(1), .guest_port = 5000, .host_port = 5000, .kind = .oneshot_callback };
    try b.world.operation(60, .{ .bind_callback = .{ .link = open_link, .port = port, .requested_awake_ns = 0, .port_finished = false, .helper_gen = 1 } });
    const bind: EffectRow = .{ .id = @fromBackingInt(60), .op = @fromBackingInt(60), .effect = .{ .open_port = port } };
    try testing.expectEqual(ok, try b.runRow(&bind));
    try testing.expectEqual(@as(u64, 6), f.port);
    try testing.expectEqualStrings(link, f.port_url[0..f.port_url_len]);
    // Refused: another program holds the port.
    f.open_port_reply = .{ .err = .{ .code = .refused } };
    const again: EffectRow = .{ .id = @fromBackingInt(61), .op = @fromBackingInt(60), .effect = .{ .open_port = port } };
    try testing.expectEqual(Outcome{ .failed = .port_busy }, try b.runRow(&again));
    // A port with no sign-in's link is one no helper forwards.
    try testing.expectEqual(failed, try b.run(.{ .open_port = .{ .port = @fromBackingInt(7), .computer = cid(1), .guest_port = 8080, .host_port = 8080, .kind = .forward } }));
    // Closed.
    try b.world.operation(62, .{ .close_port = .{ .port = @fromBackingInt(6), .computer = cid(1), .port_finished = false, .helper_gen = 1 } });
    const close: EffectRow = .{ .id = @fromBackingInt(62), .op = @fromBackingInt(62), .effect = .{ .close_port = .{ .port = @fromBackingInt(6) } } };
    try testing.expectEqual(ok, try b.runRow(&close));
    try testing.expectEqual(@as(usize, 1), f.asked(.close_port));
    // The link opens with `open -- <link>`, the link one argument; a link not to open never does.
    try testing.expectEqual(ok, try b.run(.{ .open_link = open_link }));
    try testing.expectEqual(@as(usize, 1), b.opened.calls);
    try testing.expectEqualStrings(signin.opener.open_path, b.opened.path[0..b.opened.path_len]);
    try testing.expectEqualStrings("--", b.opened.args[0][0..b.opened.lens[0]]);
    try testing.expectEqualStrings(link, b.opened.args[1][0..b.opened.lens[1]]);
    try testing.expectEqual(failed, try b.run(.{ .open_link = .{ .link = @fromBackingInt(2), .computer = cid(1), .url = try api.Url.init("http://127.0.0.1/steal") } }));
    try testing.expectEqual(@as(usize, 1), b.opened.calls);
}

test "what a running helper says unasked reaches the sink, and its exit once its lock is free" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(4, "main", .open);
    b.computerRow(0).state = .starting;
    b.sink.setLive(&.{cid(4)});
    var f: Fake = undefined;
    try b.fake(&f, 4);
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(4), .helper_gen = 6, .policy_epoch = 1 } }));
    // The monitor's connection comes, with `ping`.
    var waited: u32 = 0;
    while (!f.pinged() and waited < 5_000) : (waited += 5) sys.sleepMs(5);
    try testing.expect(f.pinged());
    try f.emit(.{ .link_requested = .{ .url = "https://auth.example.com/login?state=x" } });
    try f.emit(.{ .port_finished = .{ .port_id = 12 } });
    try waitSeen(b.sink, &b.seen, struct {
        fn both(s: *const Seen) bool {
            var link = false;
            var port = false;
            for (s.all()) |o| switch (o) {
                .link_requested => |l| link = link or (@backingInt(l.computer) == 4 and l.helper_gen == 6 and std.mem.eql(u8, l.url.slice(), "https://auth.example.com/login?state=x")),
                .port_finished => |p| port = port or @backingInt(p.port) == 12,
                .computer_exited => {},
            };
            return link and port;
        }
    }.both);
    try testing.expect(b.seen.exitOf(4) == null);
    // The helper ends on its own: its exit, of its generation.
    f.goDown();
    try waitSeen(b.sink, &b.seen, struct {
        fn exited(s: *const Seen) bool {
            return s.exitOf(4) != null;
        }
    }.exited);
    try testing.expectEqual(@as(?u32, 6), b.seen.exitOf(4));
    try testing.expect(b.driver.watching(4) == null);
}

test "a computer the engine holds as running whose helper ended while no engine ran is seen gone" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try b.setUp(5, "main", .open);
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 3;
    b.sink.setLive(&.{cid(5)});
    // The engine starts again and hands the driver its view: the lock is free.
    b.driver.driver().setView(b.world.view());
    try waitSeen(b.sink, &b.seen, struct {
        fn exited(s: *const Seen) bool {
            return s.exitOf(5) != null;
        }
    }.exited);
    try testing.expectEqual(@as(?u32, 3), b.seen.exitOf(5));
}

test "with no view or no sink, an effect that needs one fails at once" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    b.driver.driver().setView(null);
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    b.driver.driver().attach(null);
    const row = rowOf(.{ .pause_computer = .{ .computer = cid(1) } });
    b.driver.driver().issue(&row, b.sink);
    try testing.expectEqual(failed, b.sink.take().?.driver.outcome);
    b.driver.driver().attach(b.sink);
}

test "letting the driver go stops a start that waits for its helper, and answers nothing after" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .start_timeout_ms = 60_000, .helper_bin = "/usr/bin/true" });
    defer b.deinit();
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    const row = rowOf(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } });
    b.driver.driver().issue(&row, b.sink);
    // The same effect issued again while it waits is the same request.
    b.driver.driver().issue(&row, b.sink);
    sys.sleepMs(100);
    const before = try sys.tryAwakeNs();
    b.driver.driver().attach(null);
    const after = try sys.tryAwakeNs();
    try testing.expect(after - before < 5 * std.time.ns_per_s);
    // Nothing was answered: the engine issues the start again when it starts.
    try testing.expect(b.sink.take() == null);
    // Attached again, the driver takes effects again.
    b.driver.driver().attach(b.sink);
}

test "on a Mac: a helper launched by the driver boots, a narrowing it fails ends gvproxy through the lifeline, and a restore launches the next generation" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    // The helper program: it records its arguments, and holds the lifeline's read end until the
    // engine closes the write end, then says so.
    var script_buf: sys.PathBuf = undefined;
    const script = try b.tmp.sub(&script_buf, "silo-helper");
    var text_buf: [1024]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\n( cat <&3 > /dev/null; echo cut >> {s}/cut ) &\necho \"$@\" > {s}/args\nexit 0\n", .{ b.tmp.path(), b.tmp.path() });
    try sys.writeFileAtomic(b.tmp.path(), "silo-helper", text);
    try sys.chmod(script, 0o700);
    b.driver.config.helper_bin = script;
    try b.setUp(1, "main", .limited);
    b.computerRow(0).state = .starting;
    try b.world.secret(2, "gh", "ghp_launched", "api.github.com");
    try b.world.attach(2, 1);
    var args_buf: sys.PathBuf = undefined;
    const args_path = try b.tmp.sub(&args_buf, "args");
    var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = args_path, .needs_generation = true };
    try f.loop();
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    const args = try readAll(args_path);
    defer testing.allocator.free(args);
    try testing.expect(std.mem.startsWith(u8, args, "run --computer 0000000000000001 --data "));
    try testing.expect(holds(args, "--generation 1"));
    try testing.expect(holds(args, "--lifeline 3"));
    try testing.expectEqualStrings("ghp_launched", f.secret_value[0..f.secret_len]);
    // The start asked again, as after a restart of the engine, finds its helper booted and keeps
    // its lifeline: gvproxy runs on.
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    var cut_buf: sys.PathBuf = undefined;
    const cut = try b.tmp.sub(&cut_buf, "cut");
    sys.sleepMs(100);
    try testing.expect(!exists(cut));
    // A narrowing the helper fails: gvproxy's lifeline is closed.
    f.apply_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    var waited: u32 = 0;
    while (!exists(cut) and waited < 5_000) : (waited += 5) sys.sleepMs(5);
    try testing.expect(exists(cut));
    // A restore of the running computer: stopped, swapped, launched again under the next
    // generation, its secrets handed over again.
    f.apply_reply = .ok;
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .label = null, .trigger = .asked } }));
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(5), .label = null, .trigger = .before_restore } }));
    f.mutex.lock();
    f.secret_len = 0;
    f.mutex.unlock();
    b.computerRow(0).state = .restoring;
    try b.world.operation(70, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .running, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 2 } });
    const restore: EffectRow = .{ .id = @fromBackingInt(70), .op = @fromBackingInt(70), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 2 } } };
    try testing.expectEqual(ok, try b.runRow(&restore));
    const l = try b.leaseOf(1);
    try testing.expectEqual(@as(u64, 2), l.generation);
    try testing.expect(l.run);
    try testing.expectEqual(@as(u64, 70), l.disk);
    try testing.expectEqualStrings("ghp_launched", f.secret_value[0..f.secret_len]);
    try testing.expectEqual(@as(?u32, 2), b.driver.watching(1));
    // Stopped: the second helper's lifeline closes with it, and nothing of it outlives the test.
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    waited = 0;
    while (waited < 5_000) : (waited += 5) {
        const marks = try readAll(cut);
        defer testing.allocator.free(marks);
        if (std.mem.count(u8, marks, "cut") >= 2) break;
        sys.sleepMs(5);
    }
    const marks = try readAll(cut);
    defer testing.allocator.free(marks);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, marks, "cut"));
}

test "on a Mac: a launchd helper's job is written and bootstrapped through launchctl, and booted out once stopped" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .launchd });
    defer b.deinit();
    // launchctl: it records each call.
    var script_buf: sys.PathBuf = undefined;
    const script = try b.tmp.sub(&script_buf, "launchctl");
    var text_buf: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" >> {s}/launchctl.log\nexit 0\n", .{b.tmp.path()});
    try sys.writeFileAtomic(b.tmp.path(), "launchctl", text);
    try sys.chmod(script, 0o700);
    b.driver.config.launchctl_path = script;
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    var log_buf: sys.PathBuf = undefined;
    const log_path = try b.tmp.sub(&log_buf, "launchctl.log");
    var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = log_path };
    try f.loop();
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    var buf: sys.PathBuf = undefined;
    const dir = try computerDir(&buf, b.tmp.path(), 1);
    var plist_buf: sys.PathBuf = undefined;
    const plist = try readAll(try sys.pathZ(&plist_buf, "{s}/helper.plist", .{dir}));
    defer testing.allocator.free(plist);
    try testing.expect(holds(plist, "<string>dev.silo.helper.0000000000000001</string>"));
    try testing.expect(!holds(plist, "--lifeline"));
    const log = try readAll(log_path);
    defer testing.allocator.free(log);
    try testing.expect(holds(log, "bootstrap gui/"));
    // The start took the helper's lifeline before it was done.
    try testing.expectEqual(@as(usize, 1), f.asked(.lifeline));
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
    // A narrowing the helper fails: the engine closes the lifeline, so gvproxy's guard sees its
    // end (GvKill), and the helper is neither killed nor stopped.
    f.apply_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    try testing.expectEqual(@as(usize, 1), f.linesEnded(1, 1000));
    try testing.expect(f.isUp());
    try testing.expectEqual(@as(usize, 0), f.asked(.stop));
    {
        const calls = try readAll(log_path);
        defer testing.allocator.free(calls);
        try testing.expect(!holds(calls, "kill"));
    }
    f.apply_reply = .ok;
    // Stopped: the job is unloaded once the lock is free.
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    const after = try readAll(log_path);
    defer testing.allocator.free(after);
    try testing.expect(std.mem.count(u8, after, "bootout gui/") >= 2);
}

test "on a Mac: a restore of a paused computer whose new helper does not pause stops it, and reports its exit before the result" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    var script_buf: sys.PathBuf = undefined;
    const script = try b.tmp.sub(&script_buf, "silo-helper");
    var text_buf: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" > {s}/args\nexit 0\n", .{b.tmp.path()});
    try sys.writeFileAtomic(b.tmp.path(), "silo-helper", text);
    try sys.chmod(script, 0o700);
    b.driver.config.helper_bin = script;
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    b.sink.setLive(&.{cid(1)});
    var args_buf: sys.PathBuf = undefined;
    const args_path = try b.tmp.sub(&args_buf, "args");
    var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = args_path, .needs_generation = true };
    try f.loop();
    defer f.stop();
    try testing.expectEqual(ok, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    try testing.expectEqual(ok, try b.run(.{ .stop_computer = .{ .computer = cid(1) } }));
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .label = null, .trigger = .asked } }));
    try testing.expectEqual(ok, try b.run(.{ .create_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(5), .label = null, .trigger = .before_restore } }));
    // The computer was paused; its next helper refuses to pause.
    f.pause_reply = .{ .err = .{ .code = .failed } };
    b.computerRow(0).state = .restoring;
    try b.world.operation(90, .{ .restore = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .before = .paused, .save = .{ .checkpoint = @fromBackingInt(5), .taken = true }, .helper_gen = 2 } });
    const restore: EffectRow = .{ .id = @fromBackingInt(90), .op = @fromBackingInt(90), .effect = .{ .restore_checkpoint = .{ .computer = cid(1), .checkpoint = @fromBackingInt(4), .save = @fromBackingInt(5), .helper_gen = 2 } } };
    b.seen = .{};
    try testing.expectEqual(ok, try b.runRow(&restore));
    // The exit of the helper the swap launched came first: the core lands the computer stopped,
    // never paused with a helper that runs.
    try testing.expectEqual(@as(?u32, 2), b.seen.exitOf(1));
    try testing.expectEqual(@as(usize, 1), f.asked(.pause));
    try testing.expect(!f.isUp());
    const l = try b.leaseOf(1);
    try testing.expect(!l.run);
    try testing.expectEqual(@as(u64, 90), l.disk);
    try testing.expect(b.driver.watching(1) == null);
}

test "on a Mac: a launchd helper that gives no lifeline is not started: the engine could not end its gvproxy" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .launchd });
    defer b.deinit();
    var script_buf: sys.PathBuf = undefined;
    const script = try b.tmp.sub(&script_buf, "launchctl");
    var text_buf: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "#!/bin/sh\necho \"$@\" >> {s}/launchctl.log\nexit 0\n", .{b.tmp.path()});
    try sys.writeFileAtomic(b.tmp.path(), "launchctl", text);
    try sys.chmod(script, 0o700);
    b.driver.config.launchctl_path = script;
    try b.setUp(1, "main", .open);
    b.computerRow(0).state = .starting;
    var log_buf: sys.PathBuf = undefined;
    const log_path = try b.tmp.sub(&log_buf, "launchctl.log");
    var f: Fake = .{ .data = b.tmp.path(), .id = 1, .relaunch = true, .needs = log_path, .gives_lifeline = false };
    try f.loop();
    defer f.stop();
    try testing.expectEqual(failed, try b.run(.{ .start_computer = .{ .computer = cid(1), .helper_gen = 1, .policy_epoch = 1 } }));
    try testing.expect(f.asked(.lifeline) >= 1);
    try testing.expect(!f.isUp());
    const l = try b.leaseOf(1);
    try testing.expect(!l.run);
    try testing.expect(l.fence_effect != 0);
    try testing.expect(b.driver.watching(1) == null);
}

/// A launchd helper, running and held by the engine as running, whose lifeline the monitor
/// takes once the engine hands the driver its view, as after a restart.
fn adoptLaunchd(b: *Bench, f: *Fake) !void {
    try b.setUp(1, "main", .limited);
    try b.fake(f, 1);
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.driver.driver().setView(b.world.view());
}

test "after a narrowing ended its lifeline, the fresh line of the restarted gvproxy is taken, and the next narrowing ends it" {
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 10 });
    defer b.deinit();
    var f: Fake = undefined;
    try adoptLaunchd(&b, &f);
    defer f.stop();
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 5_000));
    f.apply_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    try testing.expectEqual(@as(usize, 1), f.linesEnded(1, 1_000));
    // gvproxy started again on a fresh line: the monitor takes it.
    try testing.expectEqual(@as(usize, 2), f.linesGiven(2, 5_000));
    try testing.expectEqual(@as(usize, 1), f.linesEnded(2, 50));
    // The next narrowing that fails ends that one too, and the helper runs on.
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 3, .narrowing = true } }));
    try testing.expectEqual(@as(usize, 2), f.linesEnded(2, 1_000));
    try testing.expect(f.isUp());
    try testing.expectEqual(@as(usize, 0), f.asked(.stop));
}

test "a narrowing that fails while the engine holds no lifeline takes the fresh one and ends it at once" {
    var b: Bench = undefined;
    // The monitor waits long between asks: the cut alone takes the line.
    try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 60_000 });
    defer b.deinit();
    var f: Fake = undefined;
    try b.setUp(1, "main", .limited);
    try b.fake(&f, 1);
    defer f.stop();
    // Refused while gvproxy starts again: the monitor's one ask gets nothing.
    f.mutex.lock();
    f.refuse_lifelines = 1;
    f.mutex.unlock();
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.driver.driver().setView(b.world.view());
    var waited: u32 = 0;
    while (f.asked(.lifeline) < 1 and waited < 5_000) : (waited += 5) sys.sleepMs(5);
    try testing.expectEqual(@as(usize, 0), f.linesGiven(1, 0));
    f.apply_reply = .{ .err = .{ .code = .failed } };
    try testing.expectEqual(failed, try b.run(.{ .update_network_mode = .{ .change = .{ .computer = cid(1), .mode = .closed }, .epoch = 2, .narrowing = true } }));
    // The cut took the line and ended it; the monitor may take the next fresh one since.
    try testing.expect(f.linesGiven(1, 0) >= 1);
    try testing.expect(f.linesEnded(1, 1_000) >= 1);
}

test "a helper adopted after a restart that refuses its lifeline while gvproxy starts again is asked again, and its line taken" {
    var b: Bench = undefined;
    try b.make(.{ .launch_mode = .launchd, .lifeline_retry_ms = 10 });
    defer b.deinit();
    var f: Fake = undefined;
    try b.setUp(1, "main", .limited);
    try b.fake(&f, 1);
    defer f.stop();
    f.mutex.lock();
    f.refuse_lifelines = 2;
    f.mutex.unlock();
    b.computerRow(0).state = .running;
    b.computerRow(0).helper_gen = 1;
    b.driver.driver().setView(b.world.view());
    try testing.expectEqual(@as(usize, 1), f.linesGiven(1, 5_000));
    try testing.expect(f.asked(.lifeline) >= 3);
    try testing.expectEqual(@as(usize, 0), f.linesEnded(1, 50));
}

test "a computer's SSH: its alias, its user, and a command that names Silo's entries until the user's settings include them first" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    // The user's settings are a file of the test, never the Mac's own `~/.ssh/config`.
    var user_buf: sys.PathBuf = undefined;
    const user = try b.tmp.sub(&user_buf, "user-ssh-config");
    b.driver.config.user_ssh_config = user;
    const d = b.driver.driver();
    try testing.expect(d.supports_diff);
    const info_fn = d.ssh_info_fn orelse return error.TestUnexpectedResult;
    var entries_buf: sys.PathBuf = undefined;
    const entries = try sys.pathZ(&entries_buf, "{s}/ssh/config", .{b.tmp.path()});
    var want_buf: [512]u8 = undefined;

    // No settings file: not installed.
    var info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("main", info.ssh_alias.slice());
    try testing.expectEqualStrings("silo", info.user.slice());
    try testing.expect(!info.config_installed);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "ssh -F \"{s}\" main", .{entries}), info.ssh_command.slice());

    // Included, but after a host: it does not apply to every host.
    var text_buf: [1024]u8 = undefined;
    try writeUserConfig(user, try std.fmt.bufPrint(&text_buf, "Host other\n  User x\nInclude \"{s}\"\n", .{entries}));
    info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
    try testing.expect(!info.config_installed);

    // Included first: `ssh main` reaches it.
    try writeUserConfig(user, try std.fmt.bufPrint(&text_buf, "# mine\nInclude \"{s}\"\nHost other\n", .{entries}));
    info = info_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult;
    try testing.expect(info.config_installed);
    try testing.expectEqualStrings("ssh main", info.ssh_command.slice());

    // The alias alone, read from the name.
    const alias_fn = d.ssh_alias_fn orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("main", (alias_fn(d.ctx, cid(7), "main") orelse return error.TestUnexpectedResult).slice());
    try testing.expect(alias_fn(d.ctx, cid(7), "has space") == null);
    // A name ssh cannot take as a host has no entry.
    try testing.expect(info_fn(d.ctx, cid(7), "has space") == null);
    try testing.expect(info_fn(d.ctx, cid(7), "-oProxyCommand=x") == null);
}

fn writeUserConfig(path: [:0]const u8, text: []const u8) !void {
    const fd = try sys.open(path, .write_create);
    defer sys.close(fd);
    try sys.pwriteAll(fd, text, 0);
}

const test_identity = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----\n";
/// An `ssh-ed25519` public key as a `.pub` file holds it: the base64 of its 51-byte blob.
const test_host_key = b64Of("\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20" ++ "silo-test-host-key-0123456789abc");

fn b64Of(comptime blob: []const u8) *const [std.base64.standard.Encoder.calcSize(blob.len)]u8 {
    const encoded = comptime blk: {
        var out: [std.base64.standard.Encoder.calcSize(blob.len)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&out, blob);
        break :blk out;
    };
    return &encoded;
}

/// Writes the base image's SSH files beside it, as `prep-base.sh` leaves them.
fn writeSidecars(b: *Bench, pub_text: []const u8) !void {
    try sys.writeFileAtomic(b.tmp.path(), "id_ed25519", test_identity);
    try sys.writeFileAtomic(b.tmp.path(), "ssh_host_ed25519_key.pub", pub_text);
}

fn sshFile(buf: *sys.PathBuf, data: []const u8, id: u64, name: []const u8) ![:0]const u8 {
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, data, id);
    return sys.pathZ(buf, "{s}/ssh/{s}", .{ dir, name });
}

test "a setup gives the computer the base's SSH key and pins the base's host key, private to the user" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try writeSidecars(&b, "ssh-ed25519 " ++ test_host_key ++ " root@silo-base\n");
    try b.setUp(7, "main", .limited);
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 7);
    var ssh_buf: sys.PathBuf = undefined;
    try testing.expectEqual(@as(u32, 0o700), (try sys.stat(try sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}))).mode & 0o777);
    var id_buf: sys.PathBuf = undefined;
    const id_path = try sshFile(&id_buf, b.tmp.path(), 7, "id_ed25519");
    const id = try readAll(id_path);
    defer testing.allocator.free(id);
    try testing.expectEqualStrings(test_identity, id);
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(id_path)).mode & 0o777);
    var kh_buf: sys.PathBuf = undefined;
    const kh_path = try sshFile(&kh_buf, b.tmp.path(), 7, "known_hosts");
    const kh = try readAll(kh_path);
    defer testing.allocator.free(kh);
    // Named by the alias the managed entry gives as HostKeyAlias, the comment left out.
    try testing.expectEqualStrings("silo-7 ssh-ed25519 " ++ test_host_key ++ "\n", kh);
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(kh_path)).mode & 0o777);
    // A known_hosts already there is the user's: a setup again leaves it.
    try sys.writeFileAtomic(try sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}), "known_hosts", "silo-7 ssh-ed25519 KEPT\n");
    try testing.expectEqual(ok, try b.run(.{ .setup_computer = .{ .computer = cid(7), .name = try api.ComputerName.init("main"), .network_mode = .limited } }));
    const again = try readAll(kh_path);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings("silo-7 ssh-ed25519 KEPT\n", again);
}

test "a host key beside the base that is not one line of an ssh-ed25519 key is not pinned" {
    const bads = [_][]const u8{
        "ssh-ed25519\n",
        "ssh-ed25519 " ++ test_host_key ++ "\nsilo-9 ssh-ed25519 " ++ test_host_key ++ "\n",
        "ssh-ed25519 AA\x01AA\n",
        "",
        // Another type, with an ed25519 blob or its own.
        "ssh-rsa " ++ test_host_key ++ "\n",
        "ssh-rsa " ++ b64Of("\x00\x00\x00\x07ssh-rsa\x00\x00\x00\x03\x01\x00\x01") ++ "\n",
        // Cut short, not base64, or a blob that is not an ed25519 key.
        "ssh-ed25519 " ++ test_host_key[0..40] ++ "\n",
        "ssh-ed25519 " ++ test_host_key[0..67] ++ "!\n",
        "ssh-ed25519 " ++ b64Of("\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x21" ++ "silo-test-host-key-0123456789abc") ++ "\n",
    };
    for (bads) |bad| {
        var b: Bench = undefined;
        try b.make(.{});
        defer b.deinit();
        try writeSidecars(&b, bad);
        try b.setUp(7, "main", .limited);
        var kh_buf: sys.PathBuf = undefined;
        try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 7, "known_hosts")));
        var id_buf: sys.PathBuf = undefined;
        try testing.expect(exists(try sshFile(&id_buf, b.tmp.path(), 7, "id_ed25519")));
    }
}

test "a fork gets its source's SSH key and no pinned host key: it makes its own at its first boot" {
    var b: Bench = undefined;
    try b.make(.{});
    defer b.deinit();
    try writeSidecars(&b, "ssh-ed25519 " ++ test_host_key ++ "\n");
    try b.setUp(1, "main", .open);
    var f: Fake = undefined;
    try b.fake(&f, 1);
    defer f.stop();
    try b.world.computer(2, "fork", .setting_up, .open, 0);
    try testing.expectEqual(ok, try b.run(.{ .fork_computer = .{ .source = cid(1), .checkpoint = @fromBackingInt(7), .fork = cid(2), .name = try api.ComputerName.init("fork") } }));
    var dir_buf: sys.PathBuf = undefined;
    const dir = try computerDir(&dir_buf, b.tmp.path(), 2);
    var ssh_buf: sys.PathBuf = undefined;
    try testing.expectEqual(@as(u32, 0o700), (try sys.stat(try sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}))).mode & 0o777);
    var id_buf: sys.PathBuf = undefined;
    const id_path = try sshFile(&id_buf, b.tmp.path(), 2, "id_ed25519");
    const id = try readAll(id_path);
    defer testing.allocator.free(id);
    try testing.expectEqualStrings(test_identity, id);
    try testing.expectEqual(@as(u32, 0o600), (try sys.stat(id_path)).mode & 0o777);
    var kh_buf: sys.PathBuf = undefined;
    try testing.expect(!exists(try sshFile(&kh_buf, b.tmp.path(), 2, "known_hosts")));
}
