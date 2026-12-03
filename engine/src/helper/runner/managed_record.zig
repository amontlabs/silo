//! A managed computer's lines for the record (`sources-number-their-lines-v2`,
//! `lines-bypass-the-core`): the helper sends them to the engine's recorder on
//! `{data}/run/record.sock`, apart from the engine's core.
//!
//! Three sources of the helper number their lines, each in counts of its own:
//!
//! - **the boundary** (`outside_fact: boundary`): every line `boundary.record.Record` writes,
//!   after its last search for the values of secrets, read again as the record's kinds
//!   (`boundaryLine`);
//! - **the disk tap** (`outside_fact: disk_tap`): each file fact the journal's observer gives, as
//!   `file_change`, and each gap it gives as `disk_gap` (`fileChange`, `diskGap`);
//! - **Silo's kernel** (`inside_report: kernel_ring`): each record of the report rings, as
//!   `process`, `file` or `connection` (`kernelLine`). These are reports: the recorder marks
//!   them so.
//!
//! A source never waits for the engine. Each keeps the lines not yet acknowledged in a bounded
//! ring (`Numbered`). A line that finds the ring full is dropped and keeps its number, so the
//! recorder writes an exact gap for it (`record-under-a-flood`): no line is lost unsaid, and none
//! already kept is pushed out for a newer one. A quarter of each ring is kept for the lines a
//! flood of others must not crowd out (`Class.kept`): the boundary's decisions and model traffic,
//! the disk tap's gaps, and the kernel's process lifecycle, which the runs are built from. The
//! boundary, whose decisions they are, has the largest ring.
//!
//! The link (`Link`) runs on a thread of its own. It says hello for each source, sends the lines
//! from the number after the last the recorder holds, forgets what it acknowledges, sends the last
//! number as a heartbeat when it has nothing new to say, and ends each count with its final number
//! when the helper stops. A recorder that is not there (a helper run with no engine) or that went
//! away is tried again: a count the recorder still holds is taken up where it stopped, and one it
//! does not hold is opened anew, its lines numbered again from 1.
//!
//! What the matcher decides of each fact is an opinion, kept apart from the record
//! (`opinion-stored-apart`): `Opinions` appends it to `{computer}/opinions.jsonl`, outside
//! `{data}/record/`.
//!
//! On the link, little-endian, every frame either way starts with its length (the bytes after
//! it), the computer, and the source's origin: `0` for an outside fact and `1` for an inside
//! report, then its place in the recorder's list of such sources. A frame to the recorder then
//! holds one frame of `recorder.counts` (hello, line, heartbeat or end); a frame from it, one
//! answer of fixed size (`Reply`).

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const adapters = @import("helper_adapters");
const matcher_mod = @import("matcher");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const observer = storage.observer;
const ring_drain = daemon.ring_drain;
const ring_matcher = adapters.ring_matcher;
const types = matcher_mod.types;

pub const Fd = sys.Fd;

/// The helper's sources that number their lines.
pub const Stream = enum { boundary, disk_tap, kernel_ring };
pub const stream_count = 3;

fn indexOf(s: Stream) usize {
    return switch (s) {
        .boundary => 0,
        .disk_tap => 1,
        .kernel_ring => 2,
    };
}

fn streamAt(i: usize) Stream {
    return switch (i) {
        0 => .boundary,
        1 => .disk_tap,
        else => .kernel_ring,
    };
}

/// A source's origin on the link: an outside fact (0) or an inside report (1), and its place in
/// the recorder's list of such sources (`recorder.Source.Outside`, `recorder.Source.Inside`).
pub fn originOf(s: Stream) [2]u8 {
    return switch (s) {
        .boundary => .{ 0, 0 },
        .disk_tap => .{ 0, 1 },
        .kernel_ring => .{ 1, 0 },
    };
}

fn streamOf(kind: u8, tag: u8) ?Stream {
    return switch (kind) {
        0 => switch (tag) {
            0 => .boundary,
            1 => .disk_tap,
            else => null,
        },
        1 => switch (tag) {
            0 => .kernel_ring,
            else => null,
        },
        else => null,
    };
}

/// The version of the helper's sources, which the recorder's mark of each count names.
pub const source_version: u32 = 1;
/// A frame's length, its computer and its origin.
pub const envelope_size = 4 + 8 + 2;
/// The bytes of an answer after its length: computer, origin, what, and three numbers.
pub const reply_body_size = 8 + 2 + 1 + 24;
pub const reply_size = 4 + reply_body_size;
/// The longest line a source keeps: its kind and fields.
pub const line_max = 16 * 1024;
/// The longest frame the link sends: one line.
const frame_max = envelope_size + 1 + 8 + 8 + line_max;

/// What the recorder answers a source (`recorder.counts.Reply`).
pub const Reply = struct {
    stream: Stream,
    what: union(enum) {
        welcome: struct { count: u64, last_held: u64, process: u64 },
        ack: struct { count: u64, last: u64 },
        ended: struct { count: u64, last: u64 },
        stale: struct { count: u64 },
    },
};

/// Reads one answer for `computer`; null when it is not one.
pub fn decodeReply(bytes: *const [reply_size]u8, computer: u64) ?Reply {
    if (std.mem.readInt(u32, bytes[0..4], .little) != reply_body_size) return null;
    if (std.mem.readInt(u64, bytes[4..12], .little) != computer) return null;
    const stream = streamOf(bytes[12], bytes[13]) orelse return null;
    const a = std.mem.readInt(u64, bytes[15..23], .little);
    const b = std.mem.readInt(u64, bytes[23..31], .little);
    const d = std.mem.readInt(u64, bytes[31..39], .little);
    return switch (bytes[14]) {
        1 => .{ .stream = stream, .what = .{ .welcome = .{ .count = a, .last_held = b, .process = d } } },
        2 => .{ .stream = stream, .what = .{ .ack = .{ .count = a, .last = b } } },
        3 => .{ .stream = stream, .what = .{ .ended = .{ .count = a, .last = b } } },
        4 => .{ .stream = stream, .what = .{ .stale = .{ .count = a } } },
        else => null,
    };
}

// ---------------------------------------------------------------------------------------------
// The lines a source keeps until the recorder holds them
// ---------------------------------------------------------------------------------------------

