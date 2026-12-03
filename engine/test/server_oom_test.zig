//! The server on its socket, every allocation failed (`tigerstyle-by-place`: the loop allocates
//! under a cap and never swallows a failure; `engine-under-failure`). `test/oom_test.zig` fails
//! the allocations of the engine's parts without a socket; here the engine runs its loop on a
//! thread, its files on a simulated disk, and clients talk to it on its real Unix socket.
//!
//! Each step runs once for every allocation the engine makes in it, that allocation failing:
//! once alone, a spike, and once with every allocation after it failing too until the step is
//! over, a drought. The steps: the engine started, on no data and on data; a connection taken
//! and its `hello`, among as many idle connections as the engine holds and alone; a `register`;
//! the requests `computers.setup`, `secrets.add` and `network.set_mode`; a driver's result;
//! thirteen reads, among them the whole state, the record, checkpoints, receipts and exports; a
//! `follow` of four hundred events; a call's events fanned out to three followers; a peer gone
//! before its answer, one that closed its side after its read, and one that reads nothing while
//! its answers pile up. After each:
//!
//! - the loop runs on. Only a failure that struck an input on its way to the record stops it, with
//!   `OutOfMemory`: the input's slot is flushed first, so the engine started again holds it and
//!   answers the call sent again with its first reply, and it is carried out once;
//! - every connection is answered whole, with what the engine answers with memory, or closed: no
//!   frame is cut or fails its check on a connection that stays;
//! - a connection the engine closed without its answer is counted as closed for memory, and
//!   one the engine could not take closes no idle connection to make room;
//! - a follower that stays has every event, in order;
//! - with memory back, a new client is taken, reads the whole state and changes it;
//! - once the step's connections are gone, the engine holds the memory and the descriptors it held
//!   before the step, measured once the step's read was answered with memory: the index of a
//!   record a read makes is kept for good (`loop/receipt_index.zig`); once stopped, none.
//!
//! `SILO_OOM_TALLY=1` prints how many allocations each step made, and what each failure did.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");
const support = @import("support");

const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const testing = std.testing;
const Atomic = std.atomic.Value;
/// The test's own memory: never failed, and checked for leaks when the test ends.
const tgpa = testing.allocator;

// ---------------------------------------------------------------------------------------------
// Memory that runs out, and descriptors
// ---------------------------------------------------------------------------------------------

/// An allocator whose requests for memory, new blocks and blocks that grow, counted from `arm`,
/// fail from a chosen one: that one alone, or it and every one after it until `relieve`. The
/// engine's thread allocates through it; the test arms it while the engine waits, and reads its
/// counts.
const Pressure = struct {
    child: std.mem.Allocator,
    count: Atomic(usize) = .init(0),
    fail_at: Atomic(usize) = .init(never),
    drought: Atomic(bool) = .init(false),
    failed: Atomic(usize) = .init(0),
    /// Blocks taken and not given back.
    live: Atomic(usize) = .init(0),

    const never = std.math.maxInt(usize);

    fn allocator(p: *Pressure) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn arm(p: *Pressure, at: usize, drought: bool) void {
        p.drought.store(drought, .release);
        p.failed.store(0, .release);
        p.count.store(0, .release);
        p.fail_at.store(at, .release);
    }

    fn relieve(p: *Pressure) void {
        p.fail_at.store(never, .release);
    }

    fn struck(p: *const Pressure) bool {
        return p.failed.load(.acquire) > 0;
    }

    fn of(ctx: *anyopaque) *Pressure {
        return @ptrCast(@alignCast(ctx));
    }

    /// Whether the request for memory counted next is granted. A block that grows asks for memory
    /// as a new one does.
    fn grant(p: *Pressure) bool {
        const i = p.count.fetchAdd(1, .acq_rel);
        const at = p.fail_at.load(.acquire);
        if (at != never and (i == at or (i > at and p.drought.load(.acquire)))) {
            _ = p.failed.fetchAdd(1, .acq_rel);
            return false;
        }
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p = of(ctx);
        if (!p.grant()) return null;
        const r = p.child.rawAlloc(len, alignment, ra) orelse return null;
        _ = p.live.fetchAdd(1, .acq_rel);
        return r;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const p = of(ctx);
        if (new_len > memory.len and !p.grant()) return false;
        return p.child.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const p = of(ctx);
        if (new_len > memory.len and !p.grant()) return null;
        return p.child.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const p = of(ctx);
        p.child.rawFree(memory, alignment, ra);
        _ = p.live.fetchSub(1, .acq_rel);
    }
};

/// The descriptors this process holds open.
fn processFds() usize {
    var n: usize = 0;
    var fd: c_int = 0;
    while (fd < 4096) : (fd += 1) {
        if (std.c.fcntl(fd, std.c.F.GETFD) != -1) n += 1;
    }
    return n;
}

// ---------------------------------------------------------------------------------------------
// A client on the socket, frame by frame
// ---------------------------------------------------------------------------------------------

/// One frame read, or how reading ended.
const Got = union(enum) {
    message: socket.Message,
    /// The engine closed the connection between two frames.
    closed,
    /// The engine closed the connection in the middle of a frame.
    cut,
    /// A frame whose header or check does not hold.
    corrupt,
    /// Nothing came for three seconds: the engine is wedged.
    timeout,
    /// The engine's loop returned.
    stopped,
};

const wait_ms = 3000;

