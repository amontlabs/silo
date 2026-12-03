//! The recorder (`processes`): a module of the engine with a boundary of its own, that keeps each
//! scope's record as append-only segments of JSON lines chained by SHA-256. It writes only by
//! appending. A scope's `head` file names its last durable line; on start the recorder cuts only
//! what a stop left after that line, from the first frame that does not read, and stops with
//! `Damaged` on any damage at or before it, or in a closed segment. `query`, `head` and `verify` only read: they never change a
//! byte of a segment, and they check the chain of every segment they read, and the time of every
//! line. A scope whose directory is not there is damage to a reader, never an empty record.
//!
//! A scope's writer also keeps, in memory only, where its lines are (`Block`): the engine reads a
//! page, a checkpoint's line or a receipt's lines from the blocks that hold them, each checked
//! against hashes the writer holds, never the record from its first line (`Scope.walk`). Nothing
//! of it is written: the record's files are the same, byte for byte, and a start makes it again
//! from them.
//!
//! Every call goes through a `sys.Sys`: the functions that take none use the machine itself.
//! The root of the `recorder` module.

const std = @import("std");
const io = @import("io");

pub const segment = @import("segment.zig");
pub const counts = @import("counts.zig");

const sys = io.sys;
const json = io.json;

pub const zero_hash: [32]u8 = @splat(0);
/// A segment is closed and the next one begun past this size.
pub const segment_size_max_default: u64 = 64 << 20;

pub const Is = enum { fact, report };

/// Where a line comes from (`kinds-of-lines`). The source alone says whether the line is a fact or
/// a report: the caller never says it, so no caller can write a fact whose source is a program
/// inside the computer.
pub const Source = union(enum) {
    /// An event of the engine, by its number in its history: a fact.
    engine_event: struct { seq: u64, history: u128 },
    /// Something Silo sees from outside the computer: a fact.
    outside_fact: Outside,
    /// Something a program inside the computer told Silo: a report, never a fact.
    inside_report: Inside,

    /// Who sees from outside the computer.
    pub const Outside = enum(u8) { boundary, disk_tap, comparer, recorder };
    /// Who reports from inside the computer.
    pub const Inside = enum(u8) { kernel_ring, probe, cli_report };

    /// Whether a line from this source is a fact or a report.
    pub fn is(source: Source) Is {
        return switch (source) {
            .engine_event, .outside_fact => .fact,
            .inside_report => .report,
        };
    }

    /// The version of line the source is written in: version 2 adds sources inside the computer,
    /// `{"inside":...}`, and every other line stays version 1, as it was.
    pub fn lineVersion(source: Source) u16 {
        return switch (source) {
            .engine_event, .outside_fact => 1,
            .inside_report => 2,
        };
    }
};

pub const Head = struct {
    seq: u64,
    hash: [32]u8,
    segment: u32,
};

pub const OpenError = error{ Damaged, VersionUnsupported, WriteFailed, ReadFailed, OutOfMemory, NameTooLong };
pub const AppendError = error{ WriteFailed, OutOfMemory, LineTooLong };

// ---------------------------------------------------------------------------------------------
// The chain, as every reader checks it
// ---------------------------------------------------------------------------------------------

const ChainError = error{ Damaged, VersionUnsupported, OutOfMemory };