/// One source's lines, numbered, kept until acknowledged: a ring of bytes and a ring of entries,
/// both of fixed size. Not locked: `Link` holds its lock around it.
pub const Numbered = struct {
    bytes: []u8,
    entries: []Entry,
    head: usize = 0,
    len: usize = 0,
    /// Where the oldest line kept starts, and where the next goes, counted from the start: the
    /// place in `bytes` is the rest after dividing by its length.
    byte_lo: u64 = 0,
    byte_hi: u64 = 0,
    /// The number the next line gets.
    next_n: u64 = 1,
    /// The count the recorder gave, once it welcomed this source.
    count: ?u64 = null,
    /// Whether the recorder welcomed this source on the link as it is now.
    welcomed: bool = false,
    /// The last number sent on the link as it is now, a line or a heartbeat.
    sent: u64 = 0,
    acked: u64 = 0,
    /// A hello is owed: the link is new, or the recorder no longer holds the count.
    hello_owed: bool = true,
    end_sent: bool = false,
    ended: bool = false,
    /// When the last frame of this source was sent.
    last_frame_ns: u64 = 0,
    /// The ordinary lines kept, and their bytes.
    ordinary_len: usize = 0,
    ordinary_bytes: u64 = 0,
    /// Lines given numbers, and those dropped for want of room.
    numbered: u64 = 0,
    dropped: u64 = 0,

    pub const Entry = struct { n: u64, off: u64, len: u32, class: Class };
    /// Whether a line may take the room kept: `ordinary` lines never take more than three
    /// quarters of the ring, so a flood of them leaves a quarter for the `kept` ones; a `kept`
    /// line takes any room free, and an ordinary one any room free within its three quarters.
    pub const Class = enum { ordinary, kept };

    pub fn init(gpa: std.mem.Allocator, bytes_max: usize, entries_max: usize) error{OutOfMemory}!Numbered {
        const bytes = try gpa.alloc(u8, bytes_max);
        errdefer gpa.free(bytes);
        return .{ .bytes = bytes, .entries = try gpa.alloc(Entry, entries_max) };
    }

    pub fn deinit(self: *Numbered, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.bytes);
        gpa.free(self.bytes);
        gpa.free(self.entries);
    }

    /// Gives the next number to the line `kind` and `fields`, and keeps it; dropped, its number
    /// still taken, when it does not fit.
    pub fn put(self: *Numbered, kind: []const u8, fields: []const u8) void {
        self.putAs(kind, fields, .ordinary);
    }

    /// As `put`; a line `kept` may also take the room kept for such lines.
    pub fn putAs(self: *Numbered, kind: []const u8, fields: []const u8, class: Class) void {
        const n = self.next_n;
        self.next_n += 1;
        self.numbered += 1;
        if (kind.len == 0 or kind.len > 64 or 1 + kind.len + fields.len > line_max or self.len == self.entries.len) {
            self.dropped += 1;
            return;
        }
        const len = 1 + kind.len + fields.len;
        const cap: u64 = self.bytes.len;
        switch (class) {
            .ordinary => if (self.ordinary_len >= self.entries.len - self.entries.len / 4 or self.ordinary_bytes + len > cap - cap / 4) {
                self.dropped += 1;
                return;
            },
            .kept => {},
        }
        const pos = self.byte_hi % cap;
        const pad: u64 = if (pos + len > cap) cap - pos else 0;
        const used = self.byte_hi + pad + len - self.byte_lo;
        if (used > cap) {
            self.dropped += 1;
            return;
        }
        // The bytes a wrap leaves unused count as taken: an ordinary line leaves the kept quarter
        // free whatever padding it costs.
        switch (class) {
            .ordinary => if (cap - used < cap / 4) {
                self.dropped += 1;
                return;
            },
            .kept => {},
        }
        const off = self.byte_hi + pad;
        const dst = self.bytes[@intCast(off % cap)..][0..len];
        dst[0] = @intCast(kind.len);
        @memcpy(dst[1..][0..kind.len], kind);
        @memcpy(dst[1 + kind.len ..], fields);
        self.entries[(self.head + self.len) % self.entries.len] = .{ .n = n, .off = off, .len = @intCast(len), .class = class };
        self.len += 1;
        self.byte_hi = off + len;
        switch (class) {
            .ordinary => {
                self.ordinary_len += 1;
                self.ordinary_bytes += len;
            },
            .kept => {},
        }
    }

    /// `k` numbers taken by lines the source could not give: the recorder writes them as a gap.
    pub fn skip(self: *Numbered, k: u64) void {
        self.next_n += k;
        self.numbered += k;
        self.dropped += k;
    }

    fn at(self: *const Numbered, i: usize) *const Entry {
        return &self.entries[(self.head + i) % self.entries.len];
    }

    fn body(self: *const Numbered, e: *const Entry) []const u8 {
        return self.bytes[@intCast(e.off % self.bytes.len)..][0..e.len];
    }

    /// Lets go of every line up to `upto`: the recorder holds them.
    fn forget(self: *Numbered, upto: u64) void {
        while (self.len > 0 and self.at(0).n <= upto) {
            const e = self.at(0);
            std.crypto.secureZero(u8, self.bytes[@intCast(e.off % self.bytes.len)..][0..e.len]);
            switch (e.class) {
                .ordinary => {
                    self.ordinary_len -= 1;
                    self.ordinary_bytes -= e.len;
                },
                .kept => {},
            }
            self.head = (self.head + 1) % self.entries.len;
            self.len -= 1;
        }
        self.byte_lo = if (self.len > 0) self.at(0).off else self.byte_hi;
    }

    /// The count was lost: the lines kept are numbered again from 1 for the next count, their
    /// order and the numbers dropped between them kept.
    fn renumber(self: *Numbered) void {
        const base = self.acked;
        for (0..self.len) |i| self.entries[(self.head + i) % self.entries.len].n -= base;
        self.next_n -= base;
        self.acked = 0;
        self.sent = 0;
    }

    /// The first line kept that was not sent yet.
    fn firstUnsent(self: *const Numbered) ?usize {
        for (0..self.len) |i| {
            if (self.at(i).n > self.sent) return i;
        }
        return null;
    }

    /// Takes in one answer of the recorder for this source, from a process of id `process`.
    fn answer(self: *Numbered, r: Reply, process: u64) void {
        switch (r.what) {
            .welcome => |w| {
                // A welcome for another process never gives this one its count.
                if (w.process != process) return;
                const same = if (self.count) |cur| cur == w.count else false;
                if (!same and self.count != null) self.renumber();
                self.count = w.count;
                if (w.last_held >= self.next_n) self.next_n = w.last_held + 1;
                self.forget(w.last_held);
                self.sent = w.last_held;
                self.acked = w.last_held;
                self.welcomed = true;
                self.hello_owed = false;
            },
            .ack => |a| {
                const cur = self.count orelse return;
                if (cur != a.count) return;
                self.forget(a.last);
                self.acked = @max(self.acked, a.last);
            },
            .ended => |e| {
                const cur = self.count orelse return;
                if (cur != e.count) return;
                self.forget(e.last);
                self.ended = true;
            },
            .stale => |s| {
                const cur = self.count orelse return;
                if (cur != s.count) return;
                // The recorder no longer holds the count: a new one is asked for, and the lines
                // kept are sent in it.
                self.welcomed = false;
                self.hello_owed = true;
                self.count = null;
                self.renumber();
            },
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Frames
// ---------------------------------------------------------------------------------------------

const Out = struct {
    buf: []u8,
    len: usize = 0,
    pos: usize = 0,

    fn room(o: *const Out) usize {
        return o.buf.len - o.len;
    }

    fn compact(o: *Out) void {
        if (o.pos == 0) return;
        std.mem.copyForwards(u8, o.buf[0 .. o.len - o.pos], o.buf[o.pos..o.len]);
        o.len -= o.pos;
        o.pos = 0;
    }

    fn int(o: *Out, comptime T: type, v: T) void {
        std.mem.writeInt(T, o.buf[o.len..][0..@sizeOf(T)], v, .little);
        o.len += @sizeOf(T);
    }

    fn bytes(o: *Out, b: []const u8) void {
        @memcpy(o.buf[o.len..][0..b.len], b);
        o.len += b.len;
    }

    fn envelope(o: *Out, computer: u64, s: Stream, frame_len: usize) void {
        const origin = originOf(s);
        o.int(u32, @intCast(8 + 2 + frame_len));
        o.int(u64, computer);
        o.bytes(&origin);
    }
};

// ---------------------------------------------------------------------------------------------
// The link to the recorder
// ---------------------------------------------------------------------------------------------

pub const Options = struct {
    /// The bytes and lines each source keeps until the recorder holds them; the boundary's
    /// decisions have room of their own, four times as large.
    bytes_max: usize = 1 << 20,
    entries_max: usize = 4096,
    boundary_scale: usize = 4,
    /// How long a source with nothing new waits before it says its last number again.
    heartbeat_ms: u32 = 10_000,
    /// How long the link waits before it tries the recorder again.
    retry_ms: u32 = 500,
    /// How long a stop waits for the recorder to take the last lines and end each count.
    end_wait_ms: u32 = 3_000,
};

pub const Link = struct {
    gpa: std.mem.Allocator,
    computer: u64,
    /// Who asks for the counts: one id for this process, never 0.
    process: u64,
    opts: Options,
    path_buf: sys.PathBuf = @splat(0),
    path_len: usize = 0,
    mutex: sys.Mutex = .{},
    streams: [stream_count]Numbered,
    wake: sys.Wake,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    fd: Fd = -1,
    out: Out,
    in_buf: [reply_size]u8 = @splat(0),
    in_len: usize = 0,
    next_try_ns: u64 = 0,
    last_ns: u64 = 0,
    /// Where a line's fields are read and made, under the lock.
    scratch: []u8,
    fields_buf: []u8,
    // For the helper's own counters and the tests.
    connects: u64 = 0,
    replies: u64 = 0,

    pub fn create(gpa: std.mem.Allocator, data: []const u8, computer: u64, opts: Options) error{ OutOfMemory, NameTooLong, NoWake, EntropyFailed }!*Link {
        const l = try gpa.create(Link);
        errdefer gpa.destroy(l);
        var id: [8]u8 = undefined;
        sys.randomBytes(&id) catch return error.EntropyFailed;
        l.* = .{
            .gpa = gpa,
            .computer = computer,
            .process = std.mem.readInt(u64, &id, .little) | 1,
            .opts = opts,
            .streams = undefined,
            .wake = undefined,
            .out = .{ .buf = &.{} },
            .scratch = &.{},
            .fields_buf = &.{},
        };
        const p = sys.pathZ(&l.path_buf, "{s}/run/record.sock", .{data}) catch return error.NameTooLong;
        if (p.len > socket.path_len_max) return error.NameTooLong;
        l.path_len = p.len;
        var made: usize = 0;
        errdefer for (l.streams[0..made]) |*s| s.deinit(gpa);
        for (&l.streams, 0..) |*s, i| {
            const scale: usize = switch (streamAt(i)) {
                .boundary => opts.boundary_scale,
                .disk_tap, .kernel_ring => 1,
            };
            s.* = try Numbered.init(gpa, scale * opts.bytes_max, scale * opts.entries_max);
            made += 1;
        }
        l.out = .{ .buf = try gpa.alloc(u8, 4 * frame_max) };
        errdefer gpa.free(l.out.buf);
        l.scratch = try gpa.alloc(u8, 8 * line_max);
        errdefer gpa.free(l.scratch);
        l.fields_buf = try gpa.alloc(u8, line_max);
        errdefer gpa.free(l.fields_buf);
        l.wake = sys.Wake.init() catch return error.NoWake;
        return l;
    }

    pub fn path(l: *const Link) [:0]const u8 {
        return l.path_buf[0..l.path_len :0];
    }

    pub fn start(l: *Link) error{ThreadFailed}!void {
        l.thread = std.Thread.spawn(.{}, loop, .{l}) catch return error.ThreadFailed;
    }

    /// Ends every count with its final number, once the recorder took the lines before it or
    /// the wait ran out, closes the link and frees it.
    pub fn destroy(l: *Link) void {
        l.stopping.store(true, .release);
        l.wake.signal();
        if (l.thread) |t| t.join();
        l.thread = null;
        l.disconnect();
        for (&l.streams) |*s| s.deinit(l.gpa);
        std.crypto.secureZero(u8, l.scratch);
        std.crypto.secureZero(u8, l.fields_buf);
        std.crypto.secureZero(u8, l.out.buf);
        l.gpa.free(l.scratch);
        l.gpa.free(l.fields_buf);
        l.gpa.free(l.out.buf);
        l.wake.deinit();
        l.gpa.destroy(l);
    }

    /// One line of source `s`, whatever the recorder's state: kept, or dropped with its number.
    pub fn put(l: *Link, s: Stream, kind: []const u8, fields: []const u8) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.streams[indexOf(s)].put(kind, fields);
        }
        l.wake.signal();
    }

    /// `k` lines of source `s` lost before the helper could give them.
    pub fn skip(l: *Link, s: Stream, k: u64) void {
        if (k == 0) return;
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.streams[indexOf(s)].skip(k);
        }
        l.wake.signal();
    }

    /// A copy of what source `s` holds now, for counters and tests.
    pub fn snapshot(l: *Link, s: Stream) Numbered {
        l.mutex.lock();
        defer l.mutex.unlock();
        return l.streams[indexOf(s)];
    }

    // --- The sources.

    /// What `boundary.record.Record` calls with each line, under its lock: it never waits.
    pub fn boundaryHook(l: *Link) LineHook {
        return .{ .ctx = l, .line_fn = onBoundaryLine };
    }

    fn onBoundaryLine(ctx: *anyopaque, text: []const u8) void {
        const l: *Link = @ptrCast(@alignCast(ctx));
        l.mutex.lock();
        const kept = l.boundaryLocked(text);
        l.mutex.unlock();
        if (kept) l.wake.signal();
    }

    fn boundaryLocked(l: *Link, text: []const u8) bool {
        const s = &l.streams[indexOf(.boundary)];
        var kind_buf: [64]u8 = undefined;
        const m = boundaryLine(l.scratch, l.fields_buf, &kind_buf, text) orelse {
            s.skip(1);
            return true;
        };
        s.putAs(m.kind, m.fields, boundaryClass(m.kind));
        return true;
    }

    /// One event of the journal's observer; `obs` names a fact's paths.
    pub fn diskEvent(l: *Link, ev: observer.Event, obs: ?*const observer.Observer) void {
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            const s = &l.streams[indexOf(.disk_tap)];
            switch (ev) {
                .fact => |f| {
                    const fields = fileChange(l.fields_buf, f.commit, &f.fact, f.checksum_unchecked, obs) orelse {
                        s.skip(1);
                        return;
                    };
                    s.put("file_change", fields);
                },
                .gap => |g| {
                    const fields = diskGap(l.fields_buf, g) orelse {
                        s.skip(1);
                        return;
                    };
                    s.putAs("disk_gap", fields, .kept);
                },
                // A commit applied changes no line of its own.
                .commit => return,
            }
        }
        l.wake.signal();
    }

    /// What reads each record of the report rings before the matcher hears it.
    pub fn kernelTap(l: *Link) ring_drain.Sink {
        return .{ .ctx = l, .record = onKernelRecord };
    }

    fn onKernelRecord(ctx: *anyopaque, r: *const ring_drain.Record) void {
        const l: *Link = @ptrCast(@alignCast(ctx));
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            const s = &l.streams[indexOf(.kernel_ring)];
            // The records the kernel dropped, or the reader passed over, just before this one.
            s.skip(@as(u64, r.gap_before) + @intFromBool(r.gap_more) + r.passed_over_before);
            // A record reserved before a restore or a fork belongs to the count before it.
            if (r.stale) return;
            const m = kernelLine(l.fields_buf, r) orelse return;
            // A process's life keeps room a flood of file and network reports cannot take.
            const class: Numbered.Class = switch (r.ring) {
                .proc => .kept,
                .file => .ordinary,
            };
            s.putAs(m.kind, m.fields, class);
        }
        l.wake.signal();
    }

    // --- The link's thread.

    /// The awake time; the last one read when the clock cannot be read.
    fn now(l: *Link) u64 {
        if (sys.tryAwakeNs()) |t| {
            l.last_ns = t;
        } else |err| switch (err) {
            error.ClockFailed => {},
        }
        return l.last_ns;
    }

    fn loop(l: *Link) void {
        while (!l.stopping.load(.acquire)) {
            const t = l.now();
            if (l.fd < 0 and t >= l.next_try_ns) l.connect(t);
            l.pump(t, false);
            l.wait(l.waitMs(t));
        }
        l.finish();
    }

    /// The time to wait: until a heartbeat is due, the next try of the recorder, or a second.
    fn waitMs(l: *Link, t: u64) i32 {
        var ms: u64 = 1000;
        if (l.fd < 0) ms = @min(ms, (l.next_try_ns -| t) / std.time.ns_per_ms + 1);
        return @intCast(ms);
    }

    fn wait(l: *Link, ms: i32) void {
        var fds = [_]socket.PollFd{
            .{ .fd = l.wake.read_fd, .events = socket.poll_in, .revents = 0 },
            .{ .fd = l.fd, .events = socket.poll_in, .revents = 0 },
        };
        const n: usize = if (l.fd >= 0) 2 else 1;
        if (l.fd >= 0 and l.out.len > l.out.pos) fds[1].events |= socket.poll_out;
        _ = socket.pollMany(fds[0..n], ms) catch |err| switch (err) {
            error.PollFailed => sys.sleepMs(10),
        };
        if (fds[0].revents != 0) l.wake.drain();
        if (n == 2 and fds[1].revents != 0) l.readReplies();
    }

    fn connect(l: *Link, t: u64) void {
        l.next_try_ns = t + @as(u64, l.opts.retry_ms) * std.time.ns_per_ms;
        const fd = socket.connect(l.path()) catch |err| switch (err) {
            // No recorder there yet: tried again later.
            error.EngineUnreachable, error.SocketPathTooLong => return,
        };
        // The recorder is the engine of this user, as the kernel knows it.
        if (!socket.peerIs(fd, sys.geteuid())) {
            sys.close(fd);
            return;
        }
        socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => {
                sys.close(fd);
                return;
            },
        };
        l.fd = fd;
        l.connects += 1;
        l.out.len = 0;
        l.out.pos = 0;
        l.in_len = 0;
        l.mutex.lock();
        defer l.mutex.unlock();
        for (&l.streams) |*s| {
            s.welcomed = false;
            s.hello_owed = !s.ended;
        }
    }

    fn disconnect(l: *Link) void {
        if (l.fd >= 0) sys.close(l.fd);
        l.fd = -1;
        l.out.len = 0;
        l.out.pos = 0;
        l.in_len = 0;
        l.mutex.lock();
        defer l.mutex.unlock();
        for (&l.streams) |*s| s.welcomed = false;
    }

    /// Puts into the link what each source owes, and sends what the socket takes now.
    /// `ending`: each source welcomed with nothing left to send ends its count.
    fn pump(l: *Link, t: u64, ending: bool) void {
        if (l.fd < 0) return;
        {
            l.mutex.lock();
            defer l.mutex.unlock();
            l.out.compact();
            for (&l.streams, 0..) |*s, i| l.fill(s, streamAt(i), t, ending);
        }
        while (l.out.pos < l.out.len) {
            const n = socket.sendSome(l.fd, l.out.buf[l.out.pos..l.out.len]) catch |err| switch (err) {
                error.SendFailed => {
                    l.lost();
                    return;
                },
            };
            if (n == 0) return;
            l.out.pos += n;
        }
    }

    fn fill(l: *Link, s: *Numbered, which: Stream, t: u64, ending: bool) void {
        if (s.ended) return;
        // A source that never had a count and has no line has nothing to end.
        if (ending and s.count == null and s.next_n == 1) return;
        if (s.hello_owed) {
            if (l.out.room() < envelope_size + 21) return;
            l.out.envelope(l.computer, which, 21);
            l.out.int(u8, 1);
            l.out.int(u64, l.process);
            l.out.int(u32, source_version);
            l.out.int(u64, s.count orelse 0);
            s.hello_owed = false;
            s.last_frame_ns = t;
            return;
        }
        if (!s.welcomed) return;
        const count = s.count orelse return;
        if (s.firstUnsent()) |first| {
            var i = first;
            while (i < s.len) : (i += 1) {
                const e = s.at(i);
                const b = s.body(e);
                const frame_len = 1 + 8 + 8 + b.len;
                if (l.out.room() < envelope_size + frame_len) return;
                l.out.envelope(l.computer, which, frame_len);
                l.out.int(u8, 2);
                l.out.int(u64, count);
                l.out.int(u64, e.n);
                l.out.bytes(b);
                s.sent = e.n;
                s.last_frame_ns = t;
            }
        }
        // Every line kept is sent: the numbers after the last one sent were dropped, and the
        // last number tells the recorder so.
        const last = s.next_n - 1;
        if (ending) {
            if (s.end_sent or l.out.room() < envelope_size + 17) return;
            l.out.envelope(l.computer, which, 17);
            l.out.int(u8, 4);
            l.out.int(u64, count);
            l.out.int(u64, last);
            s.sent = last;
            s.end_sent = true;
            s.last_frame_ns = t;
            return;
        }
        const due = t -| s.last_frame_ns >= @as(u64, l.opts.heartbeat_ms) * std.time.ns_per_ms;
        if ((last > s.sent or due) and l.out.room() >= envelope_size + 17) {
            l.out.envelope(l.computer, which, 17);
            l.out.int(u8, 3);
            l.out.int(u64, count);
            l.out.int(u64, last);
            s.sent = last;
            s.last_frame_ns = t;
        }
    }

    fn readReplies(l: *Link) void {
        while (l.fd >= 0) {
            const got = socket.recvSome(l.fd, l.in_buf[l.in_len..]) catch |err| switch (err) {
                error.RecvFailed => return l.lost(),
            };
            const n = got orelse return;
            if (n == 0) return l.lost();
            l.in_len += n;
            if (l.in_len < reply_size) continue;
            l.in_len = 0;
            const r = decodeReply(&l.in_buf, l.computer) orelse return l.lost();
            l.replies += 1;
            l.mutex.lock();
            defer l.mutex.unlock();
            l.streams[indexOf(r.stream)].answer(r, l.process);
        }
    }

    /// The recorder went away: tried again after `retry_ms`.
    fn lost(l: *Link) void {
        l.disconnect();
        l.next_try_ns = l.now() + @as(u64, l.opts.retry_ms) * std.time.ns_per_ms;
    }

    /// The stop: every count the recorder welcomed ends with its final number, once its lines
    /// are sent, and its end is waited for until `end_wait_ms` runs out.
    fn finish(l: *Link) void {
        const until = l.now() + @as(u64, l.opts.end_wait_ms) * std.time.ns_per_ms;
        while (true) {
            const t = l.now();
            if (t >= until) return;
            if (l.fd < 0) {
                // Nothing to end on a link that never was, or a recorder gone: the recorder ends
                // those counts with a gap of unknown size, as a source that died.
                if (l.connects == 0) return;
                l.connect(t);
                if (l.fd < 0) return;
            }
            l.pump(t, true);
            if (l.allEnded()) return;
            l.wait(@intCast(@max(1, (until -| t) / std.time.ns_per_ms)));
        }
    }

    fn allEnded(l: *Link) bool {
        l.mutex.lock();
        defer l.mutex.unlock();
        for (&l.streams) |*s| {
            // A source that never had a count and has no line has nothing to end.
            if (s.count == null and s.next_n == 1) continue;
            if (!s.ended) return false;
        }
        return true;
    }
};

