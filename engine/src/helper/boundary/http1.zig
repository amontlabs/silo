//! A strict reader of HTTP/1.1 heads and body framing, for the connections the boundary ends
//! (`ending-the-encrypted-connection`).
//!
//! The boundary reads a request, and the host reads it again. Whatever the two could read
//! differently is a way to pass a request unread, or to get a secret swapped into a request the
//! host takes for another. So this reader takes one spelling of each thing and refuses the rest:
//! lines end in CRLF, nothing is folded, a name is followed at once by its colon, a body has one
//! length written in digits or is chunked and never both, and each request names the host of the
//! connection, once. What it refuses has a name, for the record.
//!
//! Nothing is allocated. A head is read in place, and what is found in it is kept as offsets.

const std = @import("std");

pub const head_max = 64 * 1024;
pub const headers_max = 128;
pub const trailer_max = 8 * 1024;
/// The largest chunk read: 2^40 bytes, a terabyte.
pub const chunk_max: u64 = 1 << 40;

pub const Span = struct {
    start: u32,
    end: u32,

    pub fn of(s: Span, bytes: []const u8) []const u8 {
        return bytes[s.start..s.end];
    }
    pub fn len(s: Span) usize {
        return s.end - s.start;
    }
};

pub const Header = struct {
    name: Span,
    value: Span,
};

/// Why a head is refused. Each is one fact for the record.
pub const Refusal = error{
    HeadTooLarge,
    BareLineFeed,
    BareCarriageReturn,
    ControlCharacter,
    BadRequestLine,
    BadStatusLine,
    BadMethod,
    BadTarget,
    TargetNotOriginForm,
    BadVersion,
    BadHeaderName,
    SpaceBeforeColon,
    FoldedLine,
    BadHeaderValue,
    TooManyHeaders,
    NoHost,
    TwoHosts,
    BadHost,
    HostDiffers,
    TwoContentLengths,
    BadContentLength,
    TwoTransferEncodings,
    /// A second `Content-Encoding` or `Content-Type`: RFC 9110 joins them into one list, which a
    /// program reads as every coding in it, where a reader that keeps one reads another body.
    TwoContentEncodings,
    TwoContentTypes,
    BadTransferEncoding,
    LengthAndChunked,
    AmbiguousFramingName,
};

pub const ChunkError = error{
    BadChunkSize,
    ChunkExtension,
    BadChunkEnding,
    TrailerTooLarge,
    BadTrailer,
};

pub fn refusalName(err: anyerror) []const u8 {
    return switch (err) {
        error.HeadTooLarge => "head-too-large",
        error.BareLineFeed => "bare-line-feed",
        error.BareCarriageReturn => "bare-carriage-return",
        error.ControlCharacter => "control-character",
        error.BadRequestLine => "bad-request-line",
        error.BadStatusLine => "bad-status-line",
        error.BadMethod => "bad-method",
        error.BadTarget => "bad-target",
        error.TargetNotOriginForm => "target-not-origin-form",
        error.BadVersion => "bad-version",
        error.BadHeaderName => "bad-header-name",
        error.SpaceBeforeColon => "space-before-colon",
        error.FoldedLine => "folded-line",
        error.BadHeaderValue => "bad-header-value",
        error.TooManyHeaders => "too-many-headers",
        error.NoHost => "no-host",
        error.TwoHosts => "two-hosts",
        error.BadHost => "bad-host",
        error.HostDiffers => "host-differs",
        error.TwoContentLengths => "two-content-lengths",
        error.BadContentLength => "bad-content-length",
        error.TwoTransferEncodings => "two-transfer-encodings",
        error.TwoContentEncodings => "two-content-encodings",
        error.TwoContentTypes => "two-content-types",
        error.BadTransferEncoding => "bad-transfer-encoding",
        error.LengthAndChunked => "length-and-chunked",
        error.AmbiguousFramingName => "ambiguous-framing-name",
        error.BadChunkSize => "bad-chunk-size",
        error.ChunkExtension => "chunk-extension",
        error.BadChunkEnding => "bad-chunk-ending",
        error.TrailerTooLarge => "trailer-too-large",
        error.BadTrailer => "bad-trailer",
        else => "unreadable",
    };
}