const Peer = struct {
    rig: *Rig,
    fd: sys.Fd,
    buf: *socket.FrameBuf,
    /// The nonce the engine's welcome gave: every message after it echoes it.
    nonce: [api.nonce_size]u8 = @splat(0),

    fn open(rig: *Rig) !Peer {
        var pbuf: sys.PathBuf = undefined;
        const fd = try socket.connect(try loop.datadir.socketPathOf(&pbuf, rig.tmp.path()));
        errdefer sys.close(fd);
        return .{ .rig = rig, .fd = fd, .buf = try tgpa.create(socket.FrameBuf) };
    }

    fn close(p: *Peer) void {
        if (p.fd >= 0) sys.close(p.fd);
        p.fd = -1;
        tgpa.destroy(p.buf);
    }

    /// Sends one message; false when the engine closed the connection.
    fn send(p: *Peer, comptime kind: api.Kind, session: u64, number: u64, value: *const api.Body(kind)) bool {
        socket.sendMessage(p.fd, p.buf, kind, session, number, &p.nonce, value) catch |err| switch (err) {
            error.SendFailed => return false,
        };
        return true;
    }

    fn fill(p: *Peer, dest: []u8) union(enum) { full, eof: usize, timeout, stopped } {
        var got: usize = 0;
        var waited: u32 = 0;
        while (got < dest.len) {
            const ready = socket.pollReadable(p.fd, 10) catch return .{ .eof = got };
            if (!ready) {
                if (p.rig.stopped()) return .stopped;
                waited += 10;
                if (waited >= wait_ms) return .timeout;
                continue;
            }
            const rc = std.c.read(p.fd, dest[got..].ptr, dest.len - got);
            if (rc == 0) return .{ .eof = got };
            if (rc < 0) switch (std.c.errno(rc)) {
                .INTR, .AGAIN => continue,
                else => return .{ .eof = got },
            };
            got += @intCast(rc);
        }
        return .full;
    }

    fn next(p: *Peer) Got {
        const head = p.buf[0..api.header_size];
        switch (p.fill(head)) {
            .full => {},
            .eof => |n| return if (n == 0) .closed else .cut,
            .timeout => return .timeout,
            .stopped => return .stopped,
        }
        const header = api.decodeHeader(head) catch return .corrupt;
        if (header.body_size > api.body_size_max) return .corrupt;
        const body = p.buf[api.header_size..][0..header.body_size];
        switch (p.fill(body)) {
            .full => {},
            .eof => return .cut,
            .timeout => return .timeout,
            .stopped => return .stopped,
        }
        api.checkFrame(header, body) catch return .corrupt;
        return .{ .message = .{ .header = header, .body = body } };
    }

    fn receiveBuffer(p: *Peer, bytes: c_int) void {
        _ = std.c.setsockopt(p.fd, std.c.SOL.SOCKET, std.c.SO.RCVBUF, std.mem.asBytes(&bytes), @sizeOf(c_int));
    }

    /// Whether the engine closed this connection, waiting for nothing.
    fn closedByEngine(p: *Peer) bool {
        const ready = socket.pollReadable(p.fd, 0) catch return true;
        if (!ready) return false;
        var byte: [1]u8 = undefined;
        const rc = std.c.recv(p.fd, &byte, 1, std.c.MSG.PEEK);
        return rc <= 0;
    }
};

/// What one connection received for what it asked, each frame whole, and how it ended.
const Answer = struct {
    frames: std.ArrayList([]u8) = .empty,
    end: End = .whole,

    const End = enum { whole, closed, cut, corrupt, timeout, stopped };

    fn deinit(a: *Answer) void {
        for (a.frames.items) |f| tgpa.free(f);
        a.frames.deinit(tgpa);
    }

    fn kindAt(a: *const Answer, i: usize) api.Kind {
        return (api.decodeHeader(a.frames.items[i][0..api.header_size]) catch unreachable).kind;
    }

    fn bodyAt(a: *const Answer, i: usize) []const u8 {
        return a.frames.items[i][api.header_size..];
    }

    /// Whether its frames are the first frames of `whole`, byte for byte.
    fn prefixOf(a: *const Answer, whole: *const Answer) bool {
        if (a.frames.items.len > whole.frames.items.len) return false;
        for (a.frames.items, whole.frames.items[0..a.frames.items.len]) |x, y| {
            if (!std.mem.eql(u8, x, y)) return false;
        }
        return true;
    }

    fn same(a: *const Answer, whole: *const Answer) bool {
        return a.frames.items.len == whole.frames.items.len and a.prefixOf(whole);
    }
};

/// What a connection waits for.
const Want = union(enum) {
    /// One answer: one reply, or every chunk of the whole state or of an export.
    answer,
    /// Events up to this number, or a resync.
    events_to: u64,
};

fn collect(p: *Peer, want: Want) !Answer {
    var a: Answer = .{};
    errdefer a.deinit();
    while (true) {
        const msg = switch (p.next()) {
            .message => |m| m,
            .closed => return end(&a, .closed),
            .cut => return end(&a, .cut),
            .corrupt => return end(&a, .corrupt),
            .timeout => return end(&a, .timeout),
            .stopped => return end(&a, .stopped),
        };
        try a.frames.append(tgpa, try tgpa.dupe(u8, p.buf[0 .. api.header_size + msg.body.len]));
        if (try complete(want, &msg)) return a;
    }
}

fn end(a: *Answer, how: Answer.End) Answer {
    a.end = how;
    return a.*;
}

/// Whether `msg` ends what was wanted.
fn complete(want: Want, msg: *const socket.Message) !bool {
    switch (want) {
        .answer => switch (msg.header.kind) {
            .reply => {
                const body = try tgpa.create(api.ReplyBody);
                defer tgpa.destroy(body);
                try socket.decodeBody(.reply, msg, body);
                return switch (body.*) {
                    .read => |r| switch (r) {
                        .receipts_export => |x| switch (x) {
                            .text => |t| t.index + 1 == t.count,
                            .written => true,
                        },
                        else => true,
                    },
                    .call => true,
                };
            },
            .state => {
                const chunk = try tgpa.create(api.StateChunk);
                defer tgpa.destroy(chunk);
                try socket.decodeBody(.state, msg, chunk);
                return chunk.index + 1 == chunk.count;
            },
            .hello, .welcome, .register, .registered, .request, .read, .follow, .events, .resync, .error_msg => return true,
        },
        .events_to => |target| switch (msg.header.kind) {
            .events => {
                const ev = try tgpa.create(api.Events);
                defer tgpa.destroy(ev);
                try socket.decodeBody(.events, msg, ev);
                const records = ev.records.constSlice();
                return records.len > 0 and @backingInt(records[records.len - 1].seq) >= target;
            },
            .hello, .welcome, .register, .registered, .request, .reply, .read, .state, .follow, .resync, .error_msg => return true,
        },
    }
}

/// The numbers of the events in `a`, which must be events messages only.
fn eventSeqs(a: *const Answer, out: *std.ArrayList(u64)) !void {
    const ev = try tgpa.create(api.Events);
    defer tgpa.destroy(ev);
    for (a.frames.items, 0..) |_, i| {
        if (a.kindAt(i) != .events) return error.TestUnexpectedResult;
        try api.decodeAll(api.Events, a.bodyAt(i), ev);
        for (ev.records.constSlice()) |r| try out.append(tgpa, @backingInt(r.seq));
    }
}

// ---------------------------------------------------------------------------------------------
// The engine, and what the steps share
// ---------------------------------------------------------------------------------------------

const Mode = enum { spike, drought };

/// What went wrong, the first time it did in a step, and how many times.
const Finding = struct {
    step: []const u8,
    what: []const u8,
    mode: Mode,
    at: usize,
    detail: []u8,
    times: usize,
};

/// How many allocations a step made, and what failing them did.
const Tally = struct {
    step: []const u8,
    mode: Mode,
    allocations: usize = 0,
    stops: usize = 0,
    closed: usize = 0,
};

