//! The recorder (`processes`): a module of the engine with a boundary of its own, that keeps each
//! scope's record (`record/engine/`, `record/c<id>/`) as append-only segments of JSON lines
//! chained by SHA-256. It writes only by appending, and on start cuts a frame that a stop left
//! half-written, never a committed line. `query`, `head` and `verify` only read: they never
//! change a byte of a segment. The root of the `recorder` module.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

pub const segment = @import("segment.zig");

const sys = io.sys;
const json = io.json;

pub const zero_hash: [32]u8 = @splat(0);
/// A segment is closed and the next one begun past this size.
pub const segment_size_max_default: u64 = 64 << 20;

pub const Is = enum { fact, report };

/// Where a line comes from.
pub const Source = union(enum) {
    /// An event of the engine, by its number.
    engine_event: u64,
    /// Something outside the engine, by name: a driver, a probe.
    outside: []const u8,
};

/// Rewrites a line before it is written, to take out what must never be written down.
pub const Redactor = struct {
    ctx: *const anyopaque,
    redact_fn: *const fn (ctx: *const anyopaque, gpa: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]u8,
};

pub const Head = struct {
    seq: u64,
    hash: [32]u8,
    segment: u32,
};

pub const OpenError = error{ Damaged, VersionUnsupported, WriteFailed, ReadFailed, OutOfMemory, NameTooLong };
pub const AppendError = error{ WriteFailed, OutOfMemory, LineTooLong };