/// What `boundary.record.Record` calls with each line it writes.
pub const LineHook = @import("boundary").record.LineHook;

// ---------------------------------------------------------------------------------------------
// Lines of the boundary
// ---------------------------------------------------------------------------------------------

pub const Mapped = struct { kind: []const u8, fields: []const u8 };

/// The boundary's lines that keep room of their own: its decisions on connections and the model
/// traffic it read.
fn boundaryClass(kind: []const u8) Numbered.Class {
    for ([_][]const u8{ "host_reached", "model_call", "tool_call" }) |k| {
        if (std.mem.eql(u8, k, kind)) return .kept;
    }
    return .ordinary;
}

/// The fields every line of the record carries, which a source's line never names, and the
/// boundary's own time and computer, which the record's line carries in its own way.
const dropped_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind", "count", "t" };

fn droppedField(name: []const u8) bool {
    for (dropped_fields) |d| if (std.mem.eql(u8, d, name)) return true;
    return false;
}

/// The boundary's line `text`, one JSON object as `boundary.record.Record` writes it, as a line
/// of the record: its kind, in `kind_buf`, and its fields, in `out`. Null when it does not read.
///
/// - `connection` is `host_reached`, its `way` as the boundary gives it (`passed`, `ended` once
///   both encrypted sides are ended at the boundary, `refused`), its bytes `bytes_out` and
///   `bytes_in`; a refused one is `denied`;
/// - `closed` is `host_reached` with `way` `closed`, the bytes the connection moved in all;
/// - `model` is `tool_call` for a fact about a tool (`tool_use`, `tool_input`, `tool_result`),
///   `model_call` otherwise;
/// - any other kind keeps its name, `-` written `_`.
pub fn boundaryLine(scratch: []u8, out: []u8, kind_buf: *[64]u8, text: []const u8) ?Mapped {
    var fba: std.heap.FixedBufferAllocator = .init(scratch);
    const v = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), std.mem.trimEnd(u8, text, "\n"), .{}) catch return null;
    const o = switch (v) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return null,
    };
    const raw_kind = switch (o.get("kind") orelse return null) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => return null,
    };
    const way = strOf(o.get("way"));
    var kind: []const u8 = undefined;
    var set_way: ?[]const u8 = null;
    var denied = false;
    if (std.mem.eql(u8, raw_kind, "connection")) {
        kind = "host_reached";
        if (way) |w| denied = std.mem.eql(u8, w, "refused");
    } else if (std.mem.eql(u8, raw_kind, "closed")) {
        kind = "host_reached";
        set_way = "closed";
    } else if (std.mem.eql(u8, raw_kind, "model")) {
        const fact = strOf(o.get("fact")) orelse "";
        const tool = std.mem.startsWith(u8, fact, "tool_use") or std.mem.startsWith(u8, fact, "tool_input") or std.mem.startsWith(u8, fact, "tool_result");
        kind = if (tool) "tool_call" else "model_call";
    } else {
        if (raw_kind.len == 0 or raw_kind.len > kind_buf.len) return null;
        for (raw_kind, 0..) |ch, i| kind_buf[i] = if (ch == '-') '_' else ch;
        kind = kind_buf[0..raw_kind.len];
    }
    if (!kindReads(kind)) return null;
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeBoundaryFields(&jw, &o, set_way, denied) catch return null;
    return .{ .kind = kind, .fields = w.buffered() };
}