const Rig = struct {
    tmp: support.TmpDir,
    sim: io.sim_sys.SimSys,
    ops: sys.Sys = undefined,
    mock: drivers.MockDriver = .{},
    pressure: Pressure,
    running: ?*support.Running = null,
    /// The descriptors of this process with no engine, and with an engine and no connection.
    fds_without: usize = 0,
    fds_engine: usize = 0,
    history: api.HistoryId = undefined,
    session: u64 = 0,
    number: u64 = 1,
    /// Names of computers and secrets made by the steps, each new.
    made: u64 = 0,
    mode_of_spare: api.NetworkMode = .limited,
    /// The last event of every welcome: each ends an input, so a follow may start after it.
    ends: std.ArrayList(u64) = .empty,
    findings: std.ArrayList(Finding) = .empty,
    tallies: std.ArrayList(Tally) = .empty,
    /// The step under way, for findings.
    step: []const u8 = "",
    step_mode: Mode = .spike,
    step_at: usize = 0,

    const main: api.ComputerId = @fromBackingInt(1);
    const side: api.ComputerId = @fromBackingInt(2);
    /// The computer the steps change, so the records the reads parse keep their size: a third,
    /// or `side` when the limits hold no more computers than the fixture's three and the one a
    /// step makes.
    const spare: api.ComputerId = if (fixture_computers == 3) @fromBackingInt(3) else side;
    /// The computers the fixture makes: `main`, `side` and `spare`, or the first two when `spare`
    /// would leave no room for the one a step makes.
    const fixture_computers = if (engine.core.limits.computers > 3) 3 else 2;

    fn init(rig: *Rig) !void {
        rig.* = .{ .tmp = try support.TmpDir.make("srvoom"), .sim = .init(tgpa, .{}), .pressure = .{ .child = tgpa } };
        rig.ops = rig.sim.ops();
        rig.sim.mkdirDurable(rig.tmp.path());
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try rig.tmp.sub(&buf, "run"));
        rig.fds_without = processFds();
    }

    fn deinit(rig: *Rig) void {
        for (rig.findings.items) |f| tgpa.free(f.detail);
        rig.findings.deinit(tgpa);
        rig.tallies.deinit(tgpa);
        rig.ends.deinit(tgpa);
        rig.sim.deinit();
        rig.tmp.remove();
    }

    fn options(rig: *Rig) loop.Options {
        return .{ .data = rig.tmp.path(), .driver = rig.mock.driver(), .ops = &rig.ops, .peer_auth = .{ .expected_uid = sys.geteuid() } };
    }

    fn start(rig: *Rig) !void {
        rig.running = try support.Running.start(rig.pressure.allocator(), rig.options());
        rig.fds_engine = processFds();
    }

    fn stopped(rig: *const Rig) bool {
        const r = rig.running orelse return true;
        return r.returned.load(.acquire);
    }

    fn stats(rig: *const Rig) *const loop.Stats {
        return &rig.running.?.engine.stats;
    }

    /// Stops the engine cleanly; it must leave nothing.
    fn stop(rig: *Rig) !void {
        const r = rig.running.?;
        rig.running = null;
        try r.stop(rig.pressure.allocator());
        try rig.expectNothingLeft();
    }

    /// Frees an engine whose loop returned by itself, as a crash leaves it, and gives what the
    /// loop returned.
    fn reap(rig: *Rig) !loop.RunError!void {
        const r = rig.running.?;
        rig.running = null;
        r.thread.join();
        const result = r.result;
        try r.engine.state().check();
        r.engine.deinit(.crash);
        rig.pressure.allocator().destroy(r);
        return result;
    }

    /// Fails unless the engine that stopped left nothing: no memory, no descriptor of its disk,
    /// no descriptor of this process.
    fn expectNothingLeft(rig: *Rig) !void {
        const live = rig.pressure.live.load(.acquire);
        const fds = processFds();
        if (live != 0 or fds != rig.fds_without or rig.sim.openFds() != 0) {
            rig.find("nothing_left", "a stopped engine left {d} blocks, {d} descriptors of the process past {d}, {d} of its disk", .{ live, fds, rig.fds_without, rig.sim.openFds() });
            return error.LeftBehind;
        }
    }

    /// Waits until the engine holds no connection: the process holds the descriptors it held
    /// right after the engine started.
    fn waitNoConnection(rig: *Rig) !void {
        var waited: u32 = 0;
        while (processFds() != rig.fds_engine) : (waited += 2) {
            if (waited >= wait_ms) {
                rig.find("descriptors", "{d} descriptors are open, {d} with the engine and no connection", .{ processFds(), rig.fds_engine });
                return error.DescriptorLeaked;
            }
            sys.sleepMs(2);
        }
    }

    /// The engine's blocks with one connection of the test's and no other: reads on it, each
    /// answered after the turn before it, put every connection that was closed before behind
    /// the engine, its buffers freed. The connection holds the same blocks each time.
    /// The entries of the engine's secret vault, read while the engine waits on its socket.
    fn vaultEntries(rig: *Rig) usize {
        return rig.running.?.engine.rt.vault.entries.items.len;
    }

    fn measure(rig: *Rig) !usize {
        var p, _ = try rig.helloed();
        defer p.close();
        var waited: u32 = 0;
        while (processFds() != rig.fds_engine + 2) : (waited += 2) {
            if (waited >= wait_ms) {
                rig.find("descriptors", "{d} descriptors are open, {d} with the engine and one connection", .{ processFds(), rig.fds_engine + 2 });
                return error.DescriptorLeaked;
            }
            sys.sleepMs(2);
        }
        for (0..3) |_| {
            var a = try rig.read(&p, .{ .engine = .status });
            defer a.deinit();
            if (a.end != .whole) return error.TestUnexpectedResult;
        }
        return rig.pressure.live.load(.acquire);
    }

    fn find(rig: *Rig, comptime what: []const u8, comptime fmt: []const u8, args: anytype) void {
        for (rig.findings.items) |*f| {
            if (std.mem.eql(u8, f.step, rig.step) and std.mem.eql(u8, f.what, what)) {
                f.times += 1;
                return;
            }
        }
        const detail = std.fmt.allocPrint(tgpa, fmt, args) catch return;
        rig.findings.append(tgpa, .{ .step = rig.step, .what = what, .mode = rig.step_mode, .at = rig.step_at, .detail = detail, .times = 1 }) catch tgpa.free(detail);
    }

    /// A new connection that said hello, and the welcome's last event.
    fn helloed(rig: *Rig) !struct { Peer, u64 } {
        var p = try Peer.open(rig);
        errdefer p.close();
        var h: api.Hello = .{ .versions = .{}, .role = .command };
        try h.versions.append(api.version);
        if (!p.send(.hello, 0, 0, &h)) return error.TestUnexpectedResult;
        const msg = switch (p.next()) {
            .message => |m| m,
            else => return error.TestUnexpectedResult,
        };
        var w: api.Welcome = undefined;
        try socket.decodeBody(.welcome, &msg, &w);
        p.nonce = w.nonce;
        rig.history = w.history;
        const last = @backingInt(w.last_event);
        if (rig.ends.items.len == 0 or rig.ends.items[rig.ends.items.len - 1] != last) try rig.ends.append(tgpa, last);
        return .{ p, last };
    }

    fn sendRead(rig: *Rig, p: *Peer, call: api.ReadCall) bool {
        const r: api.Read = .{ .history = rig.history, .call = call };
        return p.send(.read, 0, 0, &r);
    }

    fn read(rig: *Rig, p: *Peer, call: api.ReadCall) !Answer {
        if (!rig.sendRead(p, call)) return .{ .end = .closed };
        return collect(p, .answer);
    }

    fn sendCall(rig: *Rig, p: *Peer, call: api.MutationCall) bool {
        const r: api.Request = .{ .history = rig.history, .call = call };
        return p.send(.request, rig.session, rig.number, &r);
    }

    /// The reply to a call, from an answer that is one reply.
    fn replyOf(a: *const Answer) !api.Reply {
        if (a.end != .whole or a.frames.items.len != 1 or a.kindAt(0) != .reply) return error.TestUnexpectedResult;
        var body: api.ReplyBody = undefined;
        try api.decodeAll(api.ReplyBody, a.bodyAt(0), &body);
        return switch (body) {
            .call => |r| r,
            .read => error.TestUnexpectedResult,
        };
    }

    /// A call on a new connection, with memory: it must be accepted.
    fn callOk(rig: *Rig, call: api.MutationCall) !api.Accepted {
        var p, _ = try rig.helloed();
        defer p.close();
        if (!rig.sendCall(&p, call)) return error.TestUnexpectedResult;
        var a = try collect(&p, .answer);
        defer a.deinit();
        const reply = try replyOf(&a);
        rig.number += 1;
        return switch (reply) {
            .accepted => |acc| acc,
            .refused => |code| {
                std.debug.print("{t} refused: {t}\n", .{ std.meta.activeTag(call), code });
                return error.TestUnexpectedResult;
            },
        };
    }

    /// Hands the engine the driver's results until no operation is under way, as the engine
    /// itself answers.
    fn drain(rig: *Rig) !void {
        const cl = try client_mod.ReadClient.open(tgpa, rig.tmp.path(), .{});
        defer cl.close();
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            _ = rig.mock.release(.ok);
            const view = switch (try cl.snapshot()) {
                .ok => |v| v,
                .refused => return error.TestUnexpectedResult,
            };
            const ops = view.operations.len;
            tgpa.destroy(view);
            if (ops == 0) return;
            if (tries > 2000) return error.Timeout;
            sys.sleepMs(1);
        }
    }

    /// Whether the driver holds the effects it is handed until the test releases them, or
    /// answers each at once.
    fn driverHolds(rig: *Rig, hold: bool) void {
        rig.mock.mutex.lock();
        defer rig.mock.mutex.unlock();
        rig.mock.mode = if (hold) .hold else .complete;
    }

    fn nextMode(rig: *Rig) api.NetworkMode {
        rig.mode_of_spare = switch (rig.mode_of_spare) {
            .limited => .open,
            .open, .closed => .limited,
        };
        return rig.mode_of_spare;
    }

    /// With memory back, a new client is taken, reads the whole state and changes it.
    fn healthy(rig: *Rig) !void {
        var p, _ = rig.helloed() catch |err| {
            rig.find("healthy", "with memory back, a new connection is not welcomed: {t}", .{err});
            return err;
        };
        defer p.close();
        var a = try rig.read(&p, .{ .engine = .snapshot });
        defer a.deinit();
        if (a.end != .whole or a.kindAt(0) != .state) {
            rig.find("healthy", "with memory back, the whole state is not read: {t}", .{a.end});
            return error.TestUnexpectedResult;
        }
        _ = rig.callOk(.{ .network = .{ .set_mode = .{ .computer = spare, .mode = rig.nextMode() } } }) catch |err| {
            rig.find("healthy", "with memory back, a call is not accepted: {t}", .{err});
            return err;
        };
        try rig.drain();
    }

    fn lastEvent(rig: *Rig) !u64 {
        var p, const last = try rig.helloed();
        p.close();
        return last;
    }

    fn count(rig: *Rig, call: api.ReadCall) !usize {
        var p, _ = try rig.helloed();
        defer p.close();
        var a = try rig.read(&p, call);
        defer a.deinit();
        if (a.end != .whole) return error.TestUnexpectedResult;
        const body = try tgpa.create(api.ReplyBody);
        defer tgpa.destroy(body);
        try api.decodeAll(api.ReplyBody, a.bodyAt(0), body);
        return switch (body.read) {
            .computers_list => |l| l.rows.len,
            .secrets_list => |l| l.rows.len,
            else => error.TestUnexpectedResult,
        };
    }
};

