//! Reads WebSocket frames as they pass, and hands on the bytes of each message.
//!
//! OpenAI's Responses format also travels over a WebSocket: the program sends
//! `response.create` messages and the host answers with the events of a stream, one JSON
//! document per text message. The boundary forwards every frame as it came. This reader only
//! follows the framing, to read the messages: it takes a frame's header, unmasks a copy of what
//! the program sent, joins the frames of one message, and steps over control frames, which may
//! come between them. A frame that breaks the format stops the reading, and the bytes still pass.

const std = @import("std");

pub const Error = error{
    /// A reserved opcode, or reserved bits with no extension that uses them.
    BadFrame,
    /// A control frame longer than 125 bytes, or cut in several frames.
    BadControlFrame,
    /// A continuation with no message under way, or a new message inside another.
    BadSequence,
};

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,
};

pub const Reader = struct {
    state: State = .header,
    header: [14]u8 = undefined,
    header_len: u8 = 0,
    remaining: u64 = 0,
    control: bool = false,
    fin: bool = false,
    masked: bool = false,
    mask: [4]u8 = undefined,
    mask_at: u2 = 0,
    /// The message under way: whether one is, whether it is text, and whether its first frame
    /// marked it as compressed (`permessage-deflate`).
    in_message: bool = false,
    text: bool = false,
    compressed: bool = false,
    failed: ?Error = null,

    const State = enum { header, payload };

    /// How many bytes the header takes, once its first two are known.
    fn headerLen(b1: u8) u8 {
        const len7 = b1 & 0x7f;
        const ext: u8 = if (len7 == 126) 2 else if (len7 == 127) 8 else 0;
        const mask: u8 = if (b1 & 0x80 != 0) 4 else 0;
        return 2 + ext + mask;
    }

    /// Takes the next bytes of one direction of the connection. Calls, for text and binary
    /// messages:
    ///
    /// - `sink.message(bytes, info)`: bytes of the message under way, unmasked;
    /// - `sink.messageEnd(info)`: its last frame ended.
    pub fn feed(r: *Reader, bytes: []const u8, sink: anytype) Error!void {
        if (r.failed) |err| return err;
        r.run(bytes, sink) catch |err| {
            r.failed = err;
            return err;
        };
    }

    pub const Info = struct { text: bool, compressed: bool };

    fn run(r: *Reader, bytes: []const u8, sink: anytype) Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            switch (r.state) {
                .header => {
                    const need: usize = if (r.header_len < 2) 2 else headerLen(r.header[1]);
                    const take = @min(bytes.len - i, need - r.header_len);
                    @memcpy(r.header[r.header_len..][0..take], bytes[i..][0..take]);
                    r.header_len += @intCast(take);
                    i += take;
                    if (r.header_len < 2 or r.header_len < headerLen(r.header[1])) continue;
                    try r.startFrame(sink);
                },
                .payload => {
                    const n: usize = @intCast(@min(bytes.len - i, r.remaining));
                    if (!r.control) {
                        const info: Info = .{ .text = r.text, .compressed = r.compressed };
                        if (r.masked) {
                            var buf: [4096]u8 = undefined;
                            var done: usize = 0;
                            while (done < n) {
                                const m = @min(buf.len, n - done);
                                for (bytes[i + done ..][0..m], buf[0..m]) |b, *o| {
                                    o.* = b ^ r.mask[r.mask_at];
                                    r.mask_at +%= 1;
                                }
                                sink.message(buf[0..m], info);
                                done += m;
                            }
                        } else {
                            sink.message(bytes[i..][0..n], info);
                        }
                    }
                    i += n;
                    r.remaining -= n;
                    if (r.remaining == 0) r.endFrame(sink);
                },
            }
        }
    }

    fn startFrame(r: *Reader, sink: anytype) Error!void {
        const b0 = r.header[0];
        const b1 = r.header[1];
        r.header_len = 0;
        const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0))));
        r.fin = b0 & 0x80 != 0;
        const rsv1 = b0 & 0x40 != 0;
        if (b0 & 0x30 != 0) return error.BadFrame;
        r.masked = b1 & 0x80 != 0;
        const len7 = b1 & 0x7f;
        var at: usize = 2;
        r.remaining = switch (len7) {
            126 => blk: {
                at = 4;
                break :blk std.mem.readInt(u16, r.header[2..4], .big);
            },
            127 => blk: {
                at = 10;
                const n = std.mem.readInt(u64, r.header[2..10], .big);
                if (n >> 63 != 0) return error.BadFrame;
                break :blk n;
            },
            else => len7,
        };
        if (r.masked) {
            @memcpy(&r.mask, r.header[at..][0..4]);
            r.mask_at = 0;
        }
        switch (opcode) {
            .close, .ping, .pong => {
                if (!r.fin or len7 > 125 or rsv1) return error.BadControlFrame;
                r.control = true;
            },
            .text, .binary => {
                if (r.in_message) return error.BadSequence;
                r.control = false;
                r.in_message = true;
                r.text = switch (opcode) {
                    .text => true,
                    else => false,
                };
                r.compressed = rsv1;
            },
            .continuation => {
                if (!r.in_message or rsv1) return error.BadSequence;
                r.control = false;
            },
            _ => return error.BadFrame,
        }
        r.state = .payload;
        if (r.remaining == 0) r.endFrame(sink);
    }

    fn endFrame(r: *Reader, sink: anytype) void {
        r.state = .header;
        if (r.control) return;
        if (r.fin) {
            r.in_message = false;
            sink.messageEnd(Info{ .text = r.text, .compressed = r.compressed });
        }
    }
};