/// Walks a scope's segments in order, checking that each header follows the segment before and
/// that each line follows the line before.
const Chain = struct {
    computer: u64,
    prev: [32]u8 = zero_hash,
    next_seq: u64 = 1,
    lines: u64 = 0,
    /// The last line whose source is an engine event.
    last_engine_event: u64 = 0,

    fn header(c: *Chain, n: u32, bytes: []const u8) ChainError!void {
        if (bytes.len < segment.header_size) return error.Damaged;
        const h = segment.decodeHeader(bytes[0..segment.header_size]) catch |err| switch (err) {
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        if (h.segment != n or h.computer != c.computer or h.first_seq != c.next_seq or !std.mem.eql(u8, &h.prev, &c.prev)) return error.Damaged;
    }

    const Read = struct { head: segment.LineHead, time_ns: i64, kind: KindIndex };

    /// A line whose time is not one `json.rfc3339` writes, a real instant between 1970 and the
    /// year 2262, is damage like a wrong link: every reader refuses it the same way.
    fn line(c: *Chain, arena: std.mem.Allocator, bytes: []const u8) ChainError!Read {
        const lh = segment.parseLineHead(arena, bytes) catch |err| switch (err) {
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const prev_hex = segment.hexOf(&c.prev);
        var cbuf: [24]u8 = undefined;
        if (lh.seq != c.next_seq or !std.mem.eql(u8, lh.prev, &prev_hex) or !std.mem.eql(u8, lh.computer, scopeName(&cbuf, c.computer))) {
            return error.Damaged;
        }
        const time_ns = json.parseRfc3339(lh.time) orelse return error.Damaged;
        c.prev = segment.lineHash(bytes);
        c.next_seq += 1;
        c.lines += 1;
        if (lh.source.engine_event) |e| c.last_engine_event = e;
        return .{ .head = lh, .time_ns = time_ns, .kind = kindIndex(std.mem.eql(u8, lh.is, "report"), lh.kind) };
    }
};

/// The writer of one scope.
pub const Scope = struct {
    gpa: std.mem.Allocator,
    /// The machine the scope's files are on.
    ops: *const sys.Sys,
    dir: sys.PathBuf,
    dir_len: usize,
    computer: u64,
    segment_size_max: u64,
    /// The open segment, or -1 when none is open: before the first line, or after `closeFd`.
    fd: sys.Fd = -1,
    segment: u32 = 0,
    /// The segment that holds the last written line (may precede `segment` if a new empty segment
    /// header was written right before a crash).
    head_segment: u32 = 0,
    size: u64 = 0,
    next_seq: u64 = 1,
    prev: [32]u8 = zero_hash,
    /// The time of the last line written, as it was written and as every reader checks it.
    last_time_ns: ?i64 = null,
    /// The number of the last engine event a line of this scope holds, 0 for none. A report
    /// written after it does not move it.
    last_engine_event: u64 = 0,
    dirty: bool = false,
    /// Where the scope's lines are, in order: every line is in exactly one block.
    blocks: std.ArrayList(Block) = .empty,
    /// The buffers a line is made in. With them a line's write allocates nothing: the engine
    /// keeps one for all its scopes, made at its start (`Scratch`). Without them each line is
    /// made in memory taken for it, as a tool or a test that writes a scope does.
    scratch: ?*Scratch = null,
    /// Times the room for one more block could not be made after a line: the next lines go on in
    /// the last block, past `block_size`, and the segment is not closed until there is room.
    blocks_unreserved: u64 = 0,

    pub fn dirZ(self: *const Scope) [:0]const u8 {
        return self.dir[0..self.dir_len :0];
    }

    /// Opens the scope at `dir`, making it if it is not there, and finds where its record stops.
    pub fn open(gpa: std.mem.Allocator, dir: []const u8, computer: u64) OpenError!Scope {
        return openWithSys(gpa, &sys.real, dir, computer);
    }

    /// `open`, on the machine `ops`.
    pub fn openWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: []const u8, computer: u64) OpenError!Scope {
        var scope: Scope = .{
            .gpa = gpa,
            .ops = ops,
            .dir = undefined,
            .dir_len = 0,
            .computer = computer,
            .segment_size_max = segment_size_max_default,
        };
        const dz = try sys.pathZ(&scope.dir, "{s}", .{dir});
        scope.dir_len = dz.len;
        const found = if (ops.stat(dz)) |_| true else |err| switch (err) {
            error.NotFound => false,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        if (!found) try ops.mkdirPrivate(dz);
        // The directory's entry is flushed into its parent whether it was made now or found: an
        // entry that a run before this one made, and stopped before it flushed, reads from the
        // system's cache as if it were durable, and a crash would take it with every line in it.
        const parent = std.fs.path.dirname(dz) orelse ".";
        var pbuf: sys.PathBuf = undefined;
        try flushNewDir(ops, try sys.pathZ(&pbuf, "{s}", .{parent}), dz, !found);
        // A new `head` or segment a stop left before its rename is never read: it goes before
        // the scope is read, or it stays for good, a copy of what it was to replace.
        ops.removeNewFiles(gpa, dz) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
        };
        errdefer scope.close();
        try scope.recover();
        // Room for the next blocks is made at the start, so that no line written allocates.
        try scope.blocks.ensureUnusedCapacity(gpa, blocks_reserve);
        return scope;
    }

    pub fn close(self: *Scope) void {
        self.closeFd();
        self.blocks.deinit(self.gpa);
        self.blocks = .empty;
    }

    /// Closes the open segment; the next append opens it again.
    pub fn closeFd(self: *Scope) void {
        if (self.fd >= 0) self.ops.close(self.fd);
        self.fd = -1;
    }

    fn segmentPath(self: *const Scope, buf: *sys.PathBuf, n: u32) error{NameTooLong}![:0]const u8 {
        var name_buf: [32]u8 = undefined;
        return sys.pathZ(buf, "{s}/{s}", .{ self.dirZ(), segment.segmentName(&name_buf, n) });
    }

    fn recover(self: *Scope) OpenError!void {
        const ops = self.ops;
        const head_file = readHeadFileWithSys(self.gpa, ops, self.dirZ()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.NameTooLong => return error.Damaged,
            error.ReadFailed => return error.ReadFailed,
        };
        const segments = listSegments(self.gpa, ops, self.dirZ()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The directory was made before: gone now, it cannot be read.
            error.NotFound, error.ReadFailed => return error.ReadFailed,
        };
        defer self.gpa.free(segments);
        if (segments.len == 0) {
            if (head_file != null) return error.Damaged;
            return;
        }
        for (segments, 1..) |n, expected| {
            if (n != expected) return error.Damaged;
        }
        const committed: u64 = if (head_file) |h| h.seq else 0;
        var chain: Chain = .{ .computer = self.computer };
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var last_time_ns: ?i64 = null;
        // Where the segment read last ends: a segment begun after it and never finished is
        // removed, and the next line goes on at this end, never over its header.
        var prev_end: u64 = 0;
        var last_line_segment: u32 = 0;
        // The segment that holds the line the head names, 0 when there is no head.
        var committed_segment: u32 = 0;
        for (segments, 0..) |n, i| {
            const is_last = i + 1 == segments.len;
            var pbuf: sys.PathBuf = undefined;
            const p = try self.segmentPath(&pbuf, n);
            const bytes = ops.readFileAlloc(self.gpa, p, std.math.maxInt(u32)) catch |err| switch (err) {
                error.NotFound, error.AccessDenied, error.OpenFailed, error.ReadFailed, error.TooLarge, error.AlreadyExists => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer self.gpa.free(bytes);
            // A segment begun and not finished: its header never made it to disk whole, so no
            // line of it was ever committed.
            const header_torn = bytes.len < segment.header_size or (bytes.len == segment.header_size and headerDamaged(bytes));
            if (header_torn) {
                if (!is_last or chain.lines < committed) return error.Damaged;
                try ops.unlink(p);
                var dbuf: sys.PathBuf = undefined;
                try ops.flushDir(try sys.pathZ(&dbuf, "{s}", .{self.dirZ()}));
                self.segment = n - 1;
                self.size = prev_end;
                break;
            }
            chain.header(n, bytes) catch |err| switch (err) {
                error.Damaged => return error.Damaged,
                error.VersionUnsupported => return error.VersionUnsupported,
                error.OutOfMemory => return error.OutOfMemory,
            };
            var frames: segment.Frames = .{ .bytes = bytes };
            var good_end: usize = segment.header_size;
            const cut_at: ?usize = walk: while (true) {
                _ = arena.reset(.retain_capacity);
                switch (frames.next()) {
                    .line => |l| {
                        const prev = chain.prev;
                        try self.blocks.ensureUnusedCapacity(self.gpa, 1);
                        const read = chain.line(arena.allocator(), l.bytes) catch |err| switch (err) {
                            // A whole frame whose checksum holds was written whole: a wrong
                            // number or link in it is damage, never a write cut short.
                            error.Damaged => return error.Damaged,
                            error.VersionUnsupported => return error.VersionUnsupported,
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                        last_time_ns = read.time_ns;
                        self.noteLine(n, l.offset, segment.frame_header_size + l.bytes.len, prev, read.head.seq, read.time_ns, read.kind);
                        good_end = l.offset + segment.frame_header_size + l.bytes.len;
                        last_line_segment = n;
                        if (chain.lines == committed) committed_segment = n;
                    },
                    .end => break :walk null,
                    // A frame that does not read is where the cut goes, whatever bytes follow it:
                    // nothing was flushed between the lines written after the head, so a stop
                    // can leave any part of them, in any order. At or before the head it is
                    // damage, below.
                    .torn, .damaged => |at| break :walk at,
                }
            };
            if (cut_at) |at| {
                // Only the last segment can end in a write cut short, and only after the head.
                if (!is_last or chain.lines < committed) return error.Damaged;
                const fd = ops.open(p, .read_write_create) catch |err| switch (err) {
                    error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
                };
                defer ops.close(fd);
                std.debug.assert(at >= good_end);
                try ops.truncate(fd, good_end);
                try ops.flush(fd);
            }
            prev_end = good_end;
            self.segment = n;
            self.size = good_end;
        }
        // The head names a line the segments must hold, with the same hash.
        if (chain.lines < committed) return error.Damaged;
        if (head_file) |h| {
            if (chain.lines == committed and !std.mem.eql(u8, &h.hash, &chain.prev)) return error.Damaged;
            if (chain.lines > committed) {
                const at = try lineHashAt(self.gpa, ops, self.dirZ(), self.computer, h.seq);
                if (!std.mem.eql(u8, &at, &h.hash)) return error.Damaged;
            }
        }
        self.next_seq = chain.next_seq;
        self.prev = chain.prev;
        self.head_segment = last_line_segment;
        self.last_engine_event = chain.last_engine_event;
        self.last_time_ns = last_time_ns;
        // Lines past the head, or a segment begun after the head's, were written by a run that
        // stopped before its next head: a flush of theirs may have failed and dropped them, the
        // segment's bytes or its entry (`fail_dropping`), while the system's cache still shows
        // them, and no later flush would make them durable. The last segment is written again
        // whole, under a new entry, and flushed with the scope's directory before a head names a
        // line of it. Segments before it were flushed whole, with their entries, before the next
        // one was begun.
        if (self.segment > 0 and (chain.lines > committed or self.segment > committed_segment)) {
            try self.rewriteSegment(self.segment);
        }
        // Lines kept past the head were never acknowledged: they are flushed and named in the
        // head before anything is served from them.
        if (chain.lines > committed) {
            if (self.head_segment > 0 and self.head_segment != self.segment) {
                var hbuf: sys.PathBuf = undefined;
                const hfd = ops.open(try self.segmentPath(&hbuf, self.head_segment), .read_write_create) catch |err| switch (err) {
                    error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
                };
                defer ops.close(hfd);
                try ops.flush(hfd);
            }
            self.dirty = true;
            try self.openSegment();
            self.commit() catch |err| switch (err) {
                error.WriteFailed, error.LineTooLong => return error.WriteFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }

    /// Writes segment `n` again, its bytes up to `size`, beside it, flushed, renamed over it, and
    /// the scope's directory flushed.
    fn rewriteSegment(self: *Scope, n: u32) OpenError!void {
        const ops = self.ops;
        var pbuf: sys.PathBuf = undefined;
        const p = try self.segmentPath(&pbuf, n);
        const bytes = ops.readFileAlloc(self.gpa, p, std.math.maxInt(u32)) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.ReadFailed, error.TooLarge, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.gpa.free(bytes);
        if (bytes.len < self.size) return error.ReadFailed;
        var name_buf: [32]u8 = undefined;
        ops.writeFileAtomic(self.dirZ(), segment.segmentName(&name_buf, n), bytes[0..@intCast(self.size)]) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
    }

    fn openSegment(self: *Scope) error{ WriteFailed, NameTooLong }!void {
        if (self.fd >= 0 or self.segment == 0) return;
        var pbuf: sys.PathBuf = undefined;
        self.fd = self.ops.open(try self.segmentPath(&pbuf, self.segment), .read_write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
        };
    }

    fn beginSegment(self: *Scope) AppendError!void {
        const ops = self.ops;
        if (self.fd >= 0) {
            try ops.flush(self.fd);
            self.closeFd();
        }
        const n = std.math.add(u32, self.segment, 1) catch |err| switch (err) {
            error.Overflow => return error.WriteFailed,
        };
        var pbuf: sys.PathBuf = undefined;
        const p = self.segmentPath(&pbuf, n) catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        const fd = ops.open(p, .create_exclusive) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
        };
        errdefer ops.close(fd);
        var header: [segment.header_size]u8 = undefined;
        segment.encodeHeader(.{ .computer = self.computer, .segment = n, .first_seq = self.next_seq, .prev = self.prev }, &header);
        try ops.pwriteAll(fd, &header, 0);
        try ops.flush(fd);
        try ops.flushDir(self.dirZ());
        self.fd = fd;
        self.segment = n;
        self.size = segment.header_size;
    }

    /// Appends one line. It is durable once `commit` returns. Whether it is a fact or a report
    /// comes from `source` alone.
    ///
    /// `fields` writes the line's own fields after the ones every line carries, through
    /// `writeFields(self, *json.Stringify)`. It writes text it does not trust through a filter
    /// that takes out a secret's value: only string values, so the line's JSON stays whole. With
    /// `scratch` the line is made in its buffers and nothing is allocated: a filter that takes
    /// memory takes it from `Scratch.allocator`, and a line that does not fit is `LineTooLong`.
    pub fn append(self: *Scope, time_ns: i64, kind: []const u8, source: Source, fields: anytype) AppendError!void {
        const is = source.is();
        if (self.scratch) |sc| {
            sc.reset();
            var w: std.Io.Writer = .fixed(sc.line);
            defer sc.wipe(w.end);
            var jw: json.Stringify = .{ .writer = &w };
            // A line that does not fit in the buffer, or whose filtered text does not fit in
            // the scratch, is longer than a line may be.
            writeLine(&jw, self, time_ns, is, kind, source, fields) catch |err| switch (err) {
                error.WriteFailed => return error.LineTooLong,
            };
            try self.appendLine(w.buffered(), @max(time_ns, 0), kindIndex(isReport(is), kind));
        } else {
            var aw: std.Io.Writer.Allocating = .init(self.gpa);
            defer {
                std.crypto.secureZero(u8, aw.writer.buffer);
                aw.deinit();
            }
            var jw: json.Stringify = .{ .writer = &aw.writer };
            writeLine(&jw, self, time_ns, is, kind, source, fields) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            try self.appendLine(aw.written(), @max(time_ns, 0), kindIndex(isReport(is), kind));
        }
        // The time as the line holds it: `json.rfc3339` writes one before 1970 as 1970.
        self.last_time_ns = @max(time_ns, 0);
        switch (source) {
            .engine_event => |e| self.last_engine_event = e.seq,
            .outside_fact, .inside_report => {},
        }
    }

    /// Writes one line's frame. It allocates nothing: the room for a block more is made after a
    /// line, never before it, and a line with no room goes on in the last block.
    fn appendLine(self: *Scope, line: []const u8, time_ns: i64, kind: KindIndex) AppendError!void {
        if (line.len > segment.line_size_max) return error.LineTooLong;
        const frame_len = segment.frame_header_size + line.len;
        const room = self.blocks.capacity > self.blocks.items.len;
        const full = self.size > segment.header_size and self.size + frame_len > self.segment_size_max;
        if (self.segment == 0 or (full and room)) {
            // The first segment's first line always has room: it is made when the scope opens.
            std.debug.assert(room);
            try self.beginSegment();
        } else {
            self.openSegment() catch |err| switch (err) {
                error.WriteFailed, error.NameTooLong => return error.WriteFailed,
            };
        }
        var fh: [segment.frame_header_size]u8 = undefined;
        segment.encodeFrameHeader(line, &fh);
        try self.ops.pwriteAll(self.fd, &fh, self.size);
        try self.ops.pwriteAll(self.fd, line, self.size + fh.len);
        self.noteLine(self.segment, self.size, frame_len, self.prev, self.next_seq, time_ns, kind);
        self.size += frame_len;
        self.prev = segment.lineHash(line);
        self.head_segment = self.segment;
        self.next_seq += 1;
        self.dirty = true;
        self.reserveBlocks();
    }

    /// Makes room for the next blocks once the last one is used, many at a time so that this is
    /// rare. A failure is counted and the lines go on without it (`appendLine`).
    fn reserveBlocks(self: *Scope) void {
        if (self.blocks.capacity > self.blocks.items.len) return;
        self.blocks.ensureUnusedCapacity(self.gpa, blocks_reserve) catch |err| switch (err) {
            error.OutOfMemory => self.blocks_unreserved += 1,
        };
    }

    /// Flushes the lines appended since the last commit, then writes the scope's `head`.
    pub fn commit(self: *Scope) AppendError!void {
        if (!self.dirty) return;
        self.openSegment() catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return error.WriteFailed,
        };
        try self.ops.flush(self.fd);
        const h = self.head().?;
        var buf: [160]u8 = undefined;
        const hex = segment.hexOf(&h.hash);
        const text = std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":{d},\"hash\":\"{s}\",\"segment\":{d}}}\n", .{ h.seq, &hex, h.segment }) catch |err| switch (err) {
            error.NoSpaceLeft => return error.WriteFailed,
        };
        self.ops.writeFileAtomic(self.dirZ(), "head", text) catch |err| switch (err) {
            error.WriteFailed, error.NameTooLong => return error.WriteFailed,
        };
        self.dirty = false;
    }

    /// The scope's last line, or null before its first.
    pub fn head(self: *const Scope) ?Head {
        if (self.next_seq == 1) return null;
        return .{ .seq = self.next_seq - 1, .hash = self.prev, .segment = self.head_segment };
    }

    /// Notes where line `seq` is: in the last block, when it follows that block's last line in
    /// the same segment and the block is not full, or else first in a block of its own. Room for
    /// one block more is made before.
    fn noteLine(self: *Scope, n: u32, offset: u64, frame_len: u64, prev: [32]u8, seq: u64, time_ns: i64, kind: KindIndex) void {
        const bit = kindBit(kind);
        if (self.blocks.items.len > 0) {
            const last = &self.blocks.items[self.blocks.items.len - 1];
            const room = self.blocks.capacity > self.blocks.items.len;
            if (last.segment == n and (last.len < block_size or !room)) {
                std.debug.assert(last.offset + last.len == offset);
                std.debug.assert(last.seq + last.lines == seq);
                last.len += frame_len;
                last.lines += 1;
                last.min_time_ns = @min(last.min_time_ns, time_ns);
                last.max_time_ns = @max(last.max_time_ns, time_ns);
                last.kinds |= bit;
                return;
            }
        }
        self.blocks.appendAssumeCapacity(.{
            .seq = seq,
            .lines = 1,
            .segment = n,
            .offset = offset,
            .len = frame_len,
            .prev = prev,
            .min_time_ns = time_ns,
            .max_time_ns = time_ns,
            .kinds = bit,
        });
    }

    /// The hash the line after block `i` names as the one before it: the next block's `prev`,
    /// or the scope's last line's for the last block.
    fn hashAfter(self: *const Scope, i: usize) [32]u8 {
        if (i + 1 < self.blocks.items.len) return self.blocks.items[i + 1].prev;
        return self.prev;
    }

    /// The block that holds line `seq`, which the scope holds.
    fn blockOf(self: *const Scope, seq: u64) usize {
        const blocks = self.blocks.items;
        std.debug.assert(blocks.len > 0 and seq >= 1 and seq < self.next_seq);
        var lo: usize = 0;
        var hi: usize = blocks.len;
        // The last block whose first line is at or before `seq`.
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (blocks[mid].seq <= seq) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Calls `visit` on each line from line `from` on that `filter` lets through, in order, until
    /// `visit` says no more or the record ends. Only the blocks that may hold such a line are
    /// read, each whole and checked before any line of it is handed to `visit`: its frames, the
    /// number, link, scope and time of each line, from the hash the block starts after to the
    /// one the next block, or the scope's last line, names. A line handed out is a line this
    /// scope wrote, or read at its start; a block whose bytes changed, or that is shorter, is
    /// `Damaged`. What the record holds past the scope's last line is never read.
    pub fn walk(self: *const Scope, gpa: std.mem.Allocator, from: u64, filter: Filter, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *const Line) QueryError!bool) QueryError!void {
        if (from == 0 or from >= self.next_seq) return;
        const blocks = self.blocks.items;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        var lines: std.ArrayList(Line) = .empty;
        defer lines.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var fd: sys.Fd = -1;
        var fd_segment: u32 = 0;
        defer if (fd >= 0) self.ops.close(fd);
        var i = self.blockOf(from);
        while (i < blocks.len) : (i += 1) {
            const b = &blocks[i];
            if (!filter.mayHold(b)) continue;
            if (fd < 0 or fd_segment != b.segment) {
                if (fd >= 0) self.ops.close(fd);
                fd = -1;
                var pbuf: sys.PathBuf = undefined;
                fd = self.ops.open(try self.segmentPath(&pbuf, b.segment), .read) catch |err| switch (err) {
                    error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                    error.NameTooLong => return error.NameTooLong,
                };
                fd_segment = b.segment;
            }
            try buf.resize(gpa, @intCast(b.len));
            const got = self.ops.preadFull(fd, buf.items, b.offset) catch |err| switch (err) {
                error.ReadFailed => return error.ReadFailed,
            };
            // A segment cut short: lines it held are gone.
            if (got != buf.items.len) return error.Damaged;
            var chain: Chain = .{ .computer = self.computer, .prev = b.prev, .next_seq = b.seq };
            var frames: segment.Frames = .{ .bytes = buf.items, .pos = 0 };
            lines.clearRetainingCapacity();
            try lines.ensureTotalCapacity(gpa, @intCast(b.lines));
            while (true) {
                _ = arena.reset(.retain_capacity);
                switch (frames.next()) {
                    .line => |l| {
                        if (lines.items.len == b.lines) return error.Damaged;
                        const read = chain.line(arena.allocator(), l.bytes) catch |err| switch (err) {
                            error.Damaged => return error.Damaged,
                            error.VersionUnsupported => return error.VersionUnsupported,
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                        lines.appendAssumeCapacity(.{
                            .at = .{ .seq = read.head.seq, .segment = b.segment, .offset = b.offset + l.offset, .len = @intCast(l.bytes.len), .hash = chain.prev },
                            .time_ns = read.time_ns,
                            .kind = read.kind,
                            .bytes = l.bytes,
                        });
                    },
                    .end => break,
                    .torn, .damaged => return error.Damaged,
                }
            }
            if (lines.items.len != b.lines or !std.mem.eql(u8, &chain.prev, &self.hashAfter(i))) return error.Damaged;
            for (lines.items) |*line| {
                if (line.at.seq < from or !filter.lets(line)) continue;
                if (!try visit(ctx, line)) return;
            }
        }
    }

    /// Line `at.seq`, read where `at` says it is and checked against the hash `at` holds, which
    /// a `walk` handed out. The caller frees it.
    pub fn readLine(self: *const Scope, gpa: std.mem.Allocator, at: Located) QueryError![]u8 {
        var pbuf: sys.PathBuf = undefined;
        const fd = self.ops.open(try self.segmentPath(&pbuf, at.segment), .read) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        defer self.ops.close(fd);
        const bytes = try gpa.alloc(u8, segment.frame_header_size + @as(usize, at.len));
        errdefer gpa.free(bytes);
        const got = self.ops.preadFull(fd, bytes, at.offset) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        if (got != bytes.len) return error.Damaged;
        var frames: segment.Frames = .{ .bytes = bytes, .pos = 0 };
        switch (frames.next()) {
            .line => |l| if (l.bytes.len != at.len or !std.mem.eql(u8, &segment.lineHash(l.bytes), &at.hash)) return error.Damaged,
            .end, .torn, .damaged => return error.Damaged,
        }
        std.mem.copyForwards(u8, bytes[0..at.len], bytes[segment.frame_header_size..]);
        return gpa.realloc(bytes, at.len);
    }

    /// The lines that match `q`, read from the blocks that may hold them, each as it is stored,
    /// then a newline, as `query` hands them out from the record read whole. Every line read is
    /// checked against the hashes the scope holds (`walk`).
    pub fn query(self: *const Scope, gpa: std.mem.Allocator, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
        var pager: Pager = .{ .gpa = gpa, .q = q, .out = out };
        if (q.limit) |lim| if (lim == 0) return pager.page;
        const from = if (q.after_seq) |a| std.math.add(u64, a, 1) catch return pager.page else 1;
        try self.walk(gpa, from, .{ .since_ns = q.since_ns, .until_ns = q.until_ns, .kinds = kindsOf(q) }, &pager, Pager.take);
        return pager.page;
    }

    /// `verify` of the scope's files, which must also end at the line this writer last wrote:
    /// lines taken away whole, with the `head` file, still show against it.
    pub fn verify(self: *const Scope) ReadError!Report {
        var report = try verifyWithSys(self.gpa, self.ops, self.dirZ(), self.computer);
        switch (report.outcome) {
            .intact => {},
            .damaged, .version_unsupported, .torn_tail => return report,
        }
        const mine = self.head();
        const same = if (mine) |m| matchesHead(report.head, m) else report.head == null;
        if (!same) {
            report.outcome = .damaged;
            report.bad_segment = report.segments;
            report.bad_offset = 0;
        }
        return report;
    }
};

/// Lines of a scope that follow one another in one segment, `len` bytes from `offset`, the first
/// numbered `seq`. A block is begun at each segment's first line and once the last one holds
/// `block_size` bytes or more, so a reader reads one block, never a segment, to reach a line.
/// Held in memory only: about 0.1% of the record's size.
pub const Block = struct {
    seq: u64,
    lines: u64,
    segment: u32,
    offset: u64,
    len: u64,
    /// The hash of the line before the block's first, zero for the record's first line.
    prev: [32]u8,
    /// The earliest and the latest time its lines hold, as they hold it.
    min_time_ns: i64,
    max_time_ns: i64,
    /// The kinds of its lines, a bit of `KindIndex` each.
    kinds: u8,
};

pub const block_size = 64 << 10;
/// Blocks a scope makes room for at a time: 64 MiB of lines.
const blocks_reserve = 1024;

/// The buffers a line is made in, made once (`Scope.scratch`): the line itself, and the memory a
/// filter takes for the text it changes. One is enough for every scope of one writer, which
/// writes one line at a time.
pub const Scratch = struct {
    gpa: std.mem.Allocator,
    line: []u8,
    filter_bytes: []u8,
    fba: std.heap.FixedBufferAllocator,

    /// A secret's value taken out of a string can make it longer, by its placeholder: room for
    /// a line of strings each that much longer.
    const filter_size = 4 * segment.line_size_max;

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!*Scratch {
        const sc = try gpa.create(Scratch);
        errdefer gpa.destroy(sc);
        const line = try gpa.alloc(u8, segment.line_size_max + 1);
        errdefer gpa.free(line);
        const filter_bytes = try gpa.alloc(u8, filter_size);
        sc.* = .{ .gpa = gpa, .line = line, .filter_bytes = filter_bytes, .fba = .init(filter_bytes) };
        return sc;
    }

    pub fn deinit(sc: *Scratch) void {
        sc.wipe(sc.line.len);
        const gpa = sc.gpa;
        gpa.free(sc.line);
        gpa.free(sc.filter_bytes);
        gpa.destroy(sc);
    }

    /// The memory a filter takes the text it changes from, for one line: given back when the
    /// next line begins.
    pub fn allocator(sc: *Scratch) std.mem.Allocator {
        return sc.fba.allocator();
    }

    fn reset(sc: *Scratch) void {
        sc.fba.reset();
    }

    /// Wipes what the last line left: text that may have held a secret's value before the
    /// filter took it out.
    fn wipe(sc: *Scratch, line_used: usize) void {
        std.crypto.secureZero(u8, sc.line[0..line_used]);
        std.crypto.secureZero(u8, sc.filter_bytes[0..sc.fba.end_index]);
        sc.fba.reset();
    }
};

/// Where a line of a scope is, and its hash: what `Scope.readLine` reads it again with.
pub const Located = struct {
    seq: u64,
    segment: u32,
    /// Where its frame starts in its segment.
    offset: u64,
    len: u32,
    hash: [32]u8,
};

/// A line `Scope.walk` hands out: where it is, its time, its kind, and its bytes as stored, valid
/// until `walk`'s visitor returns.
pub const Line = struct {
    at: Located,
    time_ns: i64,
    kind: KindIndex,
    bytes: []const u8,
};

/// The lines a walk hands out: in a span of time, and of some kinds.
pub const Filter = struct {
    since_ns: ?i64 = null,
    until_ns: ?i64 = null,
    /// A bit of `KindIndex` for each kind let through.
    kinds: u8 = all_kinds,

    fn lets(f: Filter, l: *const Line) bool {
        if (f.since_ns) |since| if (l.time_ns < since) return false;
        if (f.until_ns) |until| if (l.time_ns >= until) return false;
        return f.kinds & kindBit(l.kind) != 0;
    }

    /// Whether a line of `b` may be let through: a block of none of the kinds, or whose times all
    /// fall outside the span, holds none.
    fn mayHold(f: Filter, b: *const Block) bool {
        if (f.kinds & b.kinds == 0) return false;
        if (f.since_ns) |since| if (b.max_time_ns < since) return false;
        if (f.until_ns) |until| if (b.min_time_ns >= until) return false;
        return true;
    }
};

const all_kinds: u8 = (1 << (@backingInt(KindIndex.report) + 1)) - 1;

fn kindBit(k: KindIndex) u8 {
    return @as(u8, 1) << @intCast(@backingInt(k));
}

fn isReport(is: Is) bool {
    return switch (is) {
        .fact => false,
        .report => true,
    };
}

/// The kinds `q` asks for, facts or reports among them.
fn kindsOf(q: Query) u8 {
    var mask: u8 = if (q.kinds) |k| @intCast(k & all_kinds) else all_kinds;
    if (q.is) |want| switch (want) {
        .fact => mask &= ~kindBit(.report),
        .report => mask &= kindBit(.report),
    };
    return mask;
}

/// The page `Scope.query` makes of the lines a walk hands it, as `queryWithSys` makes its own:
/// lines up to the limit and the byte budget, and, when a line that matches is left out, the
/// last line handed out as where the next page starts after.
const Pager = struct {
    gpa: std.mem.Allocator,
    q: Query,
    out: *std.ArrayList(u8),
    page: Page = .{ .lines = 0, .next_seq = null },
    used: usize = 0,
    last_seq: u64 = 0,

    fn take(p: *Pager, line: *const Line) QueryError!bool {
        const full = if (p.q.limit) |lim| p.page.lines >= lim else false;
        const over = if (p.q.byte_budget) |budget| p.used + line.bytes.len + 1 > budget else false;
        if (full or over) {
            p.page.next_seq = p.last_seq;
            return false;
        }
        try p.out.appendSlice(p.gpa, line.bytes);
        try p.out.append(p.gpa, '\n');
        p.used += line.bytes.len + 1;
        p.page.lines += 1;
        p.last_seq = line.at.seq;
        return true;
    }
};

/// Flushes `parent`, into which the directory `p` was just made when `made`. A flush that fails
/// may have dropped the entry while the system's cache still shows it (`fail_dropping`): a run
/// after this one would find the directory, take it for durable, and nothing would ever flush its
/// entry again. So the directory, still empty, is removed before the failure is returned, and the
/// next run makes it anew.
fn flushNewDir(ops: *const sys.Sys, parent: [:0]const u8, p: [:0]const u8, made: bool) error{WriteFailed}!void {
    ops.flushDir(parent) catch |err| switch (err) {
        error.WriteFailed => {
            if (made) ops.rmdir(p) catch |rm_err| switch (rm_err) {
                // The flush already failed and says so.
                error.WriteFailed => {},
            };
            return error.WriteFailed;
        },
    };
}

fn headerDamaged(bytes: []const u8) bool {
    _ = segment.decodeHeader(bytes[0..segment.header_size]) catch |err| switch (err) {
        error.Damaged => return true,
        error.VersionUnsupported => return false,
    };
    return false;
}

/// The hash of the line numbered `seq`, read back from the segments.
fn lineHashAt(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, computer: u64, seq: u64) OpenError![32]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    _ = queryWithSys(gpa, ops, dir, computer, .{ .after_seq = seq - 1, .limit = 1, .check_head = false }, &out) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Damaged => return error.Damaged,
        error.VersionUnsupported => return error.VersionUnsupported,
        error.ReadFailed => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    if (out.items.len == 0) return error.Damaged;
    return segment.lineHash(out.items[0 .. out.items.len - 1]);
}

fn writeLine(jw: *json.Stringify, scope: *const Scope, time_ns: i64, is: Is, kind: []const u8, source: Source, fields: anytype) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(source.lineVersion());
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
        .engine_event => |e| {
            try jw.objectField("engine_event");
            try jw.write(e.seq);
            try jw.objectField("history");
            try json.writeHistory(jw, @fromBackingInt(e.history));
        },
        .outside_fact => |who| {
            try jw.objectField("outside");
            try jw.write(@tagName(who));
        },
        .inside_report => |who| {
            try jw.objectField("inside");
            try jw.write(@tagName(who));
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

/// The segment numbers in `dir`, sorted. A directory that is not there is `NotFound`, one that
/// cannot be read `ReadFailed`, and only a directory with no segment in it has none.
pub fn listSegments(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8) error{ OutOfMemory, ReadFailed, NotFound }![]u32 {
    const names = ops.listDir(gpa, dir) catch |err| switch (err) {
        error.NotFound => return error.NotFound,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.ReadFailed,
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
    /// Every header, frame, number and link of the chain checks out, up to the head and past it.
    intact,
    /// A byte changed, or lines are missing: a checksum, a number, a link or the head does not
    /// match.
    damaged,
    /// A segment or a line of a format this build does not read.
    version_unsupported,
    /// The last frame, after the line the head names, stops before its end or holds no line: what
    /// a stop mid-write leaves, before the engine cuts it.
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

/// Checks every segment header, frame checksum, line number, link and time of the chain of a
/// scope, and that the scope's `head` names a line it holds. A scope whose directory is not
/// there is damaged: a record that was written and then taken away is never read as empty.
pub fn verify(gpa: std.mem.Allocator, dir: [:0]const u8, computer: u64) ReadError!Report {
    return verifyWithSys(gpa, &sys.real, dir, computer);
}

/// `verify`, on the machine `ops`.
pub fn verifyWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, computer: u64) ReadError!Report {
    var report: Report = .{ .outcome = .intact, .segments = 0, .lines = 0, .head = null, .bad_segment = null, .bad_offset = null };
    const segments = listSegments(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        error.NotFound => {
            report.outcome = .damaged;
            return report;
        },
    };
    defer gpa.free(segments);
    const head_file = readHeadFileWithSys(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        // A head that does not read is damage like any other.
        error.Damaged, error.NameTooLong => {
            report.outcome = .damaged;
            return report;
        },
    };
    var chain: Chain = .{ .computer = computer };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fail = struct {
        fn at(r: *Report, outcome: Outcome, seg: u32, offset: u64) Report {
            r.outcome = outcome;
            r.bad_segment = seg;
            r.bad_offset = offset;
            return r.*;
        }
    }.at;
    for (segments, 1..) |n, expected| {
        report.segments += 1;
        if (n != expected) return fail(&report, .damaged, n, 0);
        const bytes = try readSegment(gpa, ops, dir, n);
        defer gpa.free(bytes);
        if (bytes.len < segment.header_size) return fail(&report, if (n == segments.len) .torn_tail else .damaged, n, 0);
        chain.header(n, bytes) catch |err| switch (err) {
            error.Damaged => return fail(&report, .damaged, n, 0),
            error.VersionUnsupported => return fail(&report, .version_unsupported, n, 0),
            error.OutOfMemory => return error.OutOfMemory,
        };
        var frames: segment.Frames = .{ .bytes = bytes };
        while (true) {
            _ = arena.reset(.retain_capacity);
            switch (frames.next()) {
                .line => |l| {
                    const read = chain.line(arena.allocator(), l.bytes) catch |err| switch (err) {
                        error.Damaged => return fail(&report, .damaged, n, l.offset),
                        error.VersionUnsupported => return fail(&report, .version_unsupported, n, l.offset),
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    report.lines += 1;
                    report.head = .{ .seq = read.head.seq, .hash = chain.prev, .segment = n };
                },
                .end => break,
                .torn => |at| {
                    // A tail cut short is only after the line the head names, in the last
                    // segment: one before it took lines that were committed.
                    const before_head = if (head_file) |hf| report.lines < hf.seq else false;
                    return fail(&report, if (n == segments.len and !before_head) .torn_tail else .damaged, n, at);
                },
                .damaged => |at| return fail(&report, .damaged, n, at),
            }
        }
    }
    // The last line is the one the head names, in the segment it names: lines cut from the
    // end, lines added past it, or another chain in their place all show against it.
    if (head_file) |hf| {
        if (!matchesHead(report.head, hf)) return fail(&report, .damaged, @intCast(segments.len), 0);
    }
    return report;
}

fn readSegment(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, n: u32) ReadError![]u8 {
    var name_buf: [32]u8 = undefined;
    var path_buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&path_buf, "{s}/{s}", .{ dir, segment.segmentName(&name_buf, n) });
    return ops.readFileAlloc(gpa, p, std.math.maxInt(u32)) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.ReadFailed, error.TooLarge, error.AlreadyExists => return error.ReadFailed,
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
    /// Whether the last line must be the one the scope's head names. Only recovery, which finds
    /// lines past the head on purpose, reads without it.
    check_head: bool = true,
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
/// Every line read is checked against the chain, so a damaged record is refused, never handed
/// out in part as if whole. A scope whose directory is not there is `Damaged`.
pub fn query(gpa: std.mem.Allocator, dir: [:0]const u8, computer: u64, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
    return queryWithSys(gpa, &sys.real, dir, computer, q, out);
}

/// `query`, on the machine `ops`.
pub fn queryWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, computer: u64, q: Query, out: *std.ArrayList(u8)) QueryError!Page {
    const head_file = if (q.check_head) readHeadFileWithSys(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        error.Damaged, error.NameTooLong => return error.Damaged,
    } else null;
    var last: ?Head = null;
    // Lines past the page are still read, to check the chain and the head to its end.
    var page_full = if (q.limit) |lim| lim == 0 else false;
    const segments = listSegments(gpa, ops, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
        error.NotFound => return error.Damaged,
    };
    defer gpa.free(segments);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var chain: Chain = .{ .computer = computer };
    var page: Page = .{ .lines = 0, .next_seq = null };
    var last_seq: u64 = 0;
    var used: usize = 0;
    for (segments, 1..) |n, expected| {
        if (n != expected) return error.Damaged;
        const bytes = try readSegment(gpa, ops, dir, n);
        defer gpa.free(bytes);
        // A segment being begun has no header yet, and no line.
        if (bytes.len < segment.header_size and n == segments.len) break;
        chain.header(n, bytes) catch |err| switch (err) {
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
            error.OutOfMemory => return error.OutOfMemory,
        };
        var frames: segment.Frames = .{ .bytes = bytes };
        while (true) {
            _ = arena.reset(.retain_capacity);
            switch (frames.next()) {
                .line => |l| {
                    const read = chain.line(arena.allocator(), l.bytes) catch |err| switch (err) {
                        error.Damaged => return error.Damaged,
                        error.VersionUnsupported => return error.VersionUnsupported,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    const lh = read.head;
                    last = .{ .seq = lh.seq, .hash = chain.prev, .segment = n };
                    if (page_full) continue;
                    if (q.after_seq) |a| if (lh.seq <= a) continue;
                    const t = read.time_ns;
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
                        page_full = true;
                        continue;
                    }
                    try out.appendSlice(gpa, l.bytes);
                    try out.append(gpa, '\n');
                    used += l.bytes.len + 1;
                    page.lines += 1;
                    last_seq = lh.seq;
                },
                .end => break,
                // The engine cuts a torn tail when it starts; one seen here is still being
                // written, after the last committed line.
                .torn => if (n == segments.len) break else return error.Damaged,
                .damaged => return error.Damaged,
            }
        }
    }
    if (head_file) |hf| if (!matchesHead(last, hf)) return error.Damaged;
    return page;
}

/// Whether the last line read is the one the head names.
fn matchesHead(last: ?Head, head: Head) bool {
    const l = last orelse return false;
    return l.seq == head.seq and l.segment == head.segment and std.mem.eql(u8, &l.hash, &head.hash);
}

pub const HeadFileError = ReadError || error{Damaged};

/// Reads a scope's `head` file: the last line the recorder made durable, or null when there is
/// none. A head that cannot be read is `ReadFailed`; one that reads and does not hold a head is
/// `Damaged`.
pub fn readHeadFile(gpa: std.mem.Allocator, dir: [:0]const u8) HeadFileError!?Head {
    return readHeadFileWithSys(gpa, &sys.real, dir);
}

pub fn readHeadFileWithSys(gpa: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8) HeadFileError!?Head {
    var path_buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&path_buf, "{s}/head", .{dir});
    const bytes = ops.readFileAlloc(gpa, p, 4096) catch |err| switch (err) {
        error.NotFound => return null,
        error.TooLarge => return error.Damaged,
        error.AccessDenied, error.OpenFailed, error.ReadFailed, error.AlreadyExists => return error.ReadFailed,
        error.NameTooLong => return error.NameTooLong,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer gpa.free(bytes);
    const H = struct { v: u16, seq: u64, hash: []const u8, segment: u32 };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const h = std.json.parseFromSliceLeaky(H, arena.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Damaged,
    };
    if (h.v != 1 or h.hash.len != 64 or h.seq == 0) return error.Damaged;
    var hash: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&hash, h.hash) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return error.Damaged,
    };
    return .{ .seq = h.seq, .hash = hash, .segment = h.segment };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;

test {
    _ = segment;
    _ = counts;
}

const t0: i64 = 1_764_288_000_000_000_000;

/// A source that writes lines that are `is`.
fn sourceOf(is: Is) Source {
    return switch (is) {
        .fact => .{ .outside_fact = .recorder },
        .report => .{ .inside_report = .probe },
    };
}

/// A line's own field: its number, so a reader can tell each line apart.
const Numbered = struct {
    n: u64,

    pub fn writeFields(self: Numbered, jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(self.n);
    }
};

/// Every line of a scope, as a reader is handed them, each checked against the line written.
fn expectLines(ops: *const sys.Sys, dir: [:0]const u8, count: u64) !void {
    return expectLinesWith(testing.allocator, ops, dir, count);
}

fn expectLinesWith(alloc: std.mem.Allocator, ops: *const sys.Sys, dir: [:0]const u8, count: u64) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const page = try queryWithSys(alloc, ops, dir, 1, .{}, &out);
    try testing.expectEqual(count, page.lines);
    var it = std.mem.splitScalar(u8, out.items, '\n');
    var seq: u64 = 1;
    while (it.next()) |l| : (seq += 1) {
        if (l.len == 0) break;
        var want_buf: [64]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, ",\"n\":{d}}}", .{seq});
        try testing.expect(std.mem.endsWith(u8, l, want));
    }
    try testing.expectEqual(count + 1, seq);
}

const Writer = struct {
    const lines_total = 9;
    /// Small enough that the lines fill three segments.
    const segment_size = 900;

    /// Lines whose commit returned: what the engine may have let out.
    committed: u64 = 0,
    /// The last line of the scope when a run last opened it: what a reader may have been handed.
    seen: u64 = 0,
    /// The commits a run makes before it returns, as a writer the machine stops just after it
    /// let them out, or just after it opened the scope for 0; every commit when null.
    stop_after: ?u64 = null,

    fn run(w: *Writer, ops: *const sys.Sys) !void {
        return w.runWith(testing.allocator, ops);
    }

    fn runWith(w: *Writer, alloc: std.mem.Allocator, ops: *const sys.Sys) !void {
        var scope = try Scope.openWithSys(alloc, ops, "/rec/c1", 1);
        defer scope.close();
        scope.segment_size_max = segment_size;
        w.seen = if (scope.head()) |h| h.seq else 0;
        if (w.stop_after == 0) return;
        var made: u64 = 0;
        while (scope.next_seq <= lines_total) {
            const n = scope.next_seq;
            try scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n });
            if (n % 2 == 0) {
                try scope.commit();
                w.committed = n;
                made += 1;
                if (w.stop_after) |stop| if (made == stop) return;
            }
        }
        try scope.commit();
        w.committed = lines_total;
    }

    /// Opens the scope again: it holds every line committed or seen, perhaps lines written after
    /// them whole, each as it was written, and reads intact.
    fn check(w: *const Writer, ops: *const sys.Sys) !u64 {
        return w.checkWith(testing.allocator, ops);
    }

    fn checkWith(w: *const Writer, alloc: std.mem.Allocator, ops: *const sys.Sys) !u64 {
        var scope = try Scope.openWithSys(alloc, ops, "/rec/c1", 1);
        defer scope.close();
        const n = if (scope.head()) |h| h.seq else 0;
        if (n < w.committed or n < w.seen or n > lines_total) return error.TestUnexpectedResult;
        const report = try scope.verify();
        try testing.expectEqual(Outcome.intact, report.outcome);
        try testing.expectEqual(n, report.lines);
        try expectLinesWith(alloc, ops, "/rec/c1", n);
        return n;
    }
};