/// The writer of one scope.
pub const Scope = struct {
    gpa: std.mem.Allocator,
    dir: sys.PathBuf,
    dir_len: usize,
    computer: u64,
    segment_size_max: u64,
    redactor: ?Redactor,
    /// The open segment, or -1 before the scope's first line.
    fd: sys.Fd = -1,
    segment: u32 = 0,
    size: u64 = 0,
    next_seq: u64 = 1,
    prev: [32]u8 = zero_hash,
    /// The last line written, for whoever needs to know where the record stopped.
    last_line: ?[]u8 = null,
    dirty: bool = false,

    pub fn dirZ(self: *const Scope) [:0]const u8 {
        return self.dir[0..self.dir_len :0];
    }

    /// Opens the scope at `dir`, making it if it is not there, and finds where its record stops.
    pub fn open(gpa: std.mem.Allocator, dir: []const u8, computer: u64, redactor: ?Redactor) OpenError!Scope {
        var scope: Scope = .{
            .gpa = gpa,
            .dir = undefined,
            .dir_len = 0,
            .computer = computer,
            .segment_size_max = segment_size_max_default,
            .redactor = redactor,
        };
        const dz = try sys.pathZ(&scope.dir, "{s}", .{dir});
        scope.dir_len = dz.len;
        try sys.mkdirPrivate(dz);
        errdefer scope.close();
        try scope.recover();
        return scope;
    }

    pub fn close(self: *Scope) void {
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
        if (self.last_line) |l| self.gpa.free(l);
        self.last_line = null;
    }

    fn recover(self: *Scope) OpenError!void {
        const segments = try listSegments(self.gpa, self.dirZ());
        defer self.gpa.free(segments);
        if (segments.len == 0) return;
        for (segments, 1..) |n, expected| {
            if (n != expected) return error.Damaged;
        }
        // Every segment but the last is closed; only the last can end in a torn frame.
        var last = segments[segments.len - 1];
        var name_buf: [32]u8 = undefined;
        var path_buf: sys.PathBuf = undefined;
        while (true) {
            const p = try sys.pathZ(&path_buf, "{s}/{s}", .{ self.dirZ(), segment.segmentName(&name_buf, last) });
            const bytes = sys.readFileAlloc(self.gpa, p, std.math.maxInt(u32)) catch |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.ReadFailed, error.TooLarge => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer self.gpa.free(bytes);
            if (bytes.len < segment.header_size) {
                // A segment begun and not finished: its header never made it to disk.
                if (last == 1) {
                    try sys.unlink(p);
                    return;
                }
                try sys.unlink(p);
                last -= 1;
                continue;
            }
            const header = segment.decodeHeader(bytes[0..segment.header_size]) catch |err| switch (err) {
                error.Damaged => return error.Damaged,
                error.VersionUnsupported => return error.VersionUnsupported,
            };
            if (header.segment != last or header.computer != self.computer) return error.Damaged;
            self.next_seq = header.first_seq;
            self.prev = header.prev;
            var frames: segment.Frames = .{ .bytes = bytes };
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            var good_end: usize = segment.header_size;
            var last_line: ?[]const u8 = null;
            const cut: bool = walk: while (true) {
                switch (frames.next()) {
                    .line => |l| {
                        _ = arena.reset(.retain_capacity);
                        const lh = segment.parseLineHead(arena.allocator(), l.bytes) catch |err| switch (err) {
                            error.Damaged => break :walk true,
                            error.VersionUnsupported => return error.VersionUnsupported,
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                        const prev_hex = segment.hexOf(&self.prev);
                        if (lh.seq != self.next_seq or !std.mem.eql(u8, lh.prev, &prev_hex)) break :walk true;
                        self.prev = segment.lineHash(l.bytes);
                        self.next_seq += 1;
                        good_end = l.offset + segment.frame_header_size + l.bytes.len;
                        last_line = l.bytes;
                    },
                    .end => break :walk false,
                    .torn, .damaged => break :walk true,
                }
            };
            if (last_line) |l| self.last_line = try self.gpa.dupe(u8, l);
            self.fd = sys.open(p, .read_write_create) catch |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed => return error.WriteFailed,
                error.NameTooLong => return error.NameTooLong,
            };
            if (cut) {
                // Only what was never acknowledged is cut: a whole line is flushed before its
                // input's answer leaves the engine.
                try sys.truncate(self.fd, good_end);
                try sys.flush(self.fd);
            }
            self.segment = last;
            self.size = good_end;
            return;
        }
    }

    fn beginSegment(self: *Scope) AppendError!void {
        if (self.fd >= 0) {
            try sys.flush(self.fd);
            sys.close(self.fd);
            self.fd = -1;
        }
        const n = std.math.add(u32, self.segment, 1) catch return error.WriteFailed;
        var name_buf: [32]u8 = undefined;
        var path_buf: sys.PathBuf = undefined;
        const p = sys.pathZ(&path_buf, "{s}/{s}", .{ self.dirZ(), segment.segmentName(&name_buf, n) }) catch return error.WriteFailed;
        const fd = sys.open(p, .read_write_create) catch return error.WriteFailed;
        errdefer sys.close(fd);
        var header: [segment.header_size]u8 = undefined;
        segment.encodeHeader(.{ .computer = self.computer, .segment = n, .first_seq = self.next_seq, .prev = self.prev }, &header);
        try sys.truncate(fd, 0);
        try sys.pwriteAll(fd, &header, 0);
        try sys.flush(fd);
        try sys.flushDir(self.dirZ());
        self.fd = fd;
        self.segment = n;
        self.size = segment.header_size;
    }

    /// Appends one line. It is durable once `commit` returns.
    ///
    /// `fields` writes the line's own fields after the ones every line carries, through
    /// `writeFields(self, *json.Stringify)`.
    pub fn append(self: *Scope, time_ns: i64, is: Is, kind: []const u8, source: Source, fields: anytype) AppendError!void {
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: json.Stringify = .{ .writer = &aw.writer };
        writeLine(&jw, self, time_ns, is, kind, source, fields) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        const raw = aw.written();
        const line = if (self.redactor) |r| try r.redact_fn(r.ctx, self.gpa, raw) else try self.gpa.dupe(u8, raw);
        defer self.gpa.free(line);
        std.crypto.secureZero(u8, raw);
        try self.appendLine(line);
    }

    fn appendLine(self: *Scope, line: []const u8) AppendError!void {
        if (line.len > segment.line_size_max) return error.LineTooLong;
        const frame_len = segment.frame_header_size + line.len;
        if (self.fd < 0 or (self.size > segment.header_size and self.size + frame_len > self.segment_size_max)) {
            try self.beginSegment();
        }
        var fh: [segment.frame_header_size]u8 = undefined;
        segment.encodeFrameHeader(line, &fh);
        try sys.pwriteAll(self.fd, &fh, self.size);
        try sys.pwriteAll(self.fd, line, self.size + fh.len);
        self.size += frame_len;
        self.prev = segment.lineHash(line);
        self.next_seq += 1;
        if (self.last_line) |l| self.gpa.free(l);
        self.last_line = try self.gpa.dupe(u8, line);
        self.dirty = true;
    }

    /// Flushes the lines appended since the last commit, then writes the scope's `head`.
    pub fn commit(self: *Scope) AppendError!void {
        if (!self.dirty) return;
        try sys.flush(self.fd);
        const h = self.head().?;
        var buf: [160]u8 = undefined;
        const hex = segment.hexOf(&h.hash);
        const text = std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":{d},\"hash\":\"{s}\",\"segment\":{d}}}\n", .{ h.seq, &hex, h.segment }) catch return error.WriteFailed;
        sys.writeFileAtomic(self.dirZ(), "head", text) catch return error.WriteFailed;
        self.dirty = false;
    }

    /// The scope's last line, or null before its first.
    pub fn head(self: *const Scope) ?Head {
        if (self.next_seq == 1) return null;
        return .{ .seq = self.next_seq - 1, .hash = self.prev, .segment = self.segment };
    }
};