/// Splits what a host sends after `101` into frame headers, the payload of text and binary
/// messages, and control frames, so that the payloads can be searched and changed in place
/// (`secret-values`: every byte a host sends after a request that carried a value). A host's
/// frames are never masked, so a value replaced in a payload keeps the frame's length.
///
/// What cannot be searched as it is, is refused: a masked frame (which a host must not send),
/// any reserved bit (a compressed message, `permessage-deflate`, is not decoded here), a control
/// frame longer than 125 bytes or cut in several frames, a reserved opcode.
pub const Splitter = struct {
    state: enum { header, payload } = .header,
    header: [14]u8 = undefined,
    header_len: u8 = 0,
    remaining: u64 = 0,
    control: bool = false,
    in_message: bool = false,

    pub const SplitError = Error || error{
        /// A frame from the host with a mask, or a reserved bit set.
        MaskedByHost,
        CompressedNotRead,
    };

    pub const Kind = enum {
        /// Header bytes taken, the header not whole yet: nothing to hand on.
        partial,
        /// The header is whole: `s.header[0..s.header_len]`, before the next call.
        header,
        /// Bytes of the payload of a text or binary message.
        data,
        /// Bytes of the payload of a control frame; `end` says whether the frame ended.
        control,
    };

    pub const Seg = struct { kind: Kind, len: usize, end: bool = false };

    /// The next segment at the start of `in`, which is not empty.
    pub fn next(s: *Splitter, in: []const u8) SplitError!Seg {
        switch (s.state) {
            .header => {
                if (s.header_len >= 2 and s.header_len == Reader.headerLen(s.header[1])) s.header_len = 0;
                const need: usize = if (s.header_len < 2) 2 else Reader.headerLen(s.header[1]);
                const take = @min(in.len, need - s.header_len);
                @memcpy(s.header[s.header_len..][0..take], in[0..take]);
                s.header_len += @intCast(take);
                // Refused as soon as the first two bytes say so.
                if (s.header_len >= 2) {
                    if (s.header[1] & 0x80 != 0) return error.MaskedByHost;
                    if (s.header[0] & 0x40 != 0) return error.CompressedNotRead;
                    if (s.header[0] & 0x30 != 0) return error.BadFrame;
                }
                if (s.header_len < 2 or s.header_len < Reader.headerLen(s.header[1])) return .{ .kind = .partial, .len = take };
                try s.start();
                return .{ .kind = .header, .len = take, .end = s.remaining == 0 };
            },
            .payload => {
                const n: usize = @intCast(@min(in.len, s.remaining));
                s.remaining -= n;
                const end = s.remaining == 0;
                if (end) s.state = .header;
                return .{ .kind = if (s.control) .control else .data, .len = n, .end = end };
            },
        }
    }

    fn start(s: *Splitter) SplitError!void {
        const b0 = s.header[0];
        const b1 = s.header[1];
        if (b1 & 0x80 != 0) return error.MaskedByHost;
        if (b0 & 0x40 != 0) return error.CompressedNotRead;
        if (b0 & 0x30 != 0) return error.BadFrame;
        const fin = b0 & 0x80 != 0;
        const len7 = b1 & 0x7f;
        s.remaining = switch (len7) {
            126 => std.mem.readInt(u16, s.header[2..4], .big),
            127 => blk: {
                const n = std.mem.readInt(u64, s.header[2..10], .big);
                if (n >> 63 != 0) return error.BadFrame;
                break :blk n;
            },
            else => len7,
        };
        const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0))));
        switch (opcode) {
            .close, .ping, .pong => {
                if (!fin or len7 > 125) return error.BadControlFrame;
                s.control = true;
            },
            .text, .binary => {
                if (s.in_message) return error.BadSequence;
                s.control = false;
                s.in_message = !fin;
            },
            .continuation => {
                if (!s.in_message) return error.BadSequence;
                s.control = false;
                s.in_message = !fin;
            },
            _ => return error.BadFrame,
        }
        s.state = if (s.remaining == 0) .header else .payload;
    }
};