/// The calls of a writer's run with no fault, all of them and by kind.
fn cleanRun() !struct { calls: u64, op_calls: std.EnumArray(io.sim_sys.Op, u64) } {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    const calls = sim.calls;
    const op_calls = sim.op_calls;
    try testing.expectEqual(@as(u64, Writer.lines_total), try w.check(&ops));
    const segs = try listSegments(testing.allocator, &ops, "/rec/c1");
    defer testing.allocator.free(segs);
    try testing.expect(segs.len >= 3);
    try sim.expectNoLeaks();
    return .{ .calls = calls, .op_calls = op_calls };
}

test "a failure or a crash at any call of the recorder never loses a committed line" {
    const total = (try cleanRun()).calls;
    const effects = std.enums.values(io.sim_sys.Effect);
    const seeds = [_]u64{ 1, 2 };
    const total_tasks: usize = @intCast(seeds.len * total * effects.len);
    const workers_max = 8;
    const cpus = std.Thread.getCpuCount() catch 1;
    const n_workers = @min(workers_max, @min(@max(total_tasks, 1), @max(cpus, 1)));
    var next_task: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        fail_k: u64 = 0,
        fail_effect: io.sim_sys.Effect = .fail,
        fail_committed: u64 = 0,
        fail_on_check: bool = false,
        err: ?anyerror = null,

        fn run(self: *@This(), calls_n: u64, task_count: usize, next: *std.atomic.Value(usize), stop: *std.atomic.Value(usize)) void {
            const alloc = self.dbg.allocator();
            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= task_count or idx >= stop.load(.acquire)) return;
                const per_seed: usize = @intCast(calls_n * effects.len);
                const seed = seeds[idx / per_seed];
                const rem = idx % per_seed;
                const k: u64 = @intCast(rem / effects.len + 1);
                const effect = effects[rem % effects.len];
                var sim: SimSys = .init(alloc, .{ .seed = seed *% 104_729 +% k });
                defer sim.deinit();
                sim.mkdirDurable("/rec");
                sim.fault = .{ .at = k, .effect = effect };
                const ops = sim.ops();
                var w: Writer = .{};
                if (w.runWith(alloc, &ops)) |_| {} else |err| switch (err) {
                    error.WriteFailed, error.ReadFailed => {},
                    else => {
                        self.err = err;
                        self.fail_idx = idx;
                        self.fail_k = k;
                        self.fail_effect = effect;
                        _ = stop.fetchMin(idx, .acq_rel);
                        return;
                    },
                }
                testing.expect(sim.struck) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                testing.expectEqual(@as(usize, 0), sim.openFds()) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                sim.restart();
                _ = w.checkWith(alloc, &ops) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    self.fail_k = k;
                    self.fail_effect = effect;
                    self.fail_committed = w.committed;
                    self.fail_on_check = true;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                // The writer goes on from there, and every line reads.
                w.runWith(alloc, &ops) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                const final_n = w.checkWith(alloc, &ops) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                testing.expectEqual(@as(u64, Writer.lines_total), final_n) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                sim.expectNoLeaks() catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop.fetchMin(idx, .acq_rel);
                    return;
                };
                self.local_runs += 1;
            }
        }
    };
    var states: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], total, total_tasks, &next_task, &stop_at }) catch null;
    }
    states[0].run(total, total_tasks, &next_task, &stop_at);
    for (threads) |maybe_t| if (maybe_t) |t| t.join();
    var leaked = false;
    for (states[0..n_workers]) |*s| {
        if (s.dbg.deinit() == .leak) leaked = true;
    }
    var runs: u64 = 0;
    var best_idx: usize = std.math.maxInt(usize);
    var best_worker: ?usize = null;
    for (states[0..n_workers], 0..) |*s, i| {
        runs += s.local_runs;
        if (s.err != null and s.fail_idx < best_idx) {
            best_idx = s.fail_idx;
            best_worker = i;
        }
    }
    if (best_worker) |bi| {
        const s = &states[bi];
        if (s.fail_on_check) {
            std.debug.print("call {d} {t}: committed {d}, the scope does not read: {t}\n", .{ s.fail_k, s.fail_effect, s.fail_committed, s.err.? });
        } else if (s.fail_k != 0) {
            std.debug.print("call {d} {t}: the run failed with {t}\n", .{ s.fail_k, s.fail_effect, s.err.? });
        }
        return s.err.?;
    }
    for (states[0..n_workers]) |*s| {
        if (s.err) |err| return err;
    }
    if (leaked) return error.MemoryLeak;
    try testing.expectEqual(total * 2 * std.enums.values(io.sim_sys.Effect).len, runs);
}