/// Where a head ends in `buf`: the index after its empty line, or null when more bytes are needed.
pub fn headEnd(buf: []const u8) Refusal!?usize {
    if (std.mem.find(u8, buf, "\r\n\r\n")) |i| {
        if (i + 4 > head_max) return error.HeadTooLarge;
        return i + 4;
    }
    if (buf.len >= head_max) return error.HeadTooLarge;
    return null;
}

fn isTchar(c: u8) bool {
    return switch (c) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        '0'...'9', 'A'...'Z', 'a'...'z' => true,
        else => false,
    };
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (lower(x) != lower(y)) return false;
    }
    return true;
}

/// Whether `name` is `canonical` once `_` is read as `-`, which some servers do, and is not
/// written exactly so. Such a name is a second spelling of a header that frames the message.
fn isUnderscoreSpelling(name: []const u8, canonical: []const u8) bool {
    if (name.len != canonical.len) return false;
    var differs = false;
    for (name, canonical) |x, y| {
        const c = lower(x);
        if (c == y) continue;
        if (c == '_' and y == '-') {
            differs = true;
            continue;
        }
        return false;
    }
    return differs;
}

pub const BodyKind = union(enum) {
    none,
    length: u64,
    chunked,
    /// A reply with no length: it ends when the host closes.
    until_close,
};

/// The header lines of a head, read strictly. `lines` starts after the first line and ends with
/// the empty line.
const Fields = struct {
    headers: [headers_max]Header = undefined,
    count: usize = 0,
    host: ?Span = null,
    content_length: ?u64 = null,
    chunked: bool = false,
    content_encoding: ?Span = null,
    content_type: ?Span = null,
    connection_close: bool = false,
    upgrade_websocket: bool = false,
    expect_continue: bool = false,

    fn parse(f: *Fields, head: []const u8, first_line_end: usize) Refusal!void {
        var at = first_line_end;
        var seen_te = false;
        while (true) {
            if (at + 2 > head.len) return error.BadHeaderValue;
            if (head[at] == '\r' and head[at + 1] == '\n') {
                // The empty line: the head ends here, and nothing follows it in `head`.
                if (at + 2 != head.len) return error.BadHeaderValue;
                break;
            }
            if (head[at] == ' ' or head[at] == '\t') return error.FoldedLine;
            const line_end = std.mem.findPos(u8, head, at, "\r\n") orelse return error.BadHeaderValue;
            const line = head[at..line_end];
            const colon = std.mem.findScalar(u8, line, ':') orelse return error.BadHeaderName;
            const name = line[0..colon];
            if (name.len == 0) return error.BadHeaderName;
            if (name[name.len - 1] == ' ' or name[name.len - 1] == '\t') return error.SpaceBeforeColon;
            for (name) |c| {
                if (!isTchar(c)) return error.BadHeaderName;
            }
            var vs = colon + 1;
            var ve = line.len;
            while (vs < ve and (line[vs] == ' ' or line[vs] == '\t')) vs += 1;
            while (ve > vs and (line[ve - 1] == ' ' or line[ve - 1] == '\t')) ve -= 1;
            for (line[vs..ve]) |c| {
                switch (c) {
                    '\n' => return error.BareLineFeed,
                    '\r' => return error.BareCarriageReturn,
                    '\t', ' '...0x7e, 0x80...0xff => {},
                    else => return error.ControlCharacter,
                }
            }
            if (f.count == headers_max) return error.TooManyHeaders;
            const value: Span = .{ .start = @intCast(at + vs), .end = @intCast(at + ve) };
            f.headers[f.count] = .{ .name = .{ .start = @intCast(at), .end = @intCast(at + colon) }, .value = value };
            f.count += 1;
            const v = line[vs..ve];

            if (eqlIgnoreCase(name, "host")) {
                if (f.host != null) return error.TwoHosts;
                f.host = value;
            } else if (eqlIgnoreCase(name, "content-length")) {
                if (f.content_length != null) return error.TwoContentLengths;
                if (v.len == 0 or v.len > 18) return error.BadContentLength;
                var n: u64 = 0;
                for (v) |c| {
                    if (c < '0' or c > '9') return error.BadContentLength;
                    n = n * 10 + (c - '0');
                }
                f.content_length = n;
            } else if (eqlIgnoreCase(name, "transfer-encoding")) {
                if (seen_te) return error.TwoTransferEncodings;
                seen_te = true;
                if (!eqlIgnoreCase(v, "chunked")) return error.BadTransferEncoding;
                f.chunked = true;
            } else if (isUnderscoreSpelling(name, "content-length") or isUnderscoreSpelling(name, "transfer-encoding") or isUnderscoreSpelling(name, "host")) {
                return error.AmbiguousFramingName;
            } else if (eqlIgnoreCase(name, "content-encoding")) {
                if (f.content_encoding != null) return error.TwoContentEncodings;
                f.content_encoding = value;
            } else if (eqlIgnoreCase(name, "content-type")) {
                if (f.content_type != null) return error.TwoContentTypes;
                f.content_type = value;
            } else if (eqlIgnoreCase(name, "connection")) {
                var it = std.mem.tokenizeAny(u8, v, ", \t");
                while (it.next()) |token| {
                    if (eqlIgnoreCase(token, "close")) f.connection_close = true;
                }
            } else if (eqlIgnoreCase(name, "upgrade")) {
                if (eqlIgnoreCase(v, "websocket")) f.upgrade_websocket = true;
            } else if (eqlIgnoreCase(name, "expect")) {
                if (eqlIgnoreCase(v, "100-continue")) f.expect_continue = true;
            }
            at = line_end + 2;
        }
        if (f.content_length != null and f.chunked) return error.LengthAndChunked;
    }
};