// ---------------------------------------------------------------------------------------------
// The steps
// ---------------------------------------------------------------------------------------------

const Call = enum { setup, secret, mode };

/// Hosts long enough that a secret's events, and the reply that names them, take more memory
/// than a connection's first answer left it.
fn longHosts() !api.SecretHosts {
    var h: api.SecretHosts = .{};
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" }) |prefix| {
        var buf: [96]u8 = undefined;
        try h.append(try api.Host.init(try std.fmt.bufPrint(&buf, "{s}-mirror-0123456789-abcdefghijklmnop.example-registry.org", .{prefix})));
    }
    return h;
}

fn secretAdd(rig: *Rig) !api.MutationCall {
    rig.made += 1;
    var name_buf: [32]u8 = undefined;
    var value_buf: [48]u8 = undefined;
    return .{ .secrets = .{ .add = .{
        .name = try api.SecretName.init(try std.fmt.bufPrint(&name_buf, "s{d}", .{rig.made})),
        .allowed_hosts = try longHosts(),
        .value = try api.SecretValue.init(try std.fmt.bufPrint(&value_buf, "VALUE_{d}_TOPSECRET", .{rig.made})),
    } } };
}

const Step = union(enum) {
    hello,
    full_house,
    register,
    call: Call,
    driver_result,
    read: api.ReadCall,
    follow_all,
    fan_out,
    gone_before_answer,
    half_closed,
    not_reading,
};

/// What one run of a step saw.
const Outcome = struct {
    /// Connections that waited for an answer and were closed without it.
    unanswered: usize = 0,
    /// A call to send again, with its number, once memory is back: its reply did not come.
    retry: ?api.MutationCall = null,
};

/// Whether a failure in `step` may stop the engine: it strikes an input on its way to the record.
fn mayStop(step: Step) bool {
    return switch (step) {
        .register, .call, .driver_result, .fan_out => true,
        .hello, .full_house, .read, .follow_all, .gone_before_answer, .half_closed, .not_reading => false,
    };
}

