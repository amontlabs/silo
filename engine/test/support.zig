//! What the engine's tests share: a short private directory for an engine's data, an engine
//! running on a thread of the test, and a search of every file under a directory.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const socket = io.socket;

/// A directory for one test, removed with everything in it at the end. It is made under
/// `$ATELIER_TMP` when that is short enough for a socket path, else under `/tmp`.
pub const TmpDir = struct {
    buf: sys.PathBuf,
    len: usize,

    pub fn make(name: []const u8) !TmpDir {
        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const given = blk: {
            if (sys.getenv("ATELIER_TMP")) |t| {
                if (t.len < 40) break :blk t;
            }
            break :blk "/tmp";
        };
        // The base with its links resolved (`/tmp` is a link on a Mac): an export refuses a
        // path through a link.
        var given_buf: sys.PathBuf = undefined;
        var real_buf: [sys.path_max]u8 = undefined;
        const base = try sys.realpath(try sys.pathZ(&given_buf, "{s}", .{given}), &real_buf);
        var d: TmpDir = .{ .buf = undefined, .len = 0 };
        const p = try sys.pathZ(&d.buf, "{s}/silo-{s}-{x}", .{ std.mem.trimEnd(u8, base, "/"), name, std.mem.readInt(u32, &rnd, .little) });
        d.len = p.len;
        try sys.mkdirPrivate(p);
        return d;
    }

    pub fn path(self: *const TmpDir) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    /// A path under the directory.
    pub fn sub(self: *const TmpDir, buf: *sys.PathBuf, rel: []const u8) ![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ self.path(), rel });
    }

    pub fn remove(self: *const TmpDir) void {
        removeTree(std.testing.allocator, self.path());
    }
};

pub fn removeTree(gpa: std.mem.Allocator, p: [:0]const u8) void {
    const info = sys.stat(p) catch return;
    switch (info.kind) {
        .directory => {
            const names = sys.listDir(gpa, p) catch return;
            defer sys.freeNames(gpa, names);
            for (names) |n| {
                var buf: sys.PathBuf = undefined;
                const child = sys.pathZ(&buf, "{s}/{s}", .{ p, n }) catch continue;
                removeTree(gpa, child);
            }
            _ = std.c.rmdir(p.ptr);
        },
        .file, .socket, .symlink, .other => sys.unlink(p) catch {},
    }
}

/// The first file under `dir` that holds `needle`, written into `found`, or null.
pub fn findInFiles(gpa: std.mem.Allocator, dir: [:0]const u8, needle: []const u8, found: *sys.PathBuf) !?[]const u8 {
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    for (names) |n| {
        var buf: sys.PathBuf = undefined;
        const child = try sys.pathZ(&buf, "{s}/{s}", .{ dir, n });
        const info = try sys.stat(child);
        switch (info.kind) {
            .directory => if (try findInFiles(gpa, child, needle, found)) |f| return f,
            .file => {
                const bytes = try sys.readFileAlloc(gpa, child, 1 << 30);
                defer gpa.free(bytes);
                if (std.mem.indexOf(u8, bytes, needle) != null) {
                    @memcpy(found[0..child.len], child);
                    return found[0..child.len];
                }
            },
            .socket, .symlink, .other => {},
        }
    }
    return null;
}