/// Checks that no line of the head ends in anything but CRLF, and finds the first line's end.
fn firstLine(head: []const u8) Refusal!usize {
    if (head.len > head_max) return error.HeadTooLarge;
    for (head, 0..) |c, i| {
        if (c == '\n' and (i == 0 or head[i - 1] != '\r')) return error.BareLineFeed;
        if (c == '\r' and (i + 1 >= head.len or head[i + 1] != '\n')) return error.BareCarriageReturn;
    }
    const end = std.mem.find(u8, head, "\r\n") orelse return error.BadRequestLine;
    return end;
}

pub const Request = struct {
    method: Span,
    /// The whole target, and its two parts: the path, and the query without its `?`.
    target: Span,
    path: Span,
    query: ?Span,
    fields: Fields,
    body: BodyKind,

    pub fn headers(r: *const Request) []const Header {
        return r.fields.headers[0..r.fields.count];
    }

    /// Reads a request head, `head`, which ends with its empty line. `host` and `port` are those
    /// of the connection: the name the program gave in the TLS handshake.
    pub fn parse(r: *Request, head: []const u8, host: []const u8, port: u16) Refusal!void {
        const line_end = try firstLine(head);
        const line = head[0..line_end];
        // The method ends at the first space and the version starts after the last: a target with
        // a space in it is then read whole, and refused.
        const sp1 = std.mem.findScalar(u8, line, ' ') orelse return error.BadRequestLine;
        const sp2 = std.mem.findScalarLast(u8, line, ' ') orelse return error.BadRequestLine;
        if (sp1 == sp2) return error.BadRequestLine;
        const method = line[0..sp1];
        const target = line[sp1 + 1 .. sp2];
        const version = line[sp2 + 1 ..];
        if (method.len == 0 or method.len > 32) return error.BadMethod;
        for (method) |c| {
            if (!isTchar(c)) return error.BadMethod;
        }
        if (target.len == 0) return error.BadTarget;
        for (target) |c| {
            switch (c) {
                0x21...0x22, 0x24...0x7e => {},
                else => return error.BadTarget,
            }
        }
        if (!std.mem.eql(u8, version, "HTTP/1.1")) return error.BadVersion;
        // The target is a path on this host. A whole URL would name a host of its own, and some
        // servers take it over the Host header.
        if (target[0] != '/') return error.TargetNotOriginForm;
        r.method = .{ .start = 0, .end = @intCast(sp1) };
        r.target = .{ .start = @intCast(sp1 + 1), .end = @intCast(sp2) };
        if (std.mem.findScalar(u8, target, '?')) |q| {
            r.path = .{ .start = r.target.start, .end = r.target.start + @as(u32, @intCast(q)) };
            r.query = .{ .start = r.path.end + 1, .end = r.target.end };
        } else {
            r.path = r.target;
            r.query = null;
        }
        r.fields = .{};
        try r.fields.parse(head, line_end + 2);

        const host_span = r.fields.host orelse return error.NoHost;
        try checkHost(host_span.of(head), host, port);
        r.body = if (r.fields.chunked) .chunked else if (r.fields.content_length) |n| (if (n == 0) .none else .{ .length = n }) else .none;
    }
};