/// Whether `step` leaves memory in the engine that stays: a new computer's record.
fn keepsMemory(step: Step) bool {
    return switch (step) {
        .call => |c| c == .setup,
        else => false,
    };
}

/// What each answer must be: whole and the same as with memory, or closed after whole frames
/// of it. Counts those closed.
fn judge(rig: *Rig, got: *const Answer, want: *const Answer, out: *Outcome) void {
    switch (got.end) {
        .whole => if (!got.same(want)) rig.find("answer_differs", "an answer came whole and is not the one given with memory ({d} frames, {d} with memory)", .{ got.frames.items.len, want.frames.items.len }),
        .closed, .cut => {
            out.unanswered += 1;
            if (!got.prefixOf(want)) rig.find("answer_differs", "a connection closed after frames that are not the answer's", .{});
        },
        .corrupt => rig.find("corrupt", "a frame fails its check", .{}),
        .timeout => rig.find("wedged", "no answer and no close within {d} ms", .{wait_ms}),
        .stopped => {},
    }
}

/// The reference answer to `call`, read with memory on a connection of its own.
fn reference(rig: *Rig, call: api.ReadCall) !Answer {
    var r, _ = try rig.helloed();
    defer r.close();
    const a = try rig.read(&r, call);
    if (a.end != .whole) return error.TestUnexpectedResult;
    return a;
}

/// Answers the read of `step`, if it has one, with memory: what the engine keeps of a record
/// once a read needed it, the index of each computer's record, is then held before the step is
/// measured, and only what a failed read left behind shows after it.
fn warm(rig: *Rig, step: Step) !void {
    const call: api.ReadCall = switch (step) {
        .read => |call| call,
        .half_closed => half_closed_read,
        .hello, .full_house, .register, .call, .driver_result, .follow_all, .fan_out, .gone_before_answer, .not_reading => return,
    };
    var a = try reference(rig, call);
    a.deinit();
}

/// The read a peer sends before it closes its side.
const half_closed_read: api.ReadCall = .{ .checkpoints = .{ .list = .{ .computer = Rig.main, .after = null } } };