test "a frame cut short by a crash is cut on start, and the next line follows the last whole one" {
    // Cuts in the frame's header, and in its line.
    for ([_]u64{ 3, segment.frame_header_size + 10 }) |cut| for (1..6) |i| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        // Each line is two writes, its frame's header then its line; segment headers are more.
        sim.fault = .{ .at = i, .op = .pwrite, .effect = .torn, .cut = cut };
        const ops = sim.ops();
        var w: Writer = .{};
        try testing.expectError(error.WriteFailed, w.run(&ops));
        sim.restart();
        const before = try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1);
        try testing.expect(before.outcome == .torn_tail or before.outcome == .intact);
        _ = try w.check(&ops);
        try w.run(&ops);
        try testing.expectEqual(@as(u64, Writer.lines_total), try w.check(&ops));
        try sim.expectNoLeaks();
    };
}

test "a scope taken away, whole or file by file, is damaged to every reader" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    try testing.expectEqual(Outcome.intact, (try scope.verify()).outcome);

    // Every file gone, the directory kept: the files alone say nothing was written, the writer
    // knows better.
    const names = try ops.listDir(testing.allocator, "/rec/c1");
    defer sys.freeNames(testing.allocator, names);
    for (names) |n| {
        var buf: sys.PathBuf = undefined;
        sim.removeDurable(try sys.pathZ(&buf, "/rec/c1/{s}", .{n}));
    }
    const files_only = try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1);
    try testing.expectEqual(Outcome.intact, files_only.outcome);
    try testing.expectEqual(@as(u64, 0), files_only.lines);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);

    // The directory gone.
    sim.removeDurable("/rec/c1");
    const gone = try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1);
    try testing.expectEqual(Outcome.damaged, gone.outcome);
    try testing.expectEqual(@as(u64, 0), gone.lines);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.Damaged, queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out));
    try testing.expectError(error.NotFound, listSegments(testing.allocator, &ops, "/rec/c1"));
}