/// The Host header names the connection's host, and its port when it gives one.
fn checkHost(value: []const u8, host: []const u8, port: u16) Refusal!void {
    if (value.len == 0) return error.BadHost;
    var name = value;
    if (std.mem.findScalarLast(u8, value, ':')) |colon| {
        const digits = value[colon + 1 ..];
        if (digits.len == 0 or digits.len > 5) return error.BadHost;
        var n: u32 = 0;
        for (digits) |c| {
            if (c < '0' or c > '9') return error.BadHost;
            n = n * 10 + (c - '0');
        }
        if (n != port) return error.HostDiffers;
        name = value[0..colon];
    }
    for (name) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.' => {},
            else => return error.BadHost,
        }
    }
    if (!eqlIgnoreCase(name, host)) return error.HostDiffers;
}

pub const Response = struct {
    status: u16,
    fields: Fields,

    pub fn headers(r: *const Response) []const Header {
        return r.fields.headers[0..r.fields.count];
    }

    pub fn parse(r: *Response, head: []const u8) Refusal!void {
        const line_end = try firstLine(head);
        const line = head[0..line_end];
        // "HTTP/1.1 200" and then nothing, or a space and a reason.
        if (line.len < 12) return error.BadStatusLine;
        if (!std.mem.eql(u8, line[0..9], "HTTP/1.1 ")) return error.BadVersion;
        var status: u16 = 0;
        for (line[9..12]) |c| {
            if (c < '0' or c > '9') return error.BadStatusLine;
            status = status * 10 + (c - '0');
        }
        if (status < 100) return error.BadStatusLine;
        if (line.len > 12 and line[12] != ' ') return error.BadStatusLine;
        for (line[12..]) |c| {
            switch (c) {
                '\t', ' '...0x7e, 0x80...0xff => {},
                else => return error.ControlCharacter,
            }
        }
        r.status = status;
        r.fields = .{};
        try r.fields.parse(head, line_end + 2);
    }

    /// How the reply's body is framed, given the method of the request it answers.
    pub fn body(r: *const Response, request_was_head: bool) BodyKind {
        if (request_was_head or r.status < 200 or r.status == 204 or r.status == 304) return .none;
        if (r.fields.chunked) return .chunked;
        if (r.fields.content_length) |n| return if (n == 0) .none else .{ .length = n };
        return .until_close;
    }
};

/// Removes every line of the header `name` from a head, in place. Returns the head's new length.
pub fn dropHeader(head: []u8, name: []const u8) usize {
    var len = head.len;
    var at = (std.mem.find(u8, head[0..len], "\r\n") orelse return len) + 2;
    while (at + 2 <= len) {
        const line_end = std.mem.findPos(u8, head[0..len], at, "\r\n") orelse break;
        if (line_end == at) break;
        const line = head[at..line_end];
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        if (eqlIgnoreCase(line[0..colon], name)) {
            const gone = line_end + 2 - at;
            std.mem.copyForwards(u8, head[at .. len - gone], head[line_end + 2 .. len]);
            len -= gone;
            continue;
        }
        at = line_end + 2;
    }
    return len;
}

test "a header is dropped from a head, every line of it" {
    var buf = "GET / HTTP/1.1\r\nHost: a\r\nSec-WebSocket-Extensions: permessage-deflate\r\nX: 1\r\nsec-websocket-extensions: x\r\n\r\n".*;
    const n = dropHeader(&buf, "sec-websocket-extensions");
    try std.testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: a\r\nX: 1\r\n\r\n", buf[0..n]);
}

pub const Segment = struct {
    kind: Kind,
    len: usize,

    pub const Kind = enum {
        /// Bytes HTTP adds around the body.
        framing,
        /// Bytes of the body.
        content,
        /// Header lines after a chunked body.
        trailer,
        /// The body is over; `len` is 0.
        end,
    };
};