fn runStep(rig: *Rig, step: Step, at: usize, mode: Mode, out: *Outcome) !void {
    const arm = struct {
        fn f(r: *Rig, i: usize, m: Mode) void {
            r.pressure.arm(i, m == .drought);
        }
    }.f;
    defer rig.pressure.relieve();
    switch (step) {
        .hello => {
            arm(rig, at, mode);
            var p = try Peer.open(rig);
            defer p.close();
            var h: api.Hello = .{ .versions = .{}, .role = .command };
            try h.versions.append(api.version);
            _ = p.send(.hello, 0, 0, &h);
            var a = try collect(&p, .answer);
            defer a.deinit();
            rig.pressure.relieve();
            switch (a.end) {
                .whole => {
                    if (a.kindAt(0) != .welcome) rig.find("answer_differs", "a hello is answered {t}", .{a.kindAt(0)});
                    // A connection welcomed works.
                    var s = try rig.read(&p, .{ .engine = .status });
                    defer s.deinit();
                    if (s.end != .whole) rig.find("welcomed_broken", "a connection welcomed does not answer a read: {t}", .{s.end});
                },
                .closed, .cut => out.unanswered += 1,
                .corrupt, .timeout, .stopped => judge(rig, &a, &a, out),
            }
        },
        .full_house => {
            var idle: [loop.conns_max]Peer = undefined;
            var opened: usize = 0;
            defer for (idle[0..opened]) |*p| p.close();
            while (opened < idle.len) : (opened += 1) {
                idle[opened], _ = try rig.helloed();
            }
            const before = rig.stats().snapshot();
            arm(rig, at, mode);
            var p = try Peer.open(rig);
            defer p.close();
            var h: api.Hello = .{ .versions = .{}, .role = .command };
            try h.versions.append(api.version);
            _ = p.send(.hello, 0, 0, &h);
            var a = try collect(&p, .answer);
            defer a.deinit();
            rig.pressure.relieve();
            const taken = rig.stats().load(.accepted) - before.get(.accepted);
            var closed: usize = 0;
            for (idle[0..opened]) |*q| {
                if (q.closedByEngine()) closed += 1;
            }
            if (taken == 0 and closed > 0) rig.find("idle_closed_for_nothing", "a connection the engine could not take closed {d} idle connection(s) to make room", .{closed});
            if (taken == 1 and closed != 1) rig.find("room", "a connection taken among {d} closed {d} idle ones", .{ loop.conns_max, closed });
            switch (a.end) {
                .whole => if (a.kindAt(0) != .welcome) rig.find("answer_differs", "a hello is answered {t}", .{a.kindAt(0)}),
                .closed, .cut => out.unanswered += 1,
                .corrupt, .timeout, .stopped => judge(rig, &a, &a, out),
            }
        },
        .register => {
            var p, _ = try rig.helloed();
            defer p.close();
            arm(rig, at, mode);
            _ = p.send(.register, 0, 0, &{});
            var a = try collect(&p, .answer);
            defer a.deinit();
            rig.pressure.relieve();
            switch (a.end) {
                .whole => if (a.kindAt(0) != .registered) rig.find("answer_differs", "a register is answered {t}", .{a.kindAt(0)}),
                .closed, .cut => out.unanswered += 1,
                .corrupt, .timeout, .stopped => judge(rig, &a, &a, out),
            }
        },
        .call => |which| {
            var name_buf: [32]u8 = undefined;
            const call: api.MutationCall = switch (which) {
                .setup => setup: {
                    rig.made += 1;
                    break :setup .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(try std.fmt.bufPrint(&name_buf, "c{d}", .{rig.made})), .network_mode = .closed } } };
                },
                .secret => try secretAdd(rig),
                .mode => .{ .network = .{ .set_mode = .{ .computer = Rig.spare, .mode = rig.nextMode() } } },
            };
            var p, _ = try rig.helloed();
            defer p.close();
            arm(rig, at, mode);
            _ = rig.sendCall(&p, call);
            var a = try collect(&p, .answer);
            defer a.deinit();
            rig.pressure.relieve();
            switch (a.end) {
                .whole => {
                    const reply = try Rig.replyOf(&a);
                    if (reply != .accepted) rig.find("answer_differs", "the call is answered {any}", .{reply});
                    rig.number += 1;
                },
                .closed, .cut, .stopped => {
                    if (a.end != .stopped) out.unanswered += 1;
                    out.retry = call;
                },
                .corrupt, .timeout => judge(rig, &a, &a, out),
            }
        },
        .driver_result => {
            var p, _ = try rig.helloed();
            defer p.close();
            // Sized by a first answer: the reads that follow take no memory of their own.
            var first = try rig.read(&p, .{ .engine = .status });
            first.deinit();
            _ = try rig.callOk(.{ .network = .{ .set_mode = .{ .computer = Rig.spare, .mode = rig.nextMode() } } });
            var held: u32 = 0;
            while (true) : (held += 1) {
                rig.mock.mutex.lock();
                const n = rig.mock.held_len;
                rig.mock.mutex.unlock();
                if (n > 0) break;
                if (held > 1000) return error.Timeout;
                sys.sleepMs(1);
            }
            arm(rig, at, mode);
            _ = rig.mock.release(.ok);
            // Two reads, each answered after the turn before it: the second after the driver's
            // result was taken.
            for (0..2) |_| {
                var s = try rig.read(&p, .{ .engine = .status });
                defer s.deinit();
                if (s.end == .stopped) break;
                if (s.end != .whole) {
                    judge(rig, &s, &s, out);
                    break;
                }
            }
        },
        .read => |call| {
            var want = try reference(rig, call);
            defer want.deinit();
            var p, _ = try rig.helloed();
            defer p.close();
            arm(rig, at, mode);
            var a = try rig.read(&p, call);
            defer a.deinit();
            rig.pressure.relieve();
            judge(rig, &a, &want, out);
            if (a.end == .whole) {
                // The connection stays, and answers the same read again.
                var again = try rig.read(&p, call);
                defer again.deinit();
                if (!again.same(&want)) rig.find("survivor_broken", "a connection that stayed answers the same read with {t}", .{again.end});
            }
        },
        .follow_all => {
            var r, const last = try rig.helloed();
            // Events enough to fill the socket and wait in the engine's queue, and fewer than
            // the ring holds, after an event that ends an input.
            var from: u64 = 0;
            for (rig.ends.items) |e| {
                if (e + follow_all_events <= last) from = e;
            }
            const f: api.Follow = .{ .history = rig.history, .after = @fromBackingInt(from) };
            _ = r.send(.follow, 0, 0, &f);
            var want = try collect(&r, .{ .events_to = last });
            defer want.deinit();
            r.close();
            if (want.end != .whole) return error.TestUnexpectedResult;
            var sync, _ = try rig.helloed();
            defer sync.close();
            var first = try rig.read(&sync, .{ .engine = .status });
            first.deinit();
            var p, _ = try rig.helloed();
            defer p.close();
            // A small buffer: the events wait in the engine's queue for it, which grows.
            p.receiveBuffer(2048);
            arm(rig, at, mode);
            _ = p.send(.follow, 0, 0, &f);
            // Two reads: the second is answered after the turn that took the follow. The
            // follower reads only then, so its queue grows the same way every run.
            for (0..2) |_| {
                var s = try rig.read(&sync, .{ .engine = .status });
                defer s.deinit();
                if (s.end != .whole) {
                    judge(rig, &s, &s, out);
                    break;
                }
            }
            rig.pressure.relieve();
            var a = try collect(&p, .{ .events_to = last });
            defer a.deinit();
            judge(rig, &a, &want, out);
            if (a.end == .whole) {
                try expectContiguous(rig, &a, from);
                try followsOn(rig, &p, last);
            }
        },
        .fan_out => {
            const last = try rig.lastEvent();
            var followers: [3]Peer = undefined;
            var opened: usize = 0;
            defer for (followers[0..opened]) |*q| q.close();
            const f: api.Follow = .{ .history = rig.history, .after = @fromBackingInt(last) };
            while (opened < followers.len) : (opened += 1) {
                followers[opened], _ = try rig.helloed();
                _ = followers[opened].send(.follow, 0, 0, &f);
            }
            var sync, _ = try rig.helloed();
            defer sync.close();
            // The follows are taken, and the read's answer sized, before the step.
            var first = try rig.read(&sync, .{ .engine = .status });
            first.deinit();
            const call = try secretAdd(rig);
            var p, _ = try rig.helloed();
            defer p.close();
            arm(rig, at, mode);
            _ = rig.sendCall(&p, call);
            var a = try collect(&p, .answer);
            defer a.deinit();
            // The call's events are handed out in the turn that answered it: the read after it
            // is answered once they are.
            var s = try rig.read(&sync, .{ .engine = .status });
            s.deinit();
            rig.pressure.relieve();
            switch (a.end) {
                .whole => {
                    if ((try Rig.replyOf(&a)) != .accepted) rig.find("answer_differs", "the call is not accepted", .{});
                    rig.number += 1;
                },
                .closed, .cut, .stopped => {
                    if (a.end != .stopped) out.unanswered += 1;
                    out.retry = call;
                },
                .corrupt, .timeout => judge(rig, &a, &a, out),
            }
            if (rig.stopped()) return;
            const now = try rig.lastEvent();
            for (followers[0..opened]) |*q| {
                var e = try collect(q, .{ .events_to = now });
                defer e.deinit();
                switch (e.end) {
                    .whole => try expectContiguous(rig, &e, last),
                    .closed, .cut => out.unanswered += 1,
                    .corrupt, .timeout, .stopped => judge(rig, &e, &e, out),
                }
            }
        },
        .gone_before_answer => {
            var sync, _ = try rig.helloed();
            defer sync.close();
            var first = try rig.read(&sync, .{ .engine = .status });
            first.deinit();
            var p, _ = try rig.helloed();
            arm(rig, at, mode);
            _ = rig.sendRead(&p, .{ .secrets = .{ .list = .{ .after = null } } });
            p.close();
            // Two reads: the second is answered after the turn that took the gone peer's.
            for (0..2) |_| {
                var s = try rig.read(&sync, .{ .engine = .status });
                defer s.deinit();
                if (s.end != .whole) {
                    judge(rig, &s, &s, out);
                    break;
                }
            }
        },
        .half_closed => {
            const call = half_closed_read;
            var want = try reference(rig, call);
            defer want.deinit();
            var p, _ = try rig.helloed();
            defer p.close();
            arm(rig, at, mode);
            _ = rig.sendRead(&p, call);
            _ = std.c.shutdown(p.fd, std.c.SHUT.WR);
            var a = try collect(&p, .answer);
            defer a.deinit();
            // The engine closes once it read the end of the peer's side.
            const after = p.next();
            rig.pressure.relieve();
            judge(rig, &a, &want, out);
            if (a.end == .whole and after != .closed) rig.find("half_closed", "after its answer, a peer that closed its side is not closed: {t}", .{after});
        },
        .not_reading => {
            const call: api.ReadCall = .{ .secrets = .{ .list = .{ .after = null } } };
            var want = try reference(rig, call);
            defer want.deinit();
            var sync, _ = try rig.helloed();
            defer sync.close();
            var first = try rig.read(&sync, .{ .engine = .status });
            first.deinit();
            var p, _ = try rig.helloed();
            defer p.close();
            const reads = 6;
            arm(rig, at, mode);
            for (0..reads) |_| _ = rig.sendRead(&p, call);
            for (0..2) |_| {
                var s = try rig.read(&sync, .{ .engine = .status });
                defer s.deinit();
                if (s.end != .whole) {
                    judge(rig, &s, &s, out);
                    break;
                }
            }
            rig.pressure.relieve();
            // It reads at last: each answer whole, or the connection closed.
            for (0..reads) |_| {
                var a = try collect(&p, .answer);
                defer a.deinit();
                judge(rig, &a, &want, out);
                if (a.end != .whole) break;
            }
        },
    }
}