fn writeLine(jw: *json.Stringify, scope: *const Scope, time_ns: i64, is: Is, kind: []const u8, source: Source, fields: anytype) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(@as(u16, 1));
    try jw.objectField("seq");
    try jw.write(scope.next_seq);
    try jw.objectField("prev");
    const hex = segment.hexOf(&scope.prev);
    try jw.write(@as([]const u8, &hex));
    try jw.objectField("time");
    var tbuf: [30]u8 = undefined;
    try jw.write(json.rfc3339(&tbuf, time_ns));
    try jw.objectField("computer");
    var cbuf: [24]u8 = undefined;
    try jw.write(scopeName(&cbuf, scope.computer));
    try jw.objectField("source");
    try jw.beginObject();
    switch (source) {
        .engine_event => |seq| {
            try jw.objectField("engine_event");
            try jw.write(seq);
        },
        .outside => |name| {
            try jw.objectField("outside");
            try jw.write(name);
        },
    }
    try jw.endObject();
    try jw.objectField("is");
    try jw.write(@tagName(is));
    try jw.objectField("kind");
    try jw.write(kind);
    try fields.writeFields(jw);
    try jw.endObject();
}

/// `engine` for the engine's scope, `c<id>` for a computer's.
pub fn scopeName(buf: *[24]u8, computer: u64) []const u8 {
    if (computer == 0) return "engine";
    return std.fmt.bufPrint(buf, "c{d}", .{computer}) catch |err| switch (err) {
        error.NoSpaceLeft => "engine",
    };
}