/// Splits the bytes of a body, as they come, into framing and content.
pub const Body = struct {
    state: State,
    remaining: u64 = 0,
    digits: u8 = 0,
    trailer_len: usize = 0,
    /// How much of the line being read was seen: for a trailer line, whether it is empty so far.
    line_len: usize = 0,

    const State = enum { length, until_close, size, size_lf, data, data_cr, data_lf, trailer, trailer_lf, done };

    pub fn init(kind: BodyKind) Body {
        return switch (kind) {
            .none => .{ .state = .done },
            .length => |n| .{ .state = .length, .remaining = n },
            .chunked => .{ .state = .size },
            .until_close => .{ .state = .until_close },
        };
    }

    pub fn done(b: *const Body) bool {
        return switch (b.state) {
            .done => true,
            else => false,
        };
    }

    /// The next segment at the start of `in`. `in` is not empty unless the body is done.
    pub fn next(b: *Body, in: []const u8) ChunkError!Segment {
        switch (b.state) {
            .done => return .{ .kind = .end, .len = 0 },
            .until_close => return .{ .kind = .content, .len = in.len },
            .length => {
                const n: usize = @intCast(@min(in.len, b.remaining));
                b.remaining -= n;
                if (b.remaining == 0) b.state = .done;
                return .{ .kind = .content, .len = n };
            },
            .size => {
                var i: usize = 0;
                while (i < in.len) : (i += 1) {
                    const c = in[i];
                    const d: u64 = switch (c) {
                        '0'...'9' => c - '0',
                        'a'...'f' => c - 'a' + 10,
                        'A'...'F' => c - 'A' + 10,
                        '\r' => {
                            if (b.digits == 0) return error.BadChunkSize;
                            b.state = .size_lf;
                            return .{ .kind = .framing, .len = i + 1 };
                        },
                        ';', ' ', '\t' => return error.ChunkExtension,
                        else => return error.BadChunkSize,
                    };
                    if (b.digits == 16) return error.BadChunkSize;
                    b.remaining = (b.remaining << 4) | d;
                    b.digits += 1;
                    // No chunk is larger than the boundary ever forwards: a reader that keeps a
                    // size in 32 or 63 bits would see another body than this one.
                    if (b.remaining > chunk_max) return error.BadChunkSize;
                }
                return .{ .kind = .framing, .len = in.len };
            },
            .size_lf => {
                if (in[0] != '\n') return error.BadChunkSize;
                b.digits = 0;
                if (b.remaining == 0) {
                    b.state = .trailer;
                    b.line_len = 0;
                } else {
                    b.state = .data;
                }
                return .{ .kind = .framing, .len = 1 };
            },
            .data => {
                const n: usize = @intCast(@min(in.len, b.remaining));
                b.remaining -= n;
                if (b.remaining == 0) b.state = .data_cr;
                return .{ .kind = .content, .len = n };
            },
            .data_cr => {
                if (in[0] != '\r') return error.BadChunkEnding;
                b.state = .data_lf;
                return .{ .kind = .framing, .len = 1 };
            },
            .data_lf => {
                if (in[0] != '\n') return error.BadChunkEnding;
                b.state = .size;
                return .{ .kind = .framing, .len = 1 };
            },
            .trailer => {
                // Lines up to the empty one. An empty line at once is the common case.
                var i: usize = 0;
                while (i < in.len) : (i += 1) {
                    const c = in[i];
                    if (c == '\r') {
                        const empty = b.line_len == 0;
                        b.state = .trailer_lf;
                        b.trailer_len += i + 1;
                        if (b.trailer_len > trailer_max) return error.TrailerTooLarge;
                        // `line_len` 0 after the CR means the line was empty.
                        b.line_len = if (empty) 0 else 1;
                        return .{ .kind = if (empty and b.trailer_len == 1) .framing else .trailer, .len = i + 1 };
                    }
                    if (c == '\n' or (c < 0x20 and c != '\t') or c == 0x7f) return error.BadTrailer;
                    b.line_len += 1;
                }
                b.trailer_len += in.len;
                if (b.trailer_len > trailer_max) return error.TrailerTooLarge;
                return .{ .kind = .trailer, .len = in.len };
            },
            .trailer_lf => {
                if (in[0] != '\n') return error.BadTrailer;
                const was_empty = b.line_len == 0;
                const only = b.trailer_len == 1;
                b.trailer_len += 1;
                if (was_empty) {
                    b.state = .done;
                } else {
                    b.state = .trailer;
                    b.line_len = 0;
                }
                return .{ .kind = if (was_empty and only) .framing else .trailer, .len = 1 };
            },
        }
    }
};