test "a directory that cannot be read, or a head that cannot, is a failure and not damage" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var w: Writer = .{};
    try w.run(&ops);
    // An empty scope has no segment and reads intact.
    sim.mkdirDurable("/rec/c2");
    const empty = try listSegments(testing.allocator, &ops, "/rec/c2");
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
    try testing.expectEqual(Outcome.intact, (try verifyWithSys(testing.allocator, &ops, "/rec/c2", 2)).outcome);

    sim.chmod("/rec/c1", 0);
    try testing.expectError(error.ReadFailed, listSegments(testing.allocator, &ops, "/rec/c1"));
    try testing.expectError(error.ReadFailed, verifyWithSys(testing.allocator, &ops, "/rec/c1", 1));
    sim.chmod("/rec/c1", 0o700);

    // The head's file fails to open: the read failed, and nothing says the record is damaged.
    sim.fault = .{ .at = sim.op_calls.get(.open) + 1, .op = .open, .effect = .fail };
    try testing.expectError(error.ReadFailed, verifyWithSys(testing.allocator, &ops, "/rec/c1", 1));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    sim.fault = .{ .at = sim.op_calls.get(.open) + 1, .op = .open, .effect = .fail };
    try testing.expectError(error.ReadFailed, queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out));
    // A head that reads and holds no head is damage.
    sim.writeDurable("/rec/c1/head", "{\"v\":1,\"seq\":0}");
    try testing.expectEqual(Outcome.damaged, (try verifyWithSys(testing.allocator, &ops, "/rec/c1", 1)).outcome);
    try testing.expectError(error.Damaged, Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1));
    try sim.expectNoLeaks();
}