/// A follower that stayed follows on: a call's events reach it, every one, in order.
fn followsOn(rig: *Rig, p: *Peer, after: u64) !void {
    _ = try rig.callOk(.{ .network = .{ .set_mode = .{ .computer = Rig.spare, .mode = rig.nextMode() } } });
    const now = try rig.lastEvent();
    var e = try collect(p, .{ .events_to = now });
    defer e.deinit();
    if (e.end != .whole) {
        rig.find("survivor_broken", "a follower that stayed has no events after: {t}", .{e.end});
        return;
    }
    try expectContiguous(rig, &e, after);
    try rig.drain();
}

fn expectContiguous(rig: *Rig, e: *const Answer, after: u64) !void {
    var seqs: std.ArrayList(u64) = .empty;
    defer seqs.deinit(tgpa);
    eventSeqs(e, &seqs) catch {
        rig.find("events", "a follower got something other than events", .{});
        return;
    };
    for (seqs.items, after + 1..) |s, want| if (s != want) {
        rig.find("events_gap", "a follower that stayed got event {d} where {d} was due", .{ s, want });
        return;
    };
}

fn stepName(buf: []u8, step: Step) []const u8 {
    return switch (step) {
        .call => |c| std.fmt.bufPrint(buf, "call {t}", .{c}) catch "call",
        .read => |r| switch (r) {
            inline else => |group, tag| std.fmt.bufPrint(buf, "read {t}.{t}", .{ tag, std.meta.activeTag(group) }) catch "read",
        },
        else => @tagName(step),
    };
}

/// Runs `step` once for every allocation it makes, that allocation failing, in `mode`, and holds
/// each run to the properties of this file's first comment.
fn sweep(rig: *Rig, step: Step, mode: Mode) !void {
    var name_buf: [64]u8 = undefined;
    const name = try tgpa.dupe(u8, stepName(&name_buf, step));
    errdefer tgpa.free(name);
    var tally: Tally = .{ .step = name, .mode = mode };
    var at: usize = 0;
    while (at < 5000) : (at += 1) {
        rig.step = name;
        rig.step_mode = mode;
        rig.step_at = at;
        try warm(rig, step);
        try rig.waitNoConnection();
        const live_before = try rig.measure();
        const entries_before = rig.vaultEntries();
        const stats_before = rig.stats().snapshot();
        var out: Outcome = .{};
        try runStep(rig, step, at, mode, &out);
        const struck = rig.pressure.struck();
        if (rig.stopped()) {
            tally.stops += 1;
            const result = try rig.reap();
            if (!mayStop(step)) {
                rig.find("stopped", "the loop returned {any}", .{result});
            } else if (result) |_| {
                rig.find("stopped", "the loop returned with no failure", .{});
            } else |err| if (err != error.OutOfMemory) rig.find("stopped", "the loop returned {t}", .{err});
            try rig.expectNothingLeft();
            try rig.start();
        } else {
            const closed_for_memory = rig.stats().load(.closed_out_of_memory) - stats_before.get(.closed_out_of_memory);
            tally.closed += out.unanswered;
            if (closed_for_memory < out.unanswered) rig.find("uncounted_close", "{d} connection(s) closed with no answer, {d} counted as closed for memory", .{ out.unanswered, closed_for_memory });
            try rig.waitNoConnection();
            const live = try rig.measure();
            // A deleted secret's value stays in the vault as a tombstone until it is revoked
            // (`secret-values-v2`): once those fill the vault's first entries, an add takes a new
            // one, and keeps it. Nothing else is kept.
            const kept_by_vault = rig.vaultEntries() - entries_before;
            if (!keepsMemory(step) and live != live_before + kept_by_vault) rig.find("memory_kept", "with the step's connections gone, the engine holds {d} blocks, {d} before and {d} new in the vault", .{ live, live_before, kept_by_vault });
        }
        if (out.retry) |call| {
            // Its reply did not come: sent again with its number, it is answered as accepted.
            var p, _ = try rig.helloed();
            defer p.close();
            _ = rig.sendCall(&p, call);
            var a = try collect(&p, .answer);
            defer a.deinit();
            const reply = Rig.replyOf(&a) catch {
                rig.find("retry", "a call sent again is answered {t}", .{a.end});
                return error.TestUnexpectedResult;
            };
            if (reply != .accepted) rig.find("retry", "a call sent again is answered {any}", .{reply});
            rig.number += 1;
        }
        try rig.drain();
        try undoCall(rig, step);
        try rig.healthy();
        if (!struck) {
            tally.allocations = at;
            try rig.tallies.append(tgpa, tally);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

/// Takes back what a call step made, once it was made exactly once.
fn undoCall(rig: *Rig, step: Step) !void {
    switch (step) {
        .call => |c| switch (c) {
            .setup => {
                const n = try rig.count(.{ .computers = .list });
                if (n != Rig.fixture_computers + 1) rig.find("once", "{d} computers after a setup, {d} due", .{ n, Rig.fixture_computers + 1 });
                // The computer made is the last listed.
                var p, _ = try rig.helloed();
                defer p.close();
                var a = try rig.read(&p, .{ .computers = .list });
                defer a.deinit();
                const body = try tgpa.create(api.ReplyBody);
                defer tgpa.destroy(body);
                try api.decodeAll(api.ReplyBody, a.bodyAt(0), body);
                const rows = body.read.computers_list.rows.constSlice();
                if (rows.len < Rig.fixture_computers + 1) return;
                _ = try rig.callOk(.{ .computers = .{ .drop = .{ .computer = rows[rows.len - 1].id } } });
                try rig.drain();
            },
            .secret => try undoSecret(rig),
            .mode => {},
        },
        .fan_out => try undoSecret(rig),
        else => {},
    }
}

/// The events `follow_all` asks for at least: four hundred, or half of what the ring holds when
/// that is fewer, so none has left the ring.
const follow_all_events = @min(400, engine.core.limits.events / 2);

/// The secrets the fixture holds: twelve, or as many as the limits hold but the one a step adds.
const fixture_secrets = @min(12, engine.core.limits.secrets - 1);

fn undoSecret(rig: *Rig) !void {
    const n = try rig.count(.{ .secrets = .{ .list = .{ .after = null } } });
    if (n != fixture_secrets + 1) rig.find("once", "{d} secrets after an add, {d} due", .{ n, fixture_secrets + 1 });
    var p, _ = try rig.helloed();
    defer p.close();
    var a = try rig.read(&p, .{ .secrets = .{ .list = .{ .after = null } } });
    defer a.deinit();
    const body = try tgpa.create(api.ReplyBody);
    defer tgpa.destroy(body);
    try api.decodeAll(api.ReplyBody, a.bodyAt(0), body);
    const rows = body.read.secrets_list.rows.constSlice();
    if (rows.len == 0) return;
    _ = try rig.callOk(.{ .secrets = .{ .delete = .{ .secret = rows[rows.len - 1].id } } });
    try rig.drain();
}

/// Starts the engine once for every allocation it makes, that allocation failing: each start
/// that fails for it says so and leaves nothing.
fn sweepStart(rig: *Rig, name: []const u8) !void {
    var at: usize = 0;
    while (at < 5000) : (at += 1) {
        rig.step = name;
        rig.step_mode = .drought;
        rig.step_at = at;
        rig.pressure.arm(at, true);
        const started = support.Running.start(rig.pressure.allocator(), rig.options());
        rig.pressure.relieve();
        if (started) |r| {
            rig.running = r;
            rig.fds_engine = processFds();
            if (rig.pressure.struck()) rig.find("swallowed", "the engine started with allocation {d} failed", .{at});
            try rig.tallies.append(tgpa, .{ .step = name, .mode = .drought, .allocations = at });
            return;
        } else |err| {
            if (err != error.OutOfMemory) rig.find("start", "a start failed {t}", .{err});
            try rig.expectNothingLeft();
        }
    }
    return error.TestUnexpectedResult;
}

/// Two computers with checkpoints, `side` forked from `main`, and `spare`, made with memory.
fn twoComputers(rig: *Rig) !void {
    rig.driverHolds(false);
    var p, _ = try rig.helloed();
    _ = p.send(.register, 0, 0, &{});
    var a = try collect(&p, .answer);
    defer a.deinit();
    p.close();
    var r: api.Registered = undefined;
    try api.decodeAll(api.Registered, a.bodyAt(0), &r);
    rig.session = @backingInt(r.session);
    const calls = [_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
        .{ .network = .{ .allow_host = .{ .computer = Rig.main, .host = try api.Host.init("pypi.org") } } },
        .{ .checkpoints = .{ .create = .{ .computer = Rig.main, .label = try api.Label.init("one") } } },
        .{ .checkpoints = .{ .create = .{ .computer = Rig.main, .label = try api.Label.init("two") } } },
        .{ .checkpoints = .{ .fork = .{ .computer = Rig.main, .checkpoint = @fromBackingInt(2), .name = try api.ComputerName.init("side") } } },
        .{ .checkpoints = .{ .create = .{ .computer = Rig.side, .label = try api.Label.init("three") } } },
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("spare"), .network_mode = .limited } } },
    };
    for (calls[0 .. calls.len - 3 + Rig.fixture_computers]) |*call| {
        _ = try rig.callOk(call.*);
        try rig.drain();
    }
    // Secrets whose list is an answer larger than a socket holds, which takes no memory to make.
    for (0..fixture_secrets) |_| {
        _ = try rig.callOk(try secretAdd(rig));
        try rig.drain();
    }
    rig.driverHolds(true);
}