const testing = std.testing;

fn parseReq(head: []const u8) Refusal!Request {
    var r: Request = undefined;
    try r.parse(head, "api.anthropic.com", 443);
    return r;
}

test "a plain request is read: method, path, query, headers and body" {
    const head = "POST /v1/messages?beta=true HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nx-api-key:  abc \r\nContent-Length: 12\r\n\r\n";
    const r = try parseReq(head);
    try testing.expectEqualStrings("POST", r.method.of(head));
    try testing.expectEqualStrings("/v1/messages", r.path.of(head));
    try testing.expectEqualStrings("beta=true", r.query.?.of(head));
    try testing.expectEqual(@as(usize, 4), r.headers().len);
    try testing.expectEqualStrings("x-api-key", r.headers()[2].name.of(head));
    try testing.expectEqualStrings("abc", r.headers()[2].value.of(head));
    try testing.expectEqual(BodyKind{ .length = 12 }, r.body);
    try testing.expectEqual(@as(?usize, head.len), try headEnd(head ++ "body"));
    try testing.expectEqual(@as(?usize, null), try headEnd(head[0 .. head.len - 1]));
}

test "every second spelling of a request is refused, each by name" {
    const cases = [_]struct { []const u8, Refusal }{
        .{ "GET / HTTP/1.1\nHost: api.anthropic.com\r\n\r\n", error.BareLineFeed },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx: a\rb\r\n\r\n", error.BareCarriageReturn },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx: a\x00b\r\n\r\n", error.ControlCharacter },
        .{ "GET /\r\nHost: api.anthropic.com\r\n\r\n", error.BadRequestLine },
        .{ "GET  / HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadTarget },
        .{ "G(T / HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadMethod },
        .{ "GET /a\tb HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadTarget },
        .{ "GET /a#b HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.BadTarget },
        .{ "GET https://evil.example/ HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.TargetNotOriginForm },
        .{ "GET * HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", error.TargetNotOriginForm },
        .{ "GET / HTTP/1.0\r\nHost: api.anthropic.com\r\n\r\n", error.BadVersion },
        .{ "GET / HTTP/1.1\r\nHost : api.anthropic.com\r\n\r\n", error.SpaceBeforeColon },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx: a\r\n b\r\n\r\n", error.FoldedLine },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nno colon\r\n\r\n", error.BadHeaderName },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx y: a\r\n\r\n", error.BadHeaderName },
        .{ "GET / HTTP/1.1\r\nx: a\r\n\r\n", error.NoHost },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nhost: api.anthropic.com\r\n\r\n", error.TwoHosts },
        .{ "GET / HTTP/1.1\r\nHost: evil.example\r\n\r\n", error.HostDiffers },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com:8443\r\n\r\n", error.HostDiffers },
        .{ "GET / HTTP/1.1\r\nHost: user@api.anthropic.com\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: api.anthropic.com, evil.example\r\n\r\n", error.BadHost },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n", error.TwoContentLengths },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: +5\r\n\r\n", error.BadContentLength },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 5, 5\r\n\r\n", error.BadContentLength },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Length: 0x10\r\n\r\n", error.BadContentLength },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", error.BadTransferEncoding },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n", error.TwoTransferEncodings },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n", error.LengthAndChunked },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nTransfer_Encoding: chunked\r\n\r\n", error.AmbiguousFramingName },
        .{ "POST / HTTP/1.1\r\nHost: api.anthropic.com\r\nContent_Length: 5\r\n\r\n", error.AmbiguousFramingName },
    };
    for (cases) |case| {
        try testing.expectError(case[1], parseReq(case[0]));
    }
    // The host of the connection in another case, and with its port, is the same host.
    _ = try parseReq("GET / HTTP/1.1\r\nHOST: API.Anthropic.com:443\r\n\r\n");
}