test "a start after a failed call makes what it finds durable before it commits more" {
    // The writer stopped on a failed call, and opens the scope again on the same machine with
    // its cache intact: what the failed run left there reads as if durable. Then the machine
    // stops, just after the scope opened, after one more commit, or after all of them.
    const total = (try cleanRun()).calls;
    const effects = [_]io.sim_sys.Effect{ .fail, .fail_partial, .fail_dropping };
    const crashes = std.enums.values(io.sim_sys.Crash);
    const stops = [_]?u64{ 0, 1, null };
    const per_k = effects.len * crashes.len * stops.len;
    const total_tasks: usize = @intCast(total * per_k);
    const workers_max = 8;
    const cpus = std.Thread.getCpuCount() catch 1;
    const n_workers = @min(workers_max, @min(@max(total_tasks, 1), @max(cpus, 1)));
    var next_task: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        fail_k: u64 = 0,
        fail_effect: io.sim_sys.Effect = .fail,
        fail_how: io.sim_sys.Crash = .lose_all,
        fail_stop: ?u64 = null,
        fail_committed: u64 = 0,
        fail_kind: enum { none, start, check } = .none,
        err: ?anyerror = null,

        fn run(self: *@This(), task_count: usize, next: *std.atomic.Value(usize), stop_flag: *std.atomic.Value(usize)) void {
            const alloc = self.dbg.allocator();
            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= task_count or idx >= stop_flag.load(.acquire)) return;
                const k: u64 = @intCast(idx / per_k + 1);
                var rem = idx % per_k;
                const stop = stops[rem % stops.len];
                rem /= stops.len;
                const how = crashes[rem % crashes.len];
                rem /= crashes.len;
                const effect = effects[rem];
                var sim: SimSys = .init(alloc, .{ .seed = k });
                defer sim.deinit();
                sim.mkdirDurable("/rec");
                sim.fault = .{ .at = k, .effect = effect };
                const ops = sim.ops();
                var w: Writer = .{};
                w.runWith(alloc, &ops) catch |err| switch (err) {
                    error.WriteFailed, error.ReadFailed => {},
                    else => {
                        self.err = err;
                        self.fail_idx = idx;
                        _ = stop_flag.fetchMin(idx, .acq_rel);
                        return;
                    },
                };
                testing.expect(sim.struck and !sim.crashed) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                w.stop_after = stop;
                w.runWith(alloc, &ops) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    self.fail_k = k;
                    self.fail_effect = effect;
                    self.fail_kind = .start;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                sim.crashAs(how);
                sim.restart();
                w.stop_after = null;
                _ = w.checkWith(alloc, &ops) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    self.fail_k = k;
                    self.fail_effect = effect;
                    self.fail_how = how;
                    self.fail_stop = stop;
                    self.fail_committed = w.committed;
                    self.fail_kind = .check;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                w.runWith(alloc, &ops) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                const final_n = w.checkWith(alloc, &ops) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                testing.expectEqual(@as(u64, Writer.lines_total), final_n) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                sim.expectNoLeaks() catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                self.local_runs += 1;
            }
        }
    };
    var states: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], total_tasks, &next_task, &stop_at }) catch null;
    }
    states[0].run(total_tasks, &next_task, &stop_at);
    for (threads) |maybe_t| if (maybe_t) |t| t.join();
    var leaked = false;
    for (states[0..n_workers]) |*s| {
        if (s.dbg.deinit() == .leak) leaked = true;
    }
    var runs: u64 = 0;
    var best_idx: usize = std.math.maxInt(usize);
    var best_worker: ?usize = null;
    for (states[0..n_workers], 0..) |*s, i| {
        runs += s.local_runs;
        if (s.err != null and s.fail_idx < best_idx) {
            best_idx = s.fail_idx;
            best_worker = i;
        }
    }
    if (best_worker) |bi| {
        const s = &states[bi];
        switch (s.fail_kind) {
            .start => std.debug.print("call {d} {t}: the start after it failed with {t}\n", .{ s.fail_k, s.fail_effect, s.err.? }),
            .check => std.debug.print("call {d} {t}, then {t} after {?d} commits: committed {d}, the scope does not read: {t}\n", .{ s.fail_k, s.fail_effect, s.fail_how, s.fail_stop, s.fail_committed, s.err.? }),
            .none => {},
        }
        return s.err.?;
    }
    for (states[0..n_workers]) |*s| {
        if (s.err) |err| return err;
    }
    if (leaked) return error.MemoryLeak;
    try testing.expectEqual(total * 3 * std.enums.values(io.sim_sys.Crash).len * 3, runs);
}

test "a flush that fails stops the writer, and a crash after it loses no committed line" {
    // A failed flush may have dropped what it covered: the writer never takes it as done.
    const clean = try cleanRun();
    for ([_]io.sim_sys.Op{ .flush, .flush_dir }) |op| for (1..clean.op_calls.get(op) + 1) |k| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/rec");
        sim.fault = .{ .at = k, .op = op, .effect = .fail_dropping };
        const ops = sim.ops();
        var w: Writer = .{};
        try testing.expectError(error.WriteFailed, w.run(&ops));
        try testing.expect(sim.struck);
        sim.crash();
        sim.restart();
        _ = try w.check(&ops);
        try w.run(&ops);
        try testing.expectEqual(@as(u64, Writer.lines_total), try w.check(&ops));
        try sim.expectNoLeaks();
    };
}