fn writeBoundaryFields(jw: *std.json.Stringify, o: *const std.json.ObjectMap, set_way: ?[]const u8, denied: bool) std.Io.Writer.Error!void {
    try jw.beginObject();
    var it = o.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (droppedField(name)) continue;
        if (std.mem.eql(u8, name, "way") and set_way != null) continue;
        const out_name = if (std.mem.eql(u8, name, "sent")) "bytes_out" else if (std.mem.eql(u8, name, "received")) "bytes_in" else name;
        try jw.objectField(out_name);
        try jw.write(kv.value_ptr.*);
    }
    if (set_way) |sw| {
        try jw.objectField("way");
        try jw.write(sw);
    }
    if (denied) {
        try jw.objectField("denied");
        try jw.write(true);
    }
    try jw.endObject();
}

fn strOf(v: ?std.json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => null,
    };
}

/// Whether the recorder takes `kind` from a source: lower-case letters, digits and `_`, a letter
/// first, and none of the kinds it writes itself.
pub fn kindReads(kind: []const u8) bool {
    if (kind.len == 0 or kind.len > 64) return false;
    if (!std.ascii.isLower(kind[0])) return false;
    for (kind) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    for ([_][]const u8{ "mark", "gap", "silence" }) |k| if (std.mem.eql(u8, k, kind)) return false;
    return true;
}