/// An engine running its loop on a thread of the test.
pub const Running = struct {
    engine: *loop.Engine,
    thread: std.Thread,
    result: loop.RunError!void = {},
    /// Whether the loop has returned, by itself or asked to.
    returned: std.atomic.Value(bool) = .init(false),

    pub fn start(gpa: std.mem.Allocator, opts: loop.Options) !*Running {
        const self = try gpa.create(Running);
        errdefer gpa.destroy(self);
        self.* = .{ .engine = try loop.Engine.start(gpa, opts), .thread = undefined };
        errdefer self.engine.deinit(.crash);
        self.thread = try std.Thread.spawn(.{}, runLoop, .{self});
        return self;
    }

    fn runLoop(self: *Running) void {
        self.result = self.engine.run();
        self.returned.store(true, .release);
    }

    /// Whether the loop returned by itself within `ms`.
    pub fn returnedWithin(self: *Running, ms: u32) bool {
        var waited: u32 = 0;
        while (!self.returned.load(.acquire)) : (waited += 5) {
            if (waited >= ms) return false;
            sys.sleepMs(5);
        }
        return true;
    }

    /// Stops the engine cleanly and frees it. The loop has returned, so its state is one
    /// between two inputs: it is held to its invariants. A broken invariant is reported before
    /// the loop's own failure, so a failure a test expects never hides one.
    pub fn stop(self: *Running, gpa: std.mem.Allocator) !void {
        self.engine.requestStop();
        self.thread.join();
        const result = self.result;
        const held = self.engine.state().check();
        self.engine.deinit(.clean);
        gpa.destroy(self);
        try held;
        try result;
    }

    /// Stops the engine as a crash would: no save, the log left to replay. As `stop`, a broken
    /// invariant is reported first, even when the loop stopped with a failure the test expects.
    pub fn kill(self: *Running, gpa: std.mem.Allocator) !void {
        self.engine.requestStop();
        self.thread.join();
        const result = self.result;
        const held = self.engine.state().check();
        self.engine.deinit(.crash);
        gpa.destroy(self);
        try held;
        try result;
    }

    /// Waits for the engine to stop by itself, as `crash_after_flushes` makes it, and frees it
    /// without saving, as a crash would leave it.
    pub fn waitCrash(self: *Running, gpa: std.mem.Allocator) !void {
        self.thread.join();
        const result = self.result;
        const held = self.engine.state().check();
        self.engine.deinit(.crash);
        gpa.destroy(self);
        try held;
        try std.testing.expectError(error.Crashed, result);
    }
};

/// Waits until `cond` holds, for at most `ms`.
pub fn waitFor(ms: u32, ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) !void {
    var waited: u32 = 0;
    while (!cond(ctx)) : (waited += 5) {
        if (waited >= ms) return error.Timeout;
        sys.sleepMs(5);
    }
}

/// Waits until the engine whose data is at `data` has no operation under way, as the engine
/// itself answers: a status is answered between two inputs, never in the middle of one. After
/// it, nothing changes the engine's state until the test calls it again.
pub fn waitIdle(data: []const u8) !void {
    const cl = try client_mod.Client.open(std.testing.allocator, data, .{});
    defer cl.close();
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        const p = switch (try cl.snapshot()) {
            .ok => |p| p,
            .refused => return error.TestUnexpectedResult,
        };
        const ops = p.operations.len;
        std.testing.allocator.destroy(p);
        if (ops == 0) return;
        if (tries > 1000) return error.Timeout;
        sys.sleepMs(5);
    }
}

/// What a `FakeEngine` does with one request it gets.
pub const RequestAnswer = union(enum) {
    /// Closes the connection unanswered: as an engine that stopped once the call was carried out.
    close,
    /// Answers with this reply, under the request's number.
    reply: api.Reply,
    /// Answers with a reply whose body does not read.
    garbage,
};