/// The segment numbers in `dir`, sorted. A missing directory has none.
pub fn listSegments(gpa: std.mem.Allocator, dir: [:0]const u8) error{ OutOfMemory, ReadFailed }![]u32 {
    const names = sys.listDir(gpa, dir) catch |err| switch (err) {
        error.NotFound => return gpa.alloc(u32, 0),
        error.AccessDenied, error.OpenFailed, error.NameTooLong => return error.ReadFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer sys.freeNames(gpa, names);
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    for (names) |n| {
        if (segment.segmentNumber(n)) |num| try out.append(gpa, num);
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------------------------
// Reading: verify and query never change a byte
// ---------------------------------------------------------------------------------------------

pub const Outcome = enum {
    /// Every header, frame, number and link of the chain checks out.
    intact,
    /// A byte changed: a checksum, a number or a link does not match.
    damaged,
    /// A segment or a line of a format this build does not read.
    version_unsupported,
    /// The last frame stops before its end: what a stop mid-write leaves, before the engine cuts it.
    torn_tail,
};

pub const Report = struct {
    outcome: Outcome,
    segments: u32,
    lines: u64,
    /// The scope's last line as read, or null when it has none.
    head: ?Head,
    /// Where the first problem is, when there is one.
    bad_segment: ?u32,
    bad_offset: ?u64,
};

pub const ReadError = error{ OutOfMemory, ReadFailed, NameTooLong };

/// Checks every segment header, frame checksum, line number and link of the chain of a scope.
pub fn verify(gpa: std.mem.Allocator, dir: [:0]const u8, computer: u64) ReadError!Report {
    var report: Report = .{ .outcome = .intact, .segments = 0, .lines = 0, .head = null, .bad_segment = null, .bad_offset = null };
    const segments = listSegments(gpa, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    defer gpa.free(segments);
    var prev = zero_hash;
    var next_seq: u64 = 1;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (segments, 1..) |n, expected| {
        report.segments += 1;
        const fail = struct {
            fn at(r: *Report, outcome: Outcome, seg: u32, offset: u64) Report {
                r.outcome = outcome;
                r.bad_segment = seg;
                r.bad_offset = offset;
                return r.*;
            }
        }.at;
        if (n != expected) return fail(&report, .damaged, n, 0);
        const bytes = try readSegment(gpa, dir, n);
        defer gpa.free(bytes);
        if (bytes.len < segment.header_size) return fail(&report, .torn_tail, n, 0);
        const header = segment.decodeHeader(bytes[0..segment.header_size]) catch |err| switch (err) {
            error.Damaged => return fail(&report, .damaged, n, 0),
            error.VersionUnsupported => return fail(&report, .version_unsupported, n, 0),
        };
        if (header.segment != n or header.computer != computer or header.first_seq != next_seq or !std.mem.eql(u8, &header.prev, &prev)) {
            return fail(&report, .damaged, n, 0);
        }
        var frames: segment.Frames = .{ .bytes = bytes };
        while (true) {
            switch (frames.next()) {
                .line => |l| {
                    _ = arena.reset(.retain_capacity);
                    const lh = segment.parseLineHead(arena.allocator(), l.bytes) catch |err| switch (err) {
                        error.Damaged => return fail(&report, .damaged, n, l.offset),
                        error.VersionUnsupported => return fail(&report, .version_unsupported, n, l.offset),
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    const prev_hex = segment.hexOf(&prev);
                    var cbuf: [24]u8 = undefined;
                    if (lh.seq != next_seq or !std.mem.eql(u8, lh.prev, &prev_hex) or !std.mem.eql(u8, lh.computer, scopeName(&cbuf, computer))) {
                        return fail(&report, .damaged, n, l.offset);
                    }
                    prev = segment.lineHash(l.bytes);
                    next_seq += 1;
                    report.lines += 1;
                    report.head = .{ .seq = lh.seq, .hash = prev, .segment = n };
                },
                .end => break,
                .torn => |at| {
                    const outcome: Outcome = if (n == segments.len) .torn_tail else .damaged;
                    return fail(&report, outcome, n, at);
                },
                .damaged => |at| return fail(&report, .damaged, n, at),
            }
        }
    }
    return report;
}

fn readSegment(gpa: std.mem.Allocator, dir: [:0]const u8, n: u32) ReadError![]u8 {
    var name_buf: [32]u8 = undefined;
    var path_buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, segment.segmentName(&name_buf, n) });
    return sys.readFileAlloc(gpa, p, std.math.maxInt(u32)) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.ReadFailed, error.TooLarge => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

pub const Query = struct {
    since_ns: ?i64 = null,
    until_ns: ?i64 = null,
    /// Only lines whose `kindIndex` has its bit set; all when null.
    kinds: ?u64 = null,
    /// Only facts, or only reports; both when null.
    is: ?Is = null,
    limit: ?u32 = null,
    /// Only lines after this one.
    after_seq: ?u64 = null,
    /// The most bytes of lines, with their newlines, to hand out.
    byte_budget: ?usize = null,
};

/// The kinds of line a query can ask for, by bit (`api.RecordKind`): what a computer did, seen
/// from outside, what Silo did, and what a program inside reported.
pub const KindIndex = enum(u6) { model_call = 0, tool_call = 1, file_change = 2, host_reached = 3, control = 4, gap = 5, report = 6 };

pub fn kindIndex(is_report: bool, kind: []const u8) KindIndex {
    if (is_report) return .report;
    inline for (.{ .model_call, .tool_call, .file_change, .host_reached, .gap }) |k| {
        if (std.mem.eql(u8, kind, @tagName(k))) return k;
    }
    return .control;
}

pub const Page = struct {
    lines: u64,
    /// The last line handed out, when more lines match after it.
    next_seq: ?u64,
};

pub const QueryError = ReadError || error{ Damaged, VersionUnsupported };

/// Appends the lines of a scope that match `q` to `out`, each as it is stored, then a newline.
pub fn query(gpa: std.mem.Allocator, dir: [:0]const u8, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
    const segments = listSegments(gpa, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    defer gpa.free(segments);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var page: Page = .{ .lines = 0, .next_seq = null };
    var last_seq: u64 = 0;
    var used: usize = 0;
    for (segments) |n| {
        const bytes = try readSegment(gpa, dir, n);
        defer gpa.free(bytes);
        if (bytes.len < segment.header_size) return error.Damaged;
        _ = segment.decodeHeader(bytes[0..segment.header_size]) catch |err| switch (err) {
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        var frames: segment.Frames = .{ .bytes = bytes };
        while (true) {
            switch (frames.next()) {
                .line => |l| {
                    _ = arena.reset(.retain_capacity);
                    const lh = segment.parseLineHead(arena.allocator(), l.bytes) catch |err| switch (err) {
                        error.Damaged => return error.Damaged,
                        error.VersionUnsupported => return error.VersionUnsupported,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    if (q.after_seq) |a| if (lh.seq <= a) continue;
                    const t = json.parseRfc3339(lh.time) orelse return error.Damaged;
                    if (q.since_ns) |since| if (t < since) continue;
                    if (q.until_ns) |until| if (t >= until) continue;
                    const is_report = std.mem.eql(u8, lh.is, "report");
                    if (q.is) |want| switch (want) {
                        .fact => if (is_report) continue,
                        .report => if (!is_report) continue,
                    };
                    if (q.kinds) |mask| {
                        const bit: u64 = @as(u64, 1) << @backingInt(kindIndex(is_report, lh.kind));
                        if (mask & bit == 0) continue;
                    }
                    const full = if (q.limit) |lim| page.lines >= lim else false;
                    const over = if (q.byte_budget) |budget| used + l.bytes.len + 1 > budget else false;
                    if (full or over) {
                        page.next_seq = last_seq;
                        return page;
                    }
                    try out.appendSlice(gpa, l.bytes);
                    try out.append(gpa, '\n');
                    used += l.bytes.len + 1;
                    page.lines += 1;
                    last_seq = lh.seq;
                },
                .end => break,
                // The engine cuts a torn tail when it starts; one seen here is still being written.
                .torn => break,
                .damaged => return error.Damaged,
            }
        }
    }
    return page;
}

/// Reads a scope's `head` file: the last line the recorder made durable.
pub fn readHeadFile(gpa: std.mem.Allocator, dir: [:0]const u8) ReadError!?Head {
    var path_buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&path_buf, "{s}/head", .{dir});
    const bytes = sys.readFileAlloc(gpa, p, 4096) catch |err| switch (err) {
        error.NotFound => return null,
        error.AccessDenied, error.OpenFailed, error.ReadFailed, error.TooLarge => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer gpa.free(bytes);
    const H = struct { v: u16, seq: u64, hash: []const u8, segment: u32 };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const h = std.json.parseFromSliceLeaky(H, arena.allocator(), bytes, .{}) catch return error.ReadFailed;
    if (h.v != 1 or h.hash.len != 64) return error.ReadFailed;
    var hash: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&hash, h.hash) catch return error.ReadFailed;
    return .{ .seq = h.seq, .hash = hash, .segment = h.segment };
}

test {
    _ = segment;
}