// ---------------------------------------------------------------------------------------------
// Lines of the disk tap
// ---------------------------------------------------------------------------------------------

/// A path of the computer's disk, as the observer names it, in `buf`: the entry's directory and
/// name when the fact names one, else the inode's own path.
fn entryPath(buf: *[observer.path_max]u8, out: []u8, obs: ?*const observer.Observer, entry: ?types.Entry, ino: ?u64) ?[]const u8 {
    const o = obs orelse return null;
    if (entry) |e| {
        const name = e.name.slice();
        const dir_ino = std.math.cast(u32, e.parent) orelse return null;
        const dir = o.path(dir_ino, buf);
        const sep: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
        return std.fmt.bufPrint(out, "{s}{s}{s}", .{ dir, sep, name }) catch null;
    }
    const i = std.math.cast(u32, ino orelse return null) orelse return null;
    const p = o.path(i, buf);
    if (p.len > out.len) return null;
    @memcpy(out[0..p.len], p);
    return out[0..p.len];
}

/// The fields of a `file_change` line for `fact` of commit `commit`, in `out`.
pub fn fileChange(out: []u8, commit: types.Tid, fact: *const types.FileFact, checksum_unchecked: bool, obs: ?*const observer.Observer) ?[]const u8 {
    var path_buf: [observer.path_max]u8 = undefined;
    var path_out: [observer.path_max + 256]u8 = undefined;
    var old_buf: [observer.path_max]u8 = undefined;
    var old_out: [observer.path_max + 256]u8 = undefined;
    const ino: ?u64 = if (fact.file) |f| f.ino else null;
    const new_path = entryPath(&path_buf, &path_out, obs, fact.entry, ino);
    const old_path = if (fact.old) |old| entryPath(&old_buf, &old_out, obs, old, null) else null;
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeFileChange(&jw, commit, fact, checksum_unchecked, new_path, old_path) catch return null;
    return w.buffered();
}

fn writeFileChange(jw: *std.json.Stringify, commit: types.Tid, fact: *const types.FileFact, checksum_unchecked: bool, path: ?[]const u8, old_path: ?[]const u8) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("op");
    try jw.write(@tagName(fact.op));
    if (path) |p| {
        try jw.objectField("path");
        try jw.write(p);
    } else if (fact.file) |f| {
        // A file the observer cannot name: its inode stands for its path.
        var b: [32]u8 = undefined;
        try jw.objectField("path");
        try jw.write(std.fmt.bufPrint(&b, "<inode {d}>", .{f.ino}) catch "<inode>");
    }
    if (old_path) |p| {
        try jw.objectField("old_path");
        try jw.write(p);
    }
    if (fact.file) |f| {
        try jw.objectField("ino");
        try jw.write(f.ino);
        try jw.objectField("gen");
        try jw.write(f.gen);
    }
    try jw.objectField("commit");
    try jw.write(commit);
    try jw.objectField("size");
    try jw.write(fact.size);
    try jw.objectField("mode");
    try jw.write(fact.mode);
    try jw.objectField("metadata");
    try jw.write(fact.metadata);
    try jw.objectField("checksum_unchecked");
    try jw.write(checksum_unchecked);
    try jw.endObject();
}

/// The fields of a `disk_gap` line: what the disk tap could not see.
pub fn diskGap(out: []u8, g: observer.Gap) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeDiskGap(&jw, g) catch return null;
    return w.buffered();
}

fn writeDiskGap(jw: *std.json.Stringify, g: observer.Gap) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("reason");
    try jw.write(@tagName(g.reason));
    try jw.objectField("block");
    try jw.write(g.block);
    try jw.objectField("commit");
    try jw.write(g.commit);
    try jw.objectField("ino");
    try jw.write(g.ino);
    try jw.endObject();
}