test "zeros past the head are a tail cut short, and zeros at or before it are damage" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    const seg = "/rec/c1/000001.silorec";
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        for (1..5) |n| try scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n });
        try scope.commit();
    }
    const committed = try gpa.dupe(u8, sim.contents(seg).?);
    defer gpa.free(committed);
    var ends: [4]usize = undefined;
    {
        var frames: segment.Frames = .{ .bytes = committed };
        for (&ends) |*e| {
            const l = frames.next().line;
            e.* = l.offset + segment.frame_header_size + l.bytes.len;
        }
    }

    // The file grew past the last committed line before the bytes written there reached the
    // disk: its tail reads as zeros, a length of zero in the place of a frame.
    const grown = try gpa.alloc(u8, committed.len + 64);
    defer gpa.free(grown);
    @memcpy(grown[0..committed.len], committed);
    @memset(grown[committed.len..], 0);
    sim.writeDurable(seg, grown);
    try testing.expectEqual(Outcome.torn_tail, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        try testing.expectEqual(@as(u64, 4), scope.head().?.seq);
        try testing.expectEqualSlices(u8, committed, sim.contents(seg).?);
        try scope.append(t0 + 5, "gap", .{ .outside_fact = .recorder }, Numbered{ .n = 5 });
        try scope.commit();
    }
    try expectLines(&ops, "/rec/c1", 5);

    // Zeros in the place of a committed line, the file's length kept; or the file cut after
    // the second line and grown with zeros: the head names lines the segment does not hold.
    const zeroed = try gpa.dupe(u8, committed);
    defer gpa.free(zeroed);
    @memset(zeroed[ends[1]..ends[2]], 0);
    const cut = try gpa.alloc(u8, ends[1] + 64);
    defer gpa.free(cut);
    @memcpy(cut[0..ends[1]], committed[0..ends[1]]);
    @memset(cut[ends[1]..], 0);
    for ([_][]const u8{ zeroed, cut }) |bytes| {
        sim.writeDurable(seg, bytes);
        var buf: [160]u8 = undefined;
        const hex = segment.hexOf(&segment.lineHash(committed[ends[2] + segment.frame_header_size .. ends[3]]));
        sim.writeDurable("/rec/c1/head", try std.fmt.bufPrint(&buf, "{{\"v\":1,\"seq\":4,\"hash\":\"{s}\",\"segment\":1}}\n", .{&hex}));
        try testing.expectEqual(Outcome.damaged, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try testing.expectError(error.Damaged, queryWithSys(gpa, &ops, "/rec/c1", 1, .{}, &out));
        try testing.expectError(error.Damaged, Scope.openWithSys(gpa, &ops, "/rec/c1", 1));
        try testing.expectEqualSlices(u8, bytes, sim.contents(seg).?);
    }
    try sim.expectNoLeaks();
}

/// A line's own fields: its number, and text of `len` bytes so lines differ in size.
const Padded = struct {
    n: u64,
    len: usize,
    mark: u8 = 'x',

    pub fn writeFields(self: Padded, jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(self.n);
        try jw.objectField("text");
        var buf: [512]u8 = @splat(self.mark);
        try jw.write(buf[0..self.len]);
    }
};

/// Appends lines `from` to `to` to `scope`: facts and reports of several kinds, of sizes drawn
/// from `r`, at times that mostly go on and sometimes go back. Line `odd`, if any, holds other
/// text.
fn writePadded(scope: *Scope, from: u64, to: u64, r: std.Random, odd: ?u64) !void {
    const kinds = [_][]const u8{ "tool_call", "model_call", "gap", "computer_note", "host_reached", "file_change" };
    var n = from;
    while (n <= to) : (n += 1) {
        const back: i64 = if (n % 13 == 0) 90 else 0;
        const time = t0 + (@as(i64, @intCast(n)) - back) * std.time.ns_per_s;
        const is: Is = if (n % 7 == 0) .report else .fact;
        const mark: u8 = if (odd != null and odd.? == n) 'y' else 'x';
        try scope.append(time, kinds[n % kinds.len], sourceOf(is), Padded{ .n = n, .len = r.uintLessThan(usize, 400), .mark = mark });
        if (n % 1000 == 0) try scope.commit();
    }
    try scope.commit();
}

/// Queries drawn from `r`, each read from the scope's blocks and from its files read whole: the
/// same pages, line for line.
fn expectSameReads(ops: *const sys.Sys, scope: *const Scope, r: std.Random) !void {
    return expectSameReadsWith(testing.allocator, ops, scope, r);
}

fn expectSameReadsWith(gpa: std.mem.Allocator, ops: *const sys.Sys, scope: *const Scope, r: std.Random) !void {
    const lines = scope.next_seq - 1;
    // The blocks hold every line, in order, each block in one segment.
    var seq: u64 = 1;
    for (scope.blocks.items) |b| {
        try testing.expectEqual(seq, b.seq);
        seq += b.lines;
    }
    try testing.expectEqual(scope.next_seq, seq);
    for (0..200) |_| {
        const span: i64 = @intCast(lines + 200);
        const q: Query = .{
            .since_ns = if (r.boolean()) t0 + r.intRangeAtMost(i64, -100, span) * std.time.ns_per_s else null,
            .until_ns = if (r.uintLessThan(u8, 3) == 0) t0 + r.intRangeAtMost(i64, -100, span) * std.time.ns_per_s else null,
            .kinds = if (r.uintLessThan(u8, 3) == 0) r.int(u64) else null,
            .is = switch (r.uintLessThan(u8, 3)) {
                0 => null,
                1 => .fact,
                else => .report,
            },
            .limit = if (r.boolean()) r.uintAtMost(u32, 300) else null,
            .after_seq = if (r.boolean()) r.uintAtMost(u64, lines + 2) else null,
            .byte_budget = if (r.boolean()) r.intRangeAtMost(usize, 1, 200_000) else null,
        };
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(gpa);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        const want_page = try queryWithSys(gpa, ops, scope.dirZ(), scope.computer, q, &want);
        const got_page = try scope.query(gpa, q, &got);
        testing.expectEqual(want_page, got_page) catch |err| {
            std.debug.print("query {any}\n", .{q});
            return err;
        };
        try testing.expectEqualStrings(want.items, got.items);
    }
}

test "a scope's reads from its blocks are the reads of its whole record, as it writes and after a start" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        // Segments of 200 KiB, of several blocks each.
        scope.segment_size_max = 200 << 10;
        try writePadded(&scope, 1, 1500, r, null);
        try expectSameReads(&ops, &scope, r);
        try writePadded(&scope, 1501, 3000, r, null);
        try expectSameReads(&ops, &scope, r);
        try testing.expect(scope.segment > 2 and scope.blocks.items.len > scope.segment);
    }
    // Started again: the blocks are made from the files.
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try expectSameReads(&ops, &scope, r);
    // A line read where a walk found it is the same line.
    const Last = struct {
        at: ?Located = null,
        fn take(l: *@This(), line: *const Line) QueryError!bool {
            if (line.at.seq == 1234) l.at = line.at;
            return line.at.seq < 1234;
        }
    };
    var last: Last = .{};
    try scope.walk(gpa, 1200, .{}, &last, Last.take);
    const bytes = try scope.readLine(gpa, last.at.?);
    defer gpa.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"seq\":1234,") != null);
    try sim.expectNoLeaks();
}

test "a block whose bytes changed or were cut is refused to its readers, and so is a record written again whole" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    sim.mkdirDurable("/forged");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(9);
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try writePadded(&scope, 1, 3000, prng.random(), null);
    const seg = "/rec/c1/000001.silorec";
    const good = try gpa.dupe(u8, sim.contents(seg).?);
    defer gpa.free(good);
    const page = struct {
        fn of(s: *const Scope, after: ?u64) QueryError!Page {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            return s.query(testing.allocator, .{ .after_seq = after, .limit = 10 }, &out);
        }
    }.of;
    // Where line 1500 is, read before any damage.
    const Find = struct {
        at: ?Located = null,
        fn take(f: *@This(), line: *const Line) QueryError!bool {
            f.at = line.at;
            return false;
        }
    };
    var find: Find = .{};
    try scope.walk(gpa, 1500, .{}, &find, Find.take);
    const at = find.at.?;

    // A byte of line 1500 changed: the pages that read its block are refused, and so is the
    // line read again; the first page, of another block, is handed out; `verify` finds it.
    const changed = try gpa.dupe(u8, good);
    defer gpa.free(changed);
    changed[at.offset + segment.frame_header_size + at.len - 3] ^= 1;
    sim.writeDurable(seg, changed);
    try testing.expectError(error.Damaged, page(&scope, 1499));
    try testing.expectError(error.Damaged, scope.readLine(gpa, at));
    _ = try page(&scope, null);
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);

    // The segment cut after line 2000: the last page is refused, the first handed out.
    var cut_at: Find = .{};
    sim.writeDurable(seg, good);
    try scope.walk(gpa, 2001, .{}, &cut_at, Find.take);
    sim.writeDurable(seg, good[0..@intCast(cut_at.at.?.offset)]);
    try testing.expectError(error.Damaged, page(&scope, 2990));
    _ = try page(&scope, null);

    // The same lines but line 1500, written again whole with a chain and a head of their own:
    // the files alone read as intact, and the scope, which holds the hashes it wrote, refuses
    // every page from line 1500 on.
    {
        var forged = try Scope.openWithSys(gpa, &ops, "/forged/c1", 1);
        defer forged.close();
        var again: std.Random.DefaultPrng = .init(9);
        try writePadded(&forged, 1, 3000, again.random(), 1500);
    }
    sim.writeDurable(seg, sim.contents("/forged/c1/000001.silorec").?);
    sim.writeDurable("/rec/c1/head", sim.contents("/forged/c1/head").?);
    try testing.expectEqual(Outcome.intact, (try verifyWithSys(gpa, &ops, "/rec/c1", 1)).outcome);
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    _ = try queryWithSys(gpa, &ops, "/rec/c1", 1, .{ .after_seq = 1499, .limit = 10 }, &whole);
    try testing.expectError(error.Damaged, page(&scope, 1499));
    try testing.expectError(error.Damaged, page(&scope, 2990));
    try testing.expectEqual(Outcome.damaged, (try scope.verify()).outcome);
    _ = try page(&scope, null);
    // Every file a read opened is closed, failed or not; the writer's own is closed here.
    scope.closeFd();
    try sim.expectNoLeaks();
}

/// A line's own fields: its number, and a text as long as the test needs, longer than a block.
const Long = struct {
    n: u64,
    text: []const u8,

    pub fn writeFields(self: Long, jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(self.n);
        try jw.objectField("text");
        try jw.write(self.text);
    }
};

/// The blocks of `scope` cover its lines in order, each in one segment, each frame right after
/// the one before: a block begins at a segment's first line, or once the one before it holds
/// `block_size` bytes.
fn expectBlocksWhole(scope: *const Scope) !void {
    var seq: u64 = 1;
    for (scope.blocks.items, 0..) |b, i| {
        try testing.expectEqual(seq, b.seq);
        try testing.expect(b.lines > 0 and b.len > 0);
        if (i == 0) {
            try testing.expectEqual(@as(u64, segment.header_size), b.offset);
        } else {
            const before = scope.blocks.items[i - 1];
            if (before.segment == b.segment) {
                try testing.expect(before.len >= block_size);
                try testing.expectEqual(before.offset + before.len, b.offset);
            } else {
                try testing.expect(b.segment > before.segment);
                try testing.expectEqual(@as(u64, segment.header_size), b.offset);
            }
        }
        seq += b.lines;
    }
    try testing.expectEqual(scope.next_seq, seq);
    if (scope.blocks.items.len > 0) {
        const last = scope.blocks.items[scope.blocks.items.len - 1];
        try testing.expectEqual(scope.head_segment, last.segment);
        if (last.segment == scope.segment) try testing.expectEqual(scope.size, last.offset + last.len);
    }
}