const read_calls = [_]api.ReadCall{
    .{ .engine = .status },
    .{ .engine = .snapshot },
    .{ .computers = .list },
    .{ .secrets = .{ .list = .{ .after = null } } },
    .{ .record = .{ .query = .{ .computer = null, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
    .{ .record = .{ .query = .{ .computer = Rig.main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
    .{ .record = .{ .verify = .{ .computer = null } } },
    .{ .checkpoints = .{ .list = .{ .computer = Rig.main, .after = null } } },
    .{ .receipts = .{ .list = .{ .computer = Rig.main, .since_ns = null, .until_ns = null, .after = null } } },
    .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(2) } } },
    .{ .receipts = .{ .get = .{ .between = .{ .computer = Rig.side, .from = @fromBackingInt(1), .to = @fromBackingInt(3) } } } },
    .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(2) }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } },
    .{ .receipts = .{ .@"export" = .{ .target = .{ .between = .{ .computer = Rig.side, .from = @fromBackingInt(1), .to = @fromBackingInt(3) } }, .format = .jsonl, .include_record = true, .include_diffs = false, .dest_path = null } } },
};

test "the server on its socket, every allocation of every step failed, alone and with every one after it" {
    const rig = try tgpa.create(Rig);
    defer tgpa.destroy(rig);
    try rig.init();
    defer rig.deinit();
    defer for (rig.tallies.items) |t| {
        // A start's name is static; every step's was made.
        if (!std.mem.startsWith(u8, t.step, "start")) tgpa.free(t.step);
    };

    defer for (rig.findings.items) |f| {
        std.debug.print("{s} ({t}, allocation {d}, {d} time(s)): {s}: {s}\n", .{ f.step, f.mode, f.at, f.times, f.what, f.detail });
    };
    try sweepStart(rig, "start on no data");
    errdefer if (rig.running != null) rig.stop() catch {};
    try twoComputers(rig);
    try rig.stop();
    try sweepStart(rig, "start on data");

    var steps: std.ArrayList(Step) = .empty;
    defer steps.deinit(tgpa);
    try steps.appendSlice(tgpa, &.{ .hello, .full_house, .register, .{ .call = .setup }, .{ .call = .secret }, .{ .call = .mode }, .driver_result });
    for (read_calls) |r| try steps.append(tgpa, .{ .read = r });
    try steps.appendSlice(tgpa, &.{ .follow_all, .fan_out, .gone_before_answer, .half_closed, .not_reading });
    // `SILO_OOM_STEPS=text` runs only the steps whose name holds the text.
    const only = sys.getenv("SILO_OOM_STEPS");
    for (steps.items) |step| {
        var name_buf: [64]u8 = undefined;
        if (only) |text| if (std.mem.indexOf(u8, stepName(&name_buf, step), text) == null) continue;
        for ([_]Mode{ .spike, .drought }) |mode| try sweep(rig, step, mode);
    }
    try rig.stop();

    if (sys.getenv("SILO_OOM_TALLY") != null) {
        for (rig.tallies.items) |t| std.debug.print("{s:<34} {t:<8} {d:>4} allocations, {d} stops, {d} connections closed\n", .{ t.step, t.mode, t.allocations, t.stops, t.closed });
    }
    if (rig.findings.items.len > 0) return error.TestUnexpectedResult;
}