// ---------------------------------------------------------------------------------------------
// Lines of Silo's kernel
// ---------------------------------------------------------------------------------------------

/// A record of the report rings as a line: `process` for a process's life and a touch of one
/// process by another, `file` for what a process did to a file, `connection` for what it sent
/// on the network. Null for a record that says none of these (a cgroup, a raw socket, a piece).
pub fn kernelLine(out: []u8, r: *const ring_drain.Record) ?Mapped {
    const kind: []const u8 = switch (r.kind) {
        .fork, .exec, .exit, .ptrace, .memwrite => "process",
        .create, .link, .unlink, .rename, .rename_over, .tmpfile, .setattr, .write, .mmap_write, .mmap_shared, .sync, .blkwrite => "file",
        .connect, .tcp_syn, .udp_send, .egress => "connection",
        .cgroup, .rawsock, .piece => return null,
        _ => return null,
    };
    var w: std.Io.Writer = .fixed(out);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeKernel(&jw, kind, r) catch return null;
    return .{ .kind = kind, .fields = w.buffered() };
}

fn writeKernel(jw: *std.json.Stringify, kind: []const u8, r: *const ring_drain.Record) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("op");
    try jw.write(@tagName(r.kind));
    try jw.objectField("pid");
    try jw.write(r.pid);
    try jw.objectField("pser");
    try jw.write(r.pser);
    try jw.objectField("thread");
    try jw.write(r.flags & ring_drain.f_thread != 0);
    if (std.mem.eql(u8, kind, "process")) {
        switch (r.kind) {
            // The kernel writes the parent's serial in `tid` and the child's in `pser`.
            .fork => {
                try jw.objectField("parent");
                try jw.write(r.tid);
            },
            .exec => {
                try jw.objectField("argv");
                try jw.beginArray();
                var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.text, "\x00"), 0);
                while (parts.next()) |a| try jw.write(a);
                try jw.endArray();
            },
            .ptrace, .memwrite => {
                try jw.objectField("target");
                try jw.write(r.tid);
            },
            else => {},
        }
    } else if (std.mem.eql(u8, kind, "file")) {
        try jw.objectField("dev");
        try jw.write(r.dev);
        try jw.objectField("ino");
        try jw.write(r.ino);
        try jw.objectField("gen");
        try jw.write(r.gen);
        try jw.objectField("sync_tid");
        try jw.write(r.tid);
        try jw.objectField("aux");
        try jw.write(r.aux);
        if (r.text.len > 0) {
            try jw.objectField("name");
            try jw.write(r.text);
        }
    } else {
        var b: [64]u8 = undefined;
        const v6 = r.flags & ring_drain.f_v6 != 0;
        switch (r.kind) {
            .connect => {
                const dst = if (v6) ring_matcher.v6Of(r.ino, r.aux) else ring_matcher.v4Of(@truncate(r.ino));
                try jw.objectField("dst");
                try jw.write(ipText(&b, dst));
                try jw.objectField("dport");
                try jw.write(r.aux32 & 0xffff);
            },
            else => {
                try jw.objectField("sport");
                try jw.write(r.gen & 0xffff);
                try jw.objectField("dport");
                try jw.write(r.gen >> 16);
                if (v6) {
                    try jw.objectField("dst");
                    try jw.write(ipText(&b, ring_matcher.v6Of(r.ino, r.aux)));
                } else {
                    try jw.objectField("src");
                    try jw.write(ipText(&b, ring_matcher.v4Of(@truncate(r.ino))));
                    var b2: [64]u8 = undefined;
                    try jw.objectField("dst");
                    try jw.write(ipText(&b2, ring_matcher.v4Of(@truncate(r.ino >> 32))));
                }
            },
        }
    }
    try jw.endObject();
}

/// An address as text: dotted for an IPv4 one mapped into IPv6, else its 16 bytes in hex.
fn ipText(buf: *[64]u8, a: u128) []const u8 {
    if (a >> 32 == 0xffff) {
        const v: u32 = @truncate(a);
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ v >> 24, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff }) catch "";
    }
    return std.fmt.bufPrint(buf, "{x:0>32}", .{a}) catch "";
}

// ---------------------------------------------------------------------------------------------
// Opinions
// ---------------------------------------------------------------------------------------------

/// The matcher's opinions of the facts, appended to `{computer}/opinions.jsonl` as it decides
/// them, one line each, written once (`opinion-stored-apart`). Each names the fact by its index
/// in this helper's matcher and the matcher's own number of its line, and this helper process.
pub const Opinions = struct {
    fd: Fd,
    process: u64,
    written: u32 = 0,

    pub fn open(dir: []const u8, process: u64) error{ NameTooLong, OpenFailed }!Opinions {
        var buf: sys.PathBuf = undefined;
        const p = sys.pathZ(&buf, "{s}/opinions.jsonl", .{dir}) catch return error.NameTooLong;
        const fd = c.open(p.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        return .{ .fd = fd, .process = process };
    }

    pub fn close(o: *Opinions) void {
        if (o.fd >= 0) sys.close(o.fd);
        o.fd = -1;
    }

    /// Appends every opinion `m` decided since the last call.
    pub fn catchUp(o: *Opinions, m: *const matcher_mod.Matcher) void {
        while (o.written < m.opinions.decided_facts) {
            const i = o.written;
            const opinion = m.opinions.ofFact(i) orelse return;
            const line: u64 = if (i < m.fact_len) m.facts[i].line else 0;
            var buf: [512]u8 = undefined;
            const text = opinionLine(&buf, o.process, i, line, opinion) orelse return;
            if (!writeAll(o.fd, text)) return;
            o.written += 1;
        }
    }
};

pub fn opinionLine(buf: []u8, process: u64, index: u32, line: u64, opinion: types.FactOpinion) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var jw: std.json.Stringify = .{ .writer = &w };
    writeOpinion(&jw, process, index, line, opinion) catch return null;
    w.writeByte('\n') catch return null;
    return w.buffered();
}

fn writeOpinion(jw: *std.json.Stringify, process: u64, index: u32, line: u64, opinion: types.FactOpinion) std.Io.Writer.Error!void {
    try jw.beginObject();
    try jw.objectField("classifier");
    try jw.write("matcher");
    try jw.objectField("version");
    try jw.write(1);
    try jw.objectField("process");
    try jw.write(process);
    try jw.objectField("fact_index");
    try jw.write(index);
    try jw.objectField("fact_line");
    try jw.write(line);
    try jw.objectField("opinion");
    switch (opinion) {
        .matched => |run| {
            try jw.beginObject();
            try jw.objectField("matched");
            try jw.write(run);
            try jw.endObject();
        },
        .unattributed => |why| {
            try jw.beginObject();
            try jw.objectField("unattributed");
            try jw.write(@tagName(why));
            try jw.endObject();
        },
        .unverified_touched => try jw.write("unverified_touched"),
    }
    try jw.endObject();
}

fn writeAll(fd: Fd, bytes: []const u8) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (rc <= 0) return false;
        done += @intCast(rc);
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn mapped(text: []const u8, out: []u8, kind_buf: *[64]u8) !Mapped {
    var scratch: [16 * 1024]u8 = undefined;
    return boundaryLine(&scratch, out, kind_buf, text) orelse error.TestUnexpectedResult;
}