/// An engine a test scripts: it speaks the engine's protocol on the socket of a data directory
/// and sends what the test tells it to, right or wrong. For clients that must cope with an engine
/// that misbehaves, which the real one never does.
pub const FakeEngine = struct {
    gpa: std.mem.Allocator,
    listen_fd: sys.Fd,
    thread: std.Thread,
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// Set by `closeConnections`, and cleared once every connection is closed.
    close_requested: std.atomic.Value(bool) = .init(false),
    mutex: sys.Mutex = .{},
    /// The whole state it answers a snapshot with. Changed only with `mutex` held.
    projection: *core.projection.Projection,
    /// What it sends after each `follow` it gets: the n-th follow gets the n-th batch.
    follows: []const []const api.EventRecord,
    follows_seen: usize = 0,
    /// The role each `hello` gave, in order.
    roles: [16]api.ClientRole = undefined,
    roles_len: usize = 0,
    conns: [8]sys.Fd = @splat(-1),
    buf: *socket.FrameBuf,
    /// What it does with the n-th request it gets. Past the list, a request is refused with
    /// `not_supported_in_mvp`.
    requests: []const RequestAnswer = &.{},
    requests_seen: usize = 0,
    /// The session and the number of each of the first requests it got, in order.
    seen: [16][2]u64 = undefined,
    /// Sessions are numbered from 1, in the order of the registers.
    registers_seen: u64 = 0,

    pub fn start(gpa: std.mem.Allocator, data: [:0]const u8, history: api.HistoryId, follows: []const []const api.EventRecord) !*FakeEngine {
        var run_buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&run_buf, "{s}/run", .{data}));
        var sock_buf: sys.PathBuf = undefined;
        const self = try gpa.create(FakeEngine);
        errdefer gpa.destroy(self);
        const projection = try gpa.create(core.projection.Projection);
        errdefer gpa.destroy(projection);
        const state = try gpa.create(core.State);
        defer gpa.destroy(state);
        state.init(history);
        projection.fill(state);
        self.* = .{
            .gpa = gpa,
            .listen_fd = try socket.listen(try loop.datadir.socketPathOf(&sock_buf, data)),
            .thread = undefined,
            .projection = projection,
            .follows = follows,
            .buf = try gpa.create(socket.FrameBuf),
        };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    pub fn stop(self: *FakeEngine) void {
        self.stop_requested.store(true, .release);
        self.thread.join();
        for (self.conns) |fd| if (fd >= 0) sys.close(fd);
        sys.close(self.listen_fd);
        self.gpa.destroy(self.buf);
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self);
    }

    /// The roles the clients gave so far.
    pub fn rolesSeen(self: *FakeEngine, out: *[16]api.ClientRole) []const api.ClientRole {
        self.mutex.lock();
        defer self.mutex.unlock();
        out.* = self.roles;
        return out[0..self.roles_len];
    }

    /// Makes it answer the requests it gets as `answers` say, in order. Called before any comes.
    pub fn answerRequests(self: *FakeEngine, answers: []const RequestAnswer) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.requests = answers;
    }

    /// The session and number of every request it got so far, up to the first 16.
    pub fn requestsSeen(self: *FakeEngine, out: *[16][2]u64) []const [2]u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        out.* = self.seen;
        return out[0..@min(self.requests_seen, out.len)];
    }

    /// How many `follow` messages it got so far.
    pub fn followsSeen(self: *FakeEngine) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.follows_seen;
    }

    /// Whether it got two `follow` messages: a follower followed, then started again.
    pub fn followedTwice(self: *FakeEngine) bool {
        return self.followsSeen() >= 2;
    }

    /// Closes every connection it holds, as an engine closes the connections that sat idle too
    /// long, and returns once they are closed.
    pub fn closeConnections(self: *FakeEngine) void {
        self.close_requested.store(true, .release);
        while (self.close_requested.load(.acquire)) sys.sleepMs(2);
    }

    /// Moves the whole state it answers with to event `seq`.
    pub fn setSeq(self: *FakeEngine, seq: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.projection.seq = @fromBackingInt(seq);
    }

    fn serve(self: *FakeEngine) void {
        while (!self.stop_requested.load(.acquire)) {
            if (self.close_requested.load(.acquire)) {
                for (&self.conns) |*slot| {
                    if (slot.* >= 0) sys.close(slot.*);
                    slot.* = -1;
                }
                self.close_requested.store(false, .release);
            }
            var fds: [9]std.c.pollfd = undefined;
            fds[0] = .{ .fd = self.listen_fd, .events = std.c.POLL.IN, .revents = 0 };
            var n: usize = 1;
            for (self.conns) |fd| {
                if (fd < 0) continue;
                fds[n] = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
                n += 1;
            }
            if (std.c.poll(&fds, @intCast(n), 20) <= 0) continue;
            if (fds[0].revents != 0) {
                if (socket.acceptNext(self.listen_fd) catch null) |fd| {
                    socket.setTimeouts(fd, 2000);
                    for (&self.conns) |*slot| {
                        if (slot.* < 0) {
                            slot.* = fd;
                            break;
                        }
                    } else sys.close(fd);
                }
            }
            for (fds[1..n]) |pfd| {
                if (pfd.revents == 0) continue;
                self.onFrame(pfd.fd) catch self.drop(pfd.fd);
            }
        }
    }

    fn drop(self: *FakeEngine, fd: sys.Fd) void {
        for (&self.conns) |*slot| {
            if (slot.* == fd) {
                sys.close(fd);
                slot.* = -1;
            }
        }
    }

    fn onFrame(self: *FakeEngine, fd: sys.Fd) !void {
        var count: u64 = 0;
        const msg = switch (socket.readFrame(fd, self.buf, &count)) {
            .message => |m| m,
            .closed, .bad, .refuse => return error.Closed,
        };
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (msg.header.kind) {
            .hello => {
                var hello: api.Hello = undefined;
                try socket.decodeBody(.hello, &msg, &hello);
                if (self.roles_len < self.roles.len) {
                    self.roles[self.roles_len] = hello.role;
                    self.roles_len += 1;
                }
                const welcome: api.Welcome = .{ .version = api.version, .history = self.projection.history, .last_event = self.projection.seq, .nonce = @splat(0) };
                try socket.sendMessage(fd, self.buf, .welcome, 0, 0, &socket.no_nonce, &welcome);
            },
            .register => {
                self.registers_seen += 1;
                const registered: api.Registered = .{ .session = @fromBackingInt(self.registers_seen) };
                try socket.sendMessage(fd, self.buf, .registered, self.registers_seen, 0, &socket.no_nonce, &registered);
            },
            .read => try self.sendState(fd),
            .follow => {
                const nth = self.follows_seen;
                self.follows_seen += 1;
                if (nth >= self.follows.len) return;
                var at: usize = 0;
                const records = self.follows[nth];
                while (at < records.len) {
                    const take = @min(records.len - at, api.events_per_message_max);
                    const events = try self.gpa.create(api.Events);
                    defer self.gpa.destroy(events);
                    events.* = .{ .history = self.projection.history, .records = .{} };
                    for (records[at..][0..take]) |r| try events.records.append(r);
                    try socket.sendMessage(fd, self.buf, .events, 0, 0, &socket.no_nonce, events);
                    at += take;
                }
            },
            .request => {
                const nth = self.requests_seen;
                self.requests_seen += 1;
                if (nth < self.seen.len) self.seen[nth] = .{ msg.header.session, msg.header.number };
                const answer: RequestAnswer = if (nth < self.requests.len) self.requests[nth] else .{ .reply = .{ .refused = .not_supported_in_mvp } };
                switch (answer) {
                    .close => return error.Closed,
                    .garbage => {
                        // A reply of a case the protocol does not have.
                        self.buf[api.header_size] = 0xff;
                        try socket.sendRaw(fd, self.buf, .reply, msg.header.session, msg.header.number, &socket.no_nonce, 1);
                    },
                    .reply => |r| {
                        const reply = try self.gpa.create(api.ReplyBody);
                        defer self.gpa.destroy(reply);
                        reply.* = .{ .call = r };
                        try socket.sendMessage(fd, self.buf, .reply, msg.header.session, msg.header.number, &socket.no_nonce, reply);
                    },
                }
            },
            .welcome, .registered, .reply, .state, .events, .resync, .error_msg => return error.Closed,
        }
    }

    /// The whole state, as the engine sends it: in `state` messages.
    fn sendState(self: *FakeEngine, fd: sys.Fd) !void {
        const Projection = core.projection.Projection;
        const bytes_buf = try self.gpa.alloc(u8, comptime api.maxEncodedSize(Projection));
        defer self.gpa.free(bytes_buf);
        const bytes = try api.encodeToBuffer(Projection, self.projection, bytes_buf);
        const size = @FieldType(api.StateChunk, "bytes").capacity;
        const count = @max(1, (bytes.len + size - 1) / size);
        const chunk = try self.gpa.create(api.StateChunk);
        defer self.gpa.destroy(chunk);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            chunk.* = .{
                .history = self.projection.history,
                .event_seq = self.projection.seq,
                .index = @intCast(i),
                .count = @intCast(count),
                .bytes = try @FieldType(api.StateChunk, "bytes").init(bytes[i * size .. @min(bytes.len, (i + 1) * size)]),
            };
            try socket.sendMessage(fd, self.buf, .state, 0, 0, &socket.no_nonce, chunk);
        }
    }
};