test "a reply's status and body framing" {
    var r: Response = undefined;
    try r.parse("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n");
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqual(BodyKind.chunked, r.body(false));
    try testing.expectEqual(BodyKind.none, r.body(true));
    try r.parse("HTTP/1.1 204\r\n\r\n");
    try testing.expectEqual(BodyKind.none, r.body(false));
    try r.parse("HTTP/1.1 200 OK\r\n\r\n");
    try testing.expectEqual(BodyKind.until_close, r.body(false));
    try testing.expectError(error.LengthAndChunked, r.parse("HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n"));
    try testing.expectError(error.BadVersion, r.parse("HTTP/1.0 200 OK\r\n\r\n"));
    try testing.expectError(error.BadStatusLine, r.parse("HTTP/1.1 20x OK\r\n\r\n"));
}

/// Reads a whole chunked body in pieces and returns its content.
fn dechunk(wire: []const u8, rnd: std.Random, content: *std.ArrayList(u8), trailer: *std.ArrayList(u8)) !usize {
    var b = Body.init(.chunked);
    var at: usize = 0;
    content.clearRetainingCapacity();
    trailer.clearRetainingCapacity();
    while (!b.done()) {
        if (at == wire.len) return error.Truncated;
        const n = @min(wire.len - at, 1 + rnd.uintLessThan(usize, 7));
        const seg = try b.next(wire[at..][0..n]);
        switch (seg.kind) {
            .content => try content.appendSlice(testing.allocator, wire[at..][0..seg.len]),
            .trailer => try trailer.appendSlice(testing.allocator, wire[at..][0..seg.len]),
            .framing, .end => {},
        }
        at += seg.len;
    }
    return at;
}

test "a chunked body in pieces of any size gives its content, and stops where it ends" {
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    var trailer: std.ArrayList(u8) = .empty;
    defer trailer.deinit(testing.allocator);
    const wire = "5\r\nhello\r\nA\r\n, chunked \r\n0\r\n\r\nNEXT";
    for (0..200) |_| {
        const used = try dechunk(wire, rnd, &content, &trailer);
        try testing.expectEqualStrings("hello, chunked ", content.items);
        try testing.expectEqual(wire.len - 4, used);
        try testing.expectEqual(@as(usize, 0), trailer.items.len);
    }
    const with_trailer = "3\r\nabc\r\n0\r\nx-sum: 1\r\ny: 2\r\n\r\n";
    for (0..200) |_| {
        const used = try dechunk(with_trailer, rnd, &content, &trailer);
        try testing.expectEqualStrings("abc", content.items);
        try testing.expectEqualStrings("x-sum: 1\r\ny: 2\r\n\r\n", trailer.items);
        try testing.expectEqual(with_trailer.len, used);
    }
    const bad = [_]struct { []const u8, ChunkError }{
        .{ "5;ext=1\r\nhello\r\n0\r\n\r\n", error.ChunkExtension },
        .{ "5 \r\nhello\r\n0\r\n\r\n", error.ChunkExtension },
        .{ "\r\nhello\r\n0\r\n\r\n", error.BadChunkSize },
        .{ "5\nhello\r\n0\r\n\r\n", error.BadChunkSize },
        .{ "0x5\r\nhello\r\n0\r\n\r\n", error.BadChunkSize },
        .{ "11111111111111111\r\n", error.BadChunkSize },
        .{ "5\r\nhelloXX0\r\n\r\n", error.BadChunkEnding },
        .{ "5\r\nhello\n0\r\n\r\n", error.BadChunkEnding },
        .{ "0\r\nx: a\nb\r\n\r\n", error.BadTrailer },
    };
    for (bad) |case| {
        try testing.expectError(case[1], dechunk(case[0], rnd, &content, &trailer));
    }
}

test "a body with a length stops at its length" {
    var b = Body.init(.{ .length = 5 });
    const seg = try b.next("hello world");
    try testing.expectEqual(Segment{ .kind = .content, .len = 5 }, seg);
    try testing.expect(b.done());
}

test "a chunk larger than a terabyte is refused, as soon as its size says so" {
    var b = Body.init(.chunked);
    try std.testing.expectError(error.BadChunkSize, b.next("FFFFFFFFFFFFFFFF\r\n"));
    var c = Body.init(.chunked);
    try std.testing.expectError(error.BadChunkSize, c.next("10000000001\r\n"));
    var ok = Body.init(.chunked);
    _ = try ok.next("10000000000\r\n");
}