test "the boundary's lines read as the record's kinds, with no field every line carries" {
    var out: [1024]u8 = undefined;
    var kb: [64]u8 = undefined;
    var m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"connection\",\"id\":1,\"host\":\"pypi.org\",\"address\":\"1.2.3.4:443\",\"way\":\"passed\",\"ech\":false,\"sent\":10,\"received\":20}\n", &out, &kb);
    try testing.expectEqualStrings("host_reached", m.kind);
    try testing.expectEqualStrings("{\"id\":1,\"host\":\"pypi.org\",\"address\":\"1.2.3.4:443\",\"way\":\"passed\",\"ech\":false,\"bytes_out\":10,\"bytes_in\":20}", m.fields);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"connection\",\"id\":2,\"host\":\"evil.example\",\"way\":\"refused\",\"why\":\"not-allowed\"}", &out, &kb);
    try testing.expectEqualStrings("host_reached", m.kind);
    try testing.expectEqualStrings("{\"id\":2,\"host\":\"evil.example\",\"way\":\"refused\",\"why\":\"not-allowed\",\"denied\":true}", m.fields);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"closed\",\"id\":1,\"host\":\"pypi.org\",\"requests\":3,\"sent\":10,\"received\":20}", &out, &kb);
    try testing.expectEqualStrings("host_reached", m.kind);
    try testing.expectEqualStrings("{\"id\":1,\"host\":\"pypi.org\",\"requests\":3,\"bytes_out\":10,\"bytes_in\":20,\"way\":\"closed\"}", m.fields);
    for ([_][]const u8{ "tool_use Bash", "tool_input {}", "tool_result ok" }) |fact| {
        var tb: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&tb, "{{\"t\":5,\"computer\":\"00aa\",\"kind\":\"model\",\"id\":1,\"request\":2,\"side\":\"reply\",\"fact\":\"{s}\"}}", .{fact});
        try testing.expectEqualStrings("tool_call", (try mapped(text, &out, &kb)).kind);
    }
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"model\",\"id\":1,\"request\":2,\"side\":\"request\",\"fact\":\"model x\"}", &out, &kb);
    try testing.expectEqualStrings("model_call", m.kind);
    try testing.expectEqualStrings("{\"id\":1,\"request\":2,\"side\":\"request\",\"fact\":\"model x\"}", m.fields);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"first-seen-host\",\"host\":\"a.example\"}", &out, &kb);
    try testing.expectEqualStrings("first_seen_host", m.kind);
    m = try mapped("{\"t\":5,\"computer\":\"00aa\",\"kind\":\"handshake-failed\",\"id\":1,\"count\":3,\"seq\":4}", &out, &kb);
    try testing.expectEqualStrings("handshake_failed", m.kind);
    try testing.expectEqualStrings("{\"id\":1}", m.fields);
    // What the recorder never takes from a source: no line.
    var scratch: [4096]u8 = undefined;
    for ([_][]const u8{ "{\"kind\":\"gap\"}", "{\"kind\":\"mark\"}", "{\"kind\":\"Bad\"}", "{\"kind\":3}", "{}", "[1]", "not json" }) |bad| {
        try testing.expect(boundaryLine(&scratch, &out, &kb, bad) == null);
    }
}

test "a line that finds no room keeps its number, and a count lost numbers what is kept again from 1" {
    var n = try Numbered.init(testing.allocator, 64, 3);
    defer n.deinit(testing.allocator);
    n.put("a", "{\"x\":1}");
    n.put("b", "{\"x\":2}");
    // Past the bytes kept: dropped, its number taken.
    const ys: [64]u8 = @splat('y');
    n.put("c", "{\"long\":\"" ++ ys ++ "\"}");
    n.put("d", "{}");
    n.put("e", "{}");
    try testing.expectEqual(@as(u64, 6), n.next_n);
    try testing.expectEqual(@as(usize, 3), n.len);
    try testing.expectEqual(@as(u64, 2), n.dropped);
    try testing.expectEqual(@as(u64, 4), n.at(2).n);
    try testing.expectEqualStrings("\x01b{\"x\":2}", n.body(n.at(1)));
    // Welcomed in count 9: everything is sent from 1.
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 9, .last_held = 0, .process = 5 } } }, 5);
    try testing.expect(n.welcomed);
    try testing.expectEqual(@as(?usize, 0), n.firstUnsent());
    // Another process's welcome changes nothing.
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 10, .last_held = 0, .process = 6 } } }, 5);
    try testing.expectEqual(@as(?u64, 9), n.count);
    // Up to 2 acknowledged: forgotten, and the bytes they took free again.
    n.answer(.{ .stream = .boundary, .what = .{ .ack = .{ .count = 9, .last = 2 } } }, 5);
    try testing.expectEqual(@as(usize, 1), n.len);
    try testing.expectEqual(@as(u64, 4), n.at(0).n);
    n.put("f", "{\"x\":3}");
    try testing.expectEqual(@as(usize, 2), n.len);
    // The count is gone: what is kept is numbered from 1 after the last acknowledged, the hole
    // left by `e`'s drop kept.
    n.answer(.{ .stream = .boundary, .what = .{ .stale = .{ .count = 9 } } }, 5);
    try testing.expect(n.hello_owed and !n.welcomed and n.count == null);
    try testing.expectEqual(@as(u64, 2), n.at(0).n);
    try testing.expectEqual(@as(u64, 4), n.at(1).n);
    try testing.expectEqual(@as(u64, 5), n.next_n);
    // Taken up again in the same count: what the recorder holds is not sent again.
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 11, .last_held = 0, .process = 5 } } }, 5);
    n.answer(.{ .stream = .boundary, .what = .{ .ack = .{ .count = 11, .last = 2 } } }, 5);
    n.welcomed = false;
    n.answer(.{ .stream = .boundary, .what = .{ .welcome = .{ .count = 11, .last_held = 3, .process = 5 } } }, 5);
    try testing.expectEqual(@as(u64, 3), n.sent);
    try testing.expectEqual(@as(?usize, 0), n.firstUnsent());
    try testing.expectEqual(@as(u64, 4), n.at(0).n);
    // Lines the source could not give.
    n.skip(3);
    try testing.expectEqual(@as(u64, 8), n.next_n);
}

test "an answer is read only for its computer and a source of the helper" {
    var b: [reply_size]u8 = undefined;
    std.mem.writeInt(u32, b[0..4], reply_body_size, .little);
    std.mem.writeInt(u64, b[4..12], 77, .little);
    b[12] = 1;
    b[13] = 0;
    b[14] = 1;
    std.mem.writeInt(u64, b[15..23], 4, .little);
    std.mem.writeInt(u64, b[23..31], 9, .little);
    std.mem.writeInt(u64, b[31..39], 5, .little);
    const r = decodeReply(&b, 77) orelse return error.TestUnexpectedResult;
    switch (r.stream) {
        .kernel_ring => {},
        .boundary, .disk_tap => return error.TestUnexpectedResult,
    }
    switch (r.what) {
        .welcome => |w| {
            try testing.expectEqual(@as(u64, 4), w.count);
            try testing.expectEqual(@as(u64, 9), w.last_held);
            try testing.expectEqual(@as(u64, 5), w.process);
        },
        .ack, .ended, .stale => return error.TestUnexpectedResult,
    }
    try testing.expect(decodeReply(&b, 78) == null);
    b[13] = 1;
    try testing.expect(decodeReply(&b, 77) == null);
    b[13] = 0;
    b[14] = 9;
    try testing.expect(decodeReply(&b, 77) == null);
}

test "the kernel's records read as process, file and connection reports" {
    var out: [1024]u8 = undefined;
    var r: ring_drain.Record = .{ .ring = .proc, .seq = 0, .kind = .fork, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 0, .gen = 0, .tid = 11, .dev = 0, .aux32 = 0, .aux = 0, .text = "", .text_whole = true, .passed_over_before = 0 };
    var m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("process", m.kind);
    try testing.expectEqualStrings("{\"op\":\"fork\",\"pid\":9,\"pser\":12,\"thread\":false,\"parent\":11}", m.fields);
    r.kind = .create;
    r.ino = 33;
    r.text = "notes.txt";
    m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("file", m.kind);
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"ino\":33") != null);
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"name\":\"notes.txt\"") != null);
    r.kind = .connect;
    r.dev = 1;
    r.ino = 0x0100007f;
    r.aux32 = 443;
    r.text = "";
    m = kernelLine(&out, &r) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("connection", m.kind);
    try testing.expect(std.mem.indexOf(u8, m.fields, "\"dst\":\"127.0.0.1\",\"dport\":443") != null);
    r.kind = .cgroup;
    try testing.expect(kernelLine(&out, &r) == null);
}