/// The characters that change how a terminal shows text without being seen: bidi controls,
/// zero-width and other format characters, line and paragraph separators, and tags. Kept here,
/// apart from the code that escapes them, so a test holds that code to a list of its own.
pub fn invisible(cp: u21) bool {
    return cp == 0xad or cp == 0x61c or cp == 0x180e or (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x206f) or cp == 0xfeff or
        (cp >= 0xfff9 and cp <= 0xfffb) or (cp >= 0xe0000 and cp <= 0xe007f);
}

/// Where `out` holds what must not reach a terminal as it is: a control character but the
/// newline, DEL, a C1 control, a byte that is not UTF-8, or an invisible character; null when
/// it holds none.
pub fn unsafeForTerminal(out: []const u8) ?usize {
    var i: usize = 0;
    while (i < out.len) {
        const b = out[i];
        if (b == '\n' or (b >= 0x20 and b < 0x7f)) {
            i += 1;
            continue;
        }
        if (b < 0x80) return i;
        const len = std.unicode.utf8ByteSequenceLength(b) catch return i;
        if (i + len > out.len) return i;
        const cp = std.unicode.utf8Decode(out[i..][0..len]) catch return i;
        if (cp < 0xa0 or invisible(cp)) return i;
        i += len;
    }
    return null;
}