test "lines longer than a block, up to the longest a line may be, read from the blocks as from the files" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    // The text of the longest line, less what every line carries around it.
    const text = try gpa.alloc(u8, segment.line_size_max - 512);
    defer gpa.free(text);
    @memset(text, 'z');
    // Lines of a few bytes, one byte less than a block, one byte more, several blocks, and the
    // longest a line may be, which a segment of its own holds.
    const sizes = [_]usize{ 10, block_size - 300, block_size + 1, 3 * block_size, 300, 40, text.len, 10, block_size, 2 * block_size + 7, 50, text.len, 20, 30, block_size - 1 };
    {
        var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
        defer scope.close();
        // A segment ends a little after the longest line: a block may end where its segment does.
        scope.segment_size_max = segment.line_size_max + 4096;
        for (0..3) |round| for (sizes, 0..) |len, i| {
            const n = scope.next_seq;
            const is: Is = if (n % 5 == 0) .report else .fact;
            try scope.append(t0 + @as(i64, @intCast(n)) * std.time.ns_per_s, "tool_call", sourceOf(is), Long{ .n = n, .text = text[0..len] });
            if ((round + i) % 4 == 0) try scope.commit();
        };
        try scope.commit();
        try testing.expect(scope.segment >= 4);
        try expectBlocksWhole(&scope);
        try expectSameReads(&ops, &scope, r);
    }
    // Started again: the blocks made from the files are the blocks written.
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try expectBlocksWhole(&scope);
    try expectSameReads(&ops, &scope, r);
    try sim.expectNoLeaks();
}

test "a byte changed in one block refuses the reads of that block alone: the blocks before and after it read" {
    const gpa = testing.allocator;
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var prng: std.Random.DefaultPrng = .init(13);
    var scope = try Scope.openWithSys(gpa, &ops, "/rec/c1", 1);
    defer scope.close();
    try writePadded(&scope, 1, 3000, prng.random(), null);
    const blocks = scope.blocks.items;
    try testing.expect(blocks.len >= 5);
    const seg = "/rec/c1/000001.silorec";
    const good = try gpa.dupe(u8, sim.contents(seg).?);
    defer gpa.free(good);
    const Count = struct {
        upto: u64,
        lines: u64 = 0,
        fn take(c: *@This(), line: *const Line) QueryError!bool {
            c.lines += 1;
            return line.at.seq < c.upto;
        }
    };
    for ([_]usize{ 1, blocks.len / 2, blocks.len - 2 }) |k| {
        const before = blocks[k - 1];
        const hit = blocks[k];
        const after = blocks[k + 1];
        const changed = try gpa.dupe(u8, good);
        defer gpa.free(changed);
        changed[@intCast(hit.offset + hit.len / 2)] ^= 0x20;
        sim.writeDurable(seg, changed);
        // Block k - 1 read to its last line, which reads no byte of block k.
        var first: Count = .{ .upto = before.seq + before.lines - 1 };
        try scope.walk(gpa, before.seq, .{}, &first, Count.take);
        try testing.expectEqual(before.lines, first.lines);
        // Block k, from any of its lines.
        var none: Count = .{ .upto = std.math.maxInt(u64) };
        try testing.expectError(error.Damaged, scope.walk(gpa, hit.seq, .{}, &none, Count.take));
        try testing.expectError(error.Damaged, scope.walk(gpa, hit.seq + hit.lines - 1, .{}, &none, Count.take));
        try testing.expectEqual(@as(u64, 0), none.lines);
        // Block k + 1 to the record's end, and a page of it.
        var rest: Count = .{ .upto = std.math.maxInt(u64) };
        try scope.walk(gpa, after.seq, .{}, &rest, Count.take);
        try testing.expectEqual(scope.next_seq - after.seq, rest.lines);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const page = try scope.query(gpa, .{ .after_seq = after.seq - 1, .limit = 5 }, &out);
        try testing.expectEqual(@as(u64, 5), page.lines);
        try testing.expectError(error.Damaged, scope.query(gpa, .{ .after_seq = hit.seq, .limit = 1 }, &out));
    }
    sim.writeDurable(seg, good);
    scope.closeFd();
    try sim.expectNoLeaks();
}

test "after a failure or a crash at any call, the blocks a start makes, and the lines written after it, read as the files do" {
    const total = (try cleanRun()).calls;
    const effects = std.enums.values(io.sim_sys.Effect);
    const total_tasks: usize = @intCast(total * effects.len);
    const workers_max = 8;
    const cpus = std.Thread.getCpuCount() catch 1;
    const n_workers = @min(workers_max, @min(@max(total_tasks, 1), @max(cpus, 1)));
    var next_task: std.atomic.Value(usize) = .init(0);
    var stop_at: std.atomic.Value(usize) = .init(std.math.maxInt(usize));

    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        local_runs: u64 = 0,
        fail_idx: usize = std.math.maxInt(usize),
        fail_k: u64 = 0,
        fail_effect: io.sim_sys.Effect = .fail,
        fail_phase: enum { none, start, after } = .none,
        err: ?anyerror = null,

        fn run(self: *@This(), task_count: usize, next: *std.atomic.Value(usize), stop_flag: *std.atomic.Value(usize)) void {
            const gpa = self.dbg.allocator();
            while (true) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= task_count or idx >= stop_flag.load(.acquire)) return;
                const k: u64 = @intCast(idx / effects.len + 1);
                const effect = effects[idx % effects.len];
                // Independent deterministic per-case seed (idx 0 starts at 17) so parallel workers
                // never share PRNG state while each `(k, effect)` stays reproducible.
                var prng: std.Random.DefaultPrng = .init(17 +% @as(u64, @intCast(idx)) *% 0x9e3779b97f4a7c15);
                const r = prng.random();
                var sim: SimSys = .init(gpa, .{ .seed = 3 *% 104_729 +% k });
                defer sim.deinit();
                sim.mkdirDurable("/rec");
                sim.fault = .{ .at = k, .effect = effect };
                const ops = sim.ops();
                var w: Writer = .{};
                if (w.runWith(gpa, &ops)) |_| {} else |err| switch (err) {
                    error.WriteFailed, error.ReadFailed => {},
                    else => {
                        self.err = err;
                        self.fail_idx = idx;
                        _ = stop_flag.fetchMin(idx, .acq_rel);
                        return;
                    },
                }
                sim.restart();
                var scope = Scope.openWithSys(gpa, &ops, "/rec/c1", 1) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                defer scope.close();
                scope.segment_size_max = Writer.segment_size;
                expectBlocksWhole(&scope) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    self.fail_k = k;
                    self.fail_effect = effect;
                    self.fail_phase = .start;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                expectSameReadsWith(gpa, &ops, &scope, r) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                // Lines written after the start follow the last line it kept, in its block or the next,
                // across a segment's end.
                for (0..4) |_| {
                    const n = scope.next_seq;
                    scope.append(t0 + @as(i64, @intCast(n)), "gap", .{ .outside_fact = .recorder }, Numbered{ .n = n }) catch |err| {
                        self.err = err;
                        self.fail_idx = idx;
                        _ = stop_flag.fetchMin(idx, .acq_rel);
                        return;
                    };
                }
                scope.commit() catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                expectBlocksWhole(&scope) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    self.fail_k = k;
                    self.fail_effect = effect;
                    self.fail_phase = .after;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                expectSameReadsWith(gpa, &ops, &scope, r) catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                scope.closeFd();
                sim.expectNoLeaks() catch |err| {
                    self.err = err;
                    self.fail_idx = idx;
                    _ = stop_flag.fetchMin(idx, .acq_rel);
                    return;
                };
                self.local_runs += 1;
            }
        }
    };
    var states: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], total_tasks, &next_task, &stop_at }) catch null;
    }
    states[0].run(total_tasks, &next_task, &stop_at);
    for (threads) |maybe_t| if (maybe_t) |t| t.join();
    var leaked = false;
    for (states[0..n_workers]) |*s| {
        if (s.dbg.deinit() == .leak) leaked = true;
    }
    var runs: u64 = 0;
    var best_idx: usize = std.math.maxInt(usize);
    var best_worker: ?usize = null;
    for (states[0..n_workers], 0..) |*s, i| {
        runs += s.local_runs;
        if (s.err != null and s.fail_idx < best_idx) {
            best_idx = s.fail_idx;
            best_worker = i;
        }
    }
    if (best_worker) |bi| {
        const s = &states[bi];
        switch (s.fail_phase) {
            .start => std.debug.print("call {d} {t}: the blocks of a start\n", .{ s.fail_k, s.fail_effect }),
            .after => std.debug.print("call {d} {t}: the blocks of lines written after a start\n", .{ s.fail_k, s.fail_effect }),
            .none => {},
        }
        return s.err.?;
    }
    for (states[0..n_workers]) |*s| {
        if (s.err) |err| return err;
    }
    if (leaked) return error.MemoryLeak;
    try testing.expectEqual(total * std.enums.values(io.sim_sys.Effect).len, runs);
}

test "the source alone makes a line a fact or a report, and a source inside the computer is written as one" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    sim.mkdirDurable("/rec");
    const ops = sim.ops();
    var scope = try Scope.openWithSys(testing.allocator, &ops, "/rec/c1", 1);
    defer scope.close();
    const sources = [_]Source{
        .{ .engine_event = .{ .seq = 1, .history = 7 } },
        .{ .outside_fact = .boundary },
        .{ .outside_fact = .disk_tap },
        .{ .outside_fact = .comparer },
        .{ .outside_fact = .recorder },
        .{ .inside_report = .kernel_ring },
        .{ .inside_report = .probe },
        .{ .inside_report = .cli_report },
    };
    for (sources, 1..) |source, n| try scope.append(t0 + @as(i64, @intCast(n)), "tool_call", source, Numbered{ .n = n });
    try scope.commit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{}, &out);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var it = std.mem.splitScalar(u8, out.items, '\n');
    for (sources) |source| {
        const l = it.next().?;
        const lh = try segment.parseLineHead(arena.allocator(), l);
        try testing.expectEqualStrings(@tagName(source.is()), lh.is);
        try testing.expectEqual(source.lineVersion(), lh.v);
        switch (source) {
            .engine_event => try testing.expect(lh.source.engine_event != null),
            .outside_fact => |who| {
                try testing.expectEqualStrings(@tagName(who), lh.source.outside.?);
                try testing.expect(lh.source.inside == null);
            },
            .inside_report => |who| {
                // A program inside is never named as outside the computer.
                try testing.expectEqualStrings(@tagName(who), lh.source.inside.?);
                try testing.expect(lh.source.outside == null);
            },
        }
    }
    // A query for facts hands out no line from inside, and one for reports only those.
    out.clearRetainingCapacity();
    const facts = try queryWithSys(testing.allocator, &ops, "/rec/c1", 1, .{ .is = .fact }, &out);
    try testing.expectEqual(@as(u64, 5), facts.lines);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"inside\"") == null);
}