const testing = std.testing;

/// Writes one frame, for tests and for the stand-in host.
pub fn writeFrame(out: *std.ArrayList(u8), gpa: std.mem.Allocator, opcode: Opcode, fin: bool, rsv1: bool, mask: ?[4]u8, payload: []const u8) !void {
    var b0: u8 = @backingInt(opcode);
    if (fin) b0 |= 0x80;
    if (rsv1) b0 |= 0x40;
    try out.append(gpa, b0);
    const m: u8 = if (mask != null) 0x80 else 0;
    if (payload.len < 126) {
        try out.append(gpa, m | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 0xffff) {
        try out.append(gpa, m | 126);
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(payload.len), .big);
        try out.appendSlice(gpa, &len);
    } else {
        try out.append(gpa, m | 127);
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, payload.len, .big);
        try out.appendSlice(gpa, &len);
    }
    if (mask) |key| {
        try out.appendSlice(gpa, &key);
        for (payload, 0..) |b, i| try out.append(gpa, b ^ key[i % 4]);
    } else {
        try out.appendSlice(gpa, payload);
    }
}

const Collect = struct {
    out: std.ArrayList(u8) = .empty,

    failed: bool = false,

    pub fn message(c: *Collect, bytes: []const u8, info: Reader.Info) void {
        _ = info;
        c.out.appendSlice(testing.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
    pub fn messageEnd(c: *Collect, info: Reader.Info) void {
        c.out.appendSlice(testing.allocator, if (info.compressed) "|z|" else if (info.text) "|t|" else "|b|") catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
};

test "messages in one frame or several, masked or not, with control frames between" {
    const gpa = testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    const big: [70000]u8 = @splat('x');
    try writeFrame(&wire, gpa, .text, true, false, .{ 1, 2, 3, 4 }, "{\"type\":\"response.create\"}");
    try writeFrame(&wire, gpa, .text, false, false, null, "{\"type\":");
    try writeFrame(&wire, gpa, .ping, true, false, null, "p");
    try writeFrame(&wire, gpa, .continuation, false, false, null, "\"response.");
    try writeFrame(&wire, gpa, .continuation, true, false, null, "completed\"}");
    try writeFrame(&wire, gpa, .binary, true, false, .{ 9, 8, 7, 6 }, &big);
    try writeFrame(&wire, gpa, .text, true, true, null, "deflated");
    try writeFrame(&wire, gpa, .text, true, false, null, "");
    try writeFrame(&wire, gpa, .close, true, false, null, "\x03\xe8");

    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    try want.appendSlice(gpa, "{\"type\":\"response.create\"}|t|{\"type\":\"response.completed\"}|t|");
    try want.appendSlice(gpa, &big);
    try want.appendSlice(gpa, "|b|deflated|z||t|");

    var prng = std.Random.DefaultPrng.init(81);
    const rnd = prng.random();
    for (0..40) |round| {
        var c: Collect = .{};
        defer c.out.deinit(gpa);
        var r: Reader = .{};
        var at: usize = 0;
        while (at < wire.items.len) {
            const n = if (round == 0) wire.items.len else @min(wire.items.len - at, 1 + rnd.uintLessThan(usize, 900));
            try r.feed(wire.items[at..][0..n], &c);
            at += n;
        }
        try testing.expectEqualSlices(u8, want.items, c.out.items);
    }
}

test "frames that break the format stop the reading" {
    const gpa = testing.allocator;
    const cases = [_]struct { []const u8, Error }{
        .{ "\x83\x00", error.BadFrame },
        .{ "\x91\x00", error.BadFrame },
        .{ "\x09\x00", error.BadControlFrame },
        .{ "\x89\x7e\x00\x7e", error.BadControlFrame },
        .{ "\x80\x00", error.BadSequence },
        .{ "\x01\x00\x01\x00", error.BadSequence },
        .{ "\x81\x7f\x80\x00\x00\x00\x00\x00\x00\x00", error.BadFrame },
    };
    for (cases) |case| {
        var c: Collect = .{};
        defer c.out.deinit(gpa);
        var r: Reader = .{};
        try testing.expectError(case[1], r.feed(case[0], &c));
        // Once stopped, it stays stopped.
        try testing.expectError(case[1], r.feed("\x81\x00", &c));
    }
}

test "the splitter: fragments, a control frame between them, and what it refuses" {
    // "abc" in two fragments with a ping between, then a close.
    const wire = "\x01\x02ab" ++ "\x89\x02pp" ++ "\x80\x01c" ++ "\x88\x00";
    var s: Splitter = .{};
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    var control: std.ArrayList(u8) = .empty;
    defer control.deinit(testing.allocator);
    var headers: usize = 0;
    for (0..wire.len) |i| {
        // One byte at a time: every header split.
        const seg = try s.next(wire[i..][0..1]);
        switch (seg.kind) {
            .partial => {},
            .header => headers += 1,
            .data => try data.appendSlice(testing.allocator, wire[i..][0..seg.len]),
            .control => try control.appendSlice(testing.allocator, wire[i..][0..seg.len]),
        }
    }
    try testing.expectEqual(@as(usize, 4), headers);
    try testing.expectEqualStrings("abc", data.items);
    try testing.expectEqualStrings("pp", control.items);
    var masked: Splitter = .{};
    try testing.expectError(error.MaskedByHost, masked.next("\x81\x81\x00\x00\x00\x00a"));
    var rsv: Splitter = .{};
    try testing.expectError(error.CompressedNotRead, rsv.next("\xc1\x01a"));
    var long_ping: Splitter = .{};
    try testing.expectError(error.BadControlFrame, splitAll(&long_ping, "\x89\x7e\x00\x80"));
    var cont: Splitter = .{};
    try testing.expectError(error.BadSequence, splitAll(&cont, "\x80\x01a"));
}

fn splitAll(s: *Splitter, bytes: []const u8) Splitter.SplitError!void {
    var rest = bytes;
    while (rest.len > 0) rest = rest[(try s.next(rest)).len..];
}