test "a file fact names its path, or its inode, and a gap its reason" {
    var out: [1024]u8 = undefined;
    const fact: types.FileFact = .{ .op = .write, .file = .{ .dev = 1, .ino = 40, .gen = 2 }, .size = 512, .mode = 0o100644 };
    const fields = fileChange(&out, 9, &fact, true, null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("{\"op\":\"write\",\"path\":\"<inode 40>\",\"ino\":40,\"gen\":2,\"commit\":9,\"size\":512,\"mode\":33188,\"metadata\":false,\"checksum_unchecked\":true}", fields);
    const g = diskGap(&out, .{ .reason = .journal }) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("{\"reason\":\"journal\",\"block\":0,\"commit\":0,\"ino\":0}", g);
}

test "an opinion is one line naming the matcher, the fact and what it decided" {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":3,\"fact_line\":12,\"opinion\":{\"matched\":2}}\n",
        opinionLine(&buf, 7, 3, 12, .{ .matched = 2 }) orelse return error.TestUnexpectedResult,
    );
    try testing.expectEqualStrings(
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":0,\"fact_line\":1,\"opinion\":{\"unattributed\":\"no_report\"}}\n",
        opinionLine(&buf, 7, 0, 1, .{ .unattributed = .no_report }) orelse return error.TestUnexpectedResult,
    );
    try testing.expectEqualStrings(
        "{\"classifier\":\"matcher\",\"version\":1,\"process\":7,\"fact_index\":0,\"fact_line\":1,\"opinion\":\"unverified_touched\"}\n",
        opinionLine(&buf, 7, 0, 1, .unverified_touched) orelse return error.TestUnexpectedResult,
    );
}

test "a flood of ordinary lines leaves the room kept for the lines that must not be crowded out" {
    var n = try Numbered.init(testing.allocator, 1024, 8);
    defer n.deinit(testing.allocator);
    // Ordinary lines take three quarters of the entries, then are dropped with their numbers.
    for (0..10) |_| n.put("file", "{}");
    try testing.expectEqual(@as(usize, 6), n.len);
    try testing.expectEqual(@as(u64, 4), n.dropped);
    // A kept line still finds room, in order after them.
    n.putAs("process", "{\"op\":\"exec\"}", .kept);
    n.putAs("process", "{\"op\":\"exit\"}", .kept);
    try testing.expectEqual(@as(usize, 8), n.len);
    try testing.expectEqual(@as(u64, 12), n.at(7).n);
    try testing.expectEqualStrings("\x07process{\"op\":\"exit\"}", n.body(n.at(7)));
    // The bytes too: lines too large for the free part of the ring but its kept quarter.
    var b = try Numbered.init(testing.allocator, 500, 64);
    defer b.deinit(testing.allocator);
    const big: [90]u8 = @splat('a');
    const fields = "{\"x\":\"" ++ big ++ "\"}";
    for (0..4) |_| b.put("file", fields);
    try testing.expectEqual(@as(usize, 3), b.len);
    b.putAs("host_reached", fields, .kept);
    try testing.expectEqual(@as(usize, 4), b.len);
}

test "a flood of the kernel's file reports never crowds out a process's life, and the boundary's decisions keep their room" {
    const link = try Link.create(testing.allocator, "/nowhere-silo-test", 7, .{ .bytes_max = 64 * 1024, .entries_max = 64 });
    defer link.destroy();
    const tap = link.kernelTap();
    var r: ring_drain.Record = .{ .ring = .file, .seq = 0, .kind = .write, .flags = 0, .gap_before = 0, .gap_more = false, .generation = 0, .stale = false, .ts = 0, .pid = 9, .pser = 12, .ino = 5, .gen = 1, .tid = 3, .dev = 1, .aux32 = 0, .aux = 0, .text = "", .text_whole = true, .passed_over_before = 0 };
    for (0..500) |_| tap.record(tap.ctx, &r);
    r.ring = .proc;
    r.kind = .exit;
    tap.record(tap.ctx, &r);
    const k = link.snapshot(.kernel_ring);
    try testing.expectEqual(@as(u64, 501), k.next_n - 1);
    try testing.expectEqual(@as(u64, 501), k.at(k.len - 1).n);
    try testing.expect(std.mem.indexOf(u8, k.body(k.at(k.len - 1)), "\"op\":\"exit\"") != null);
    // The boundary: four times the room, and a decision after a flood of other lines is kept.
    const hook = link.boundaryHook();
    for (0..400) |_| hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"x\",\"kind\":\"lookup\",\"name\":\"a.example\",\"type\":1,\"answer\":\"allowed\"}");
    hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"x\",\"kind\":\"connection\",\"id\":1,\"host\":\"a.example\",\"way\":\"refused\",\"why\":\"not-allowed\"}");
    const bnd = link.snapshot(.boundary);
    try testing.expectEqual(@as(usize, 256), bnd.entries.len);
    try testing.expect(bnd.dropped > 0);
    try testing.expectEqual(@as(u64, 401), bnd.at(bnd.len - 1).n);
}

test "kept lines never waste room an ordinary line could take, and ordinary lines never take the kept quarter" {
    var n = try Numbered.init(testing.allocator, 1024, 8);
    defer n.deinit(testing.allocator);
    for (0..6) |_| n.putAs("process", "{}", .kept);
    // Two slots free: both taken by ordinary lines.
    n.put("file", "{}");
    n.put("file", "{}");
    try testing.expectEqual(@as(usize, 8), n.len);
    try testing.expectEqual(@as(u64, 0), n.dropped);
    try testing.expectEqual(@as(usize, 2), n.ordinary_len);
    // Acknowledged, the ordinary lines' room is theirs again; never past six of the eight.
    n.forget(8);
    try testing.expectEqual(@as(usize, 0), n.ordinary_len);
    try testing.expectEqual(@as(u64, 0), n.ordinary_bytes);
    for (0..8) |_| n.put("file", "{}");
    try testing.expectEqual(@as(usize, 6), n.len);
    try testing.expectEqual(@as(u64, 2), n.dropped);
    n.putAs("process", "{}", .kept);
    n.putAs("process", "{}", .kept);
    try testing.expectEqual(@as(usize, 8), n.len);
}

test "an ordinary line whose wrap would leave less than the kept quarter is dropped" {
    var n = try Numbered.init(testing.allocator, 100, 16);
    defer n.deinit(testing.allocator);
    const a41: [41]u8 = @splat('a');
    const b26: [26]u8 = @splat('b');
    const c36: [36]u8 = @splat('c');
    // Lines of 45 and 30 bytes: a kind of one byte, its length, and the fields.
    n.put("k", "{" ++ a41 ++ "}");
    n.put("k", "{" ++ b26 ++ "}");
    try testing.expectEqual(@as(usize, 2), n.len);
    try testing.expectEqual(@as(u64, 75), n.byte_hi);
    n.forget(1);
    // 40 bytes from 75 wrap: the 25 bytes at the end are skipped, and 5 would be left.
    n.put("k", "{" ++ c36 ++ "}");
    try testing.expectEqual(@as(usize, 1), n.len);
    try testing.expectEqual(@as(u64, 1), n.dropped);
    // The same line, kept, is taken.
    n.putAs("k", "{" ++ c36 ++ "}", .kept);
    try testing.expectEqual(@as(usize, 2), n.len);
}
