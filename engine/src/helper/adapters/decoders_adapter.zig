//! The decoders as the boundary reaches them (`adapters-follow-formats`,
//! `tools-the-provider-runs`, `foreign-credential-on-a-secret-host`): `boundary.model.Decoders`
//! over the `decoders` module.
//!
//! - `route` gives a path's format as the decoders' own number for it and its name, with the
//!   model a Gemini path names.
//! - `open` makes a reader of one side of one call: a `dec.Body` on the heap, whose facts and
//!   account lines go to the boundary's `Sink` as text. A line of the program's account starts
//!   with `program.`, so a record never reads what the program wrote of its own conversation as a
//!   fact: both have lines named alike (`previous_reply=`, `conversation=`).
//! - `finishRequest` fails closed: every reason a request could not be read is `Unreadable`, and
//!   the boundary refuses to send it.
//! - `accountOf` reads the ChatGPT account a sign-in's access token names, on OpenAI's hosts
//!   only and from a token written strictly: Codex renews the token, and the account in it stays
//!   (`foreign-credential-on-a-secret-host`, 25 November 2026).

const std = @import("std");
const dec = @import("decoders");
const boundary = @import("boundary");

const model = boundary.model;
const facts = dec.facts;
const walk = dec.walk;

/// Bytes a fact or an account line is written into, the longest line the boundary's sink takes
/// whole. A tool call at the decoders' longest texts, each character escaped, fits; a line that
/// does not is written as `facts.asText`'s notice, never cut.
pub const line_max = model.line_max;
/// What starts a line of the program's account.
pub const account_prefix = "program.";

pub const Adapter = struct {
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator) Adapter {
        return .{ .gpa = gpa };
    }

    /// The table the boundary is handed. It points at `self`, which must not move while the
    /// boundary holds it.
    pub fn decoders(self: *Adapter) model.Decoders {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: model.Decoders.VTable = .{ .route = route, .open = open, .accountOf = accountOf };

    fn route(_: *anyopaque, path: []const u8) ?model.Route {
        const r = dec.route(path) orelse return null;
        return .{ .format = formatNumber(r.format), .name = r.format.name(), .model = r.model };
    }

    fn open(ptr: *anyopaque, r: model.Route, side: model.Side, framing: model.Framing, sink: model.Sink) ?model.Reader {
        const self: *Adapter = @ptrCast(@alignCast(ptr));
        // A number no decoder gave is read by none: the side is treated as unread.
        const format = formatOf(r.format) orelse return null;
        const reader = self.gpa.create(Reader) catch |err| switch (err) {
            error.OutOfMemory => return null,
        };
        reader.init(self.gpa, format, side, framing, sink);
        return .{ .ptr = reader, .vtable = &Reader.vtable };
    }

    fn accountOf(_: *anyopaque, host: []const u8, credential: []const u8) ?[]const u8 {
        // A ChatGPT sign-in's token is sent to OpenAI's hosts alone: on any other host a token
        // that reads as one names no sign-in of this computer.
        if (!isOpenAiHost(host)) return null;
        return chatgptAccount(credential, &account_buf);
    }
};

/// The decoders' number for a format, as `Route.format` carries it.
pub fn formatNumber(f: dec.Format) u8 {
    return @backingInt(f);
}

/// The format a number names, or null for one no decoder gave.
pub fn formatOf(n: u8) ?dec.Format {
    for (std.enums.values(dec.Format)) |f| {
        if (formatNumber(f) == n) return f;
    }
    return null;
}

pub fn sideOf(side: model.Side) dec.Side {
    return switch (side) {
        .request => .request,
        .reply => .reply,
    };
}

pub fn framingOf(framing: model.Framing) dec.Framing {
    return switch (framing) {
        .json => .json,
        .events => .events,
        .messages => .messages,
    };
}

/// Where a body's facts and account lines go: the boundary's sink, one line each.
const LineSink = struct {
    sink: model.Sink,
    side: model.Side,
    buf: [line_max]u8 = undefined,

    pub fn fact(self: *LineSink, f: facts.Fact) void {
        // A piece of a tool call's input, or its end, has no line of its own.
        const text = facts.asText(&self.buf, f) orelse return;
        self.sink.line(self.sink.ctx, self.side, text);
    }

    pub fn account(self: *LineSink, a: facts.Account) void {
        @memcpy(self.buf[0..account_prefix.len], account_prefix);
        const rest = self.buf[account_prefix.len..];
        const text = facts.accountText(rest, a);
        // When the line does not fit, `accountText` gives a short notice of its own instead,
        // which is copied in after the mark.
        if (text.ptr != rest.ptr) @memcpy(rest[0..text.len], text);
        self.sink.line(self.sink.ctx, self.side, self.buf[0 .. account_prefix.len + text.len]);
    }
};

const Body = dec.Body(LineSink);

/// One side of one call: a body and the sink it writes to, on the heap, since the body holds a
/// pointer to its sink.
const Reader = struct {
    gpa: std.mem.Allocator,
    lines: LineSink,
    body: Body,
    /// Whether the body ended: what a second `finish` reads is the first one's answer.
    finished: bool = false,

    const vtable: model.Reader.VTable = .{
        .plain = plain,
        .endDocument = endDocument,
        .finishRequest = finishRequest,
        .finishReply = finishReply,
        .release = release,
    };

    fn init(self: *Reader, gpa: std.mem.Allocator, format: dec.Format, side: model.Side, framing: model.Framing, sink: model.Sink) void {
        self.gpa = gpa;
        self.lines = .{ .sink = sink, .side = side };
        self.finished = false;
        self.body.init(format, sideOf(side), framingOf(framing), &self.lines);
    }

    fn of(ptr: *anyopaque) *Reader {
        return @ptrCast(@alignCast(ptr));
    }

    fn plain(ptr: *anyopaque, bytes: []const u8) void {
        const self = of(ptr);
        if (self.finished) return;
        self.body.plain(bytes);
    }

    fn endDocument(ptr: *anyopaque) void {
        const self = of(ptr);
        if (self.finished) return;
        self.body.endDocument();
    }

    fn finish(self: *Reader) void {
        if (self.finished) return;
        self.finished = true;
        self.body.finish();
    }

    fn finishRequest(ptr: *anyopaque) model.Unreadable!model.RequestRead {
        const self = of(ptr);
        self.finish();
        const read = self.body.request() catch |err| switch (err) {
            error.NotJson, error.TooDeep, error.NumberTooLong, error.CutShort, error.NoDocument => return error.Unreadable,
        };
        return .{ .documents = read.documents, .lone_halves = read.lone_halves, .tools_past_boundary = read.toolsPastBoundary() };
    }

    fn finishReply(ptr: *anyopaque) model.ReplyRead {
        const self = of(ptr);
        self.finish();
        const read = self.body.reply();
        return .{ .documents = read.documents, .unread = read.unread, .lone_halves = read.lone_halves };
    }

    fn release(ptr: *anyopaque) void {
        const self = of(ptr);
        self.gpa.destroy(self);
    }
};

// --- The account a sign-in's token names.

/// The longest account id kept. A longer one names no account.
pub const account_max = 128;
/// The longest access token read: a ChatGPT access token is a few kilobytes.
pub const token_max = 16 << 10;

/// The answer of `accountOf`, by thread: the relay reads it before it asks again, and each
/// connection asks from a thread of its own. Valid until the next `accountOf` on the same thread.
threadlocal var account_buf: [account_max]u8 = undefined;

/// The claim of OpenAI's access tokens that holds the ChatGPT account.
const auth_claim = "https://api.openai.com/auth";

const ClaimKey = enum {
    unknown,
    @"https://api.openai.com/auth",
    chatgpt_account_id,
};

comptime {
    // The walker drops a key longer than it keeps: the claim's name must fit.
    std.debug.assert(auth_claim.len <= walk.key_max);
}

/// Reads the one account id a token's payload names, and refuses any doubt about which.
const ClaimReader = struct {
    w: Walker = undefined,
    id: [account_max]u8 = undefined,
    len: usize = 0,
    /// A string's pieces are being taken.
    taking: bool = false,
    found: u32 = 0,
    /// The id was long, not a string, or written twice: no account.
    refused: bool = false,

    const Walker = walk.Walker(ClaimKey, ClaimReader);

    pub fn value(self: *ClaimReader, w: *Walker, v: walk.Value) void {
        if (!walk.is(ClaimKey, w.path(), &.{ .@"https://api.openai.com/auth", .chatgpt_account_id })) return;
        // Arrays are left out of a path: the claim and the id are each an object's member, so
        // two containers are open, the root and the claim.
        if (w.depth != 2) {
            if (v.carries()) self.refused = true;
            return;
        }
        switch (v) {
            .string => |piece| {
                if (!self.taking) {
                    self.taking = true;
                    self.found += 1;
                    self.len = 0;
                }
                if (piece.bytes.len > account_max - self.len) {
                    self.refused = true;
                } else {
                    @memcpy(self.id[self.len..][0..piece.bytes.len], piece.bytes);
                    self.len += piece.bytes.len;
                }
                if (piece.last) self.taking = false;
            },
            .begin, .number, .bool => self.refused = true,
            .end, .null => {},
        }
    }

    pub fn raw(_: *ClaimReader, _: []const u8) void {}

    pub fn twice(self: *ClaimReader, key: ClaimKey) void {
        switch (key) {
            .unknown => {},
            .@"https://api.openai.com/auth", .chatgpt_account_id => self.refused = true,
        }
    }
};

/// The token a credential carries: the whole value, or what follows `Bearer ` (one space, the
/// scheme in any case). The relay hands the value trimmed; any other space is in no token.
fn tokenOf(credential: []const u8) []const u8 {
    const scheme = "bearer ";
    if (credential.len > scheme.len and std.ascii.eqlIgnoreCase(credential[0..scheme.len], scheme)) return credential[scheme.len..];
    return credential;
}

/// Whether `host` is one of OpenAI's, where a ChatGPT sign-in's token goes: `openai.com`,
/// `chatgpt.com` and the names under them, in any case, with or without the final dot.
pub fn isOpenAiHost(host: []const u8) bool {
    const h = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    for ([_][]const u8{ "openai.com", "chatgpt.com" }) |domain| {
        if (std.ascii.eqlIgnoreCase(h, domain)) return true;
        if (h.len > domain.len + 1 and h[h.len - domain.len - 1] == '.' and std.ascii.eqlIgnoreCase(h[h.len - domain.len ..], domain)) return true;
    }
    return false;
}

/// The value of base64url character `c`, or null for any other byte.
fn b64Value(c: u8) ?u8 {
    return switch (c) {
        'A'...'Z' => c - 'A',
        'a'...'z' => c - 'a' + 26,
        '0'...'9' => c - '0' + 52,
        '-' => 62,
        '_' => 63,
        else => null,
    };
}

/// Whether `seg` is base64url as a JWT writes it, with one way only to write its bytes: not
/// empty, only `A-Z a-z 0-9 - _`, no padding, a length that ends no byte in the middle of a
/// character, and the bits past the last byte zero.
pub fn canonicalB64(seg: []const u8) bool {
    if (seg.len == 0 or seg.len % 4 == 1) return false;
    for (seg) |c| {
        if (b64Value(c) == null) return false;
    }
    const last = b64Value(seg[seg.len - 1]) orelse return false;
    return switch (seg.len % 4) {
        2 => last & 0x0f == 0,
        3 => last & 0x03 == 0,
        else => true,
    };
}

/// Decodes a canonical base64url segment into `buf`.
fn decodeSegment(seg: []const u8, buf: []u8) ?[]const u8 {
    if (!canonicalB64(seg)) return null;
    const b64 = std.base64.url_safe_no_pad.Decoder;
    const size = b64.calcSizeForSlice(seg) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidPadding, error.NoSpaceLeft => return null,
    };
    if (size > buf.len) return null;
    b64.decode(buf[0..size], seg) catch |err| switch (err) {
        error.InvalidCharacter, error.InvalidPadding, error.NoSpaceLeft => return null,
    };
    return buf[0..size];
}

const HeaderKey = enum { unknown, alg };

/// Reads the one `alg` a token's header names, as `ClaimReader` reads the account.
const HeaderReader = struct {
    w: Walker = undefined,
    alg: [32]u8 = undefined,
    len: usize = 0,
    taking: bool = false,
    found: u32 = 0,
    refused: bool = false,

    const Walker = walk.Walker(HeaderKey, HeaderReader);

    pub fn value(self: *HeaderReader, w: *Walker, v: walk.Value) void {
        if (!walk.is(HeaderKey, w.path(), &.{.alg})) return;
        if (w.depth != 1) {
            if (v.carries()) self.refused = true;
            return;
        }
        switch (v) {
            .string => |piece| {
                if (!self.taking) {
                    self.taking = true;
                    self.found += 1;
                    self.len = 0;
                }
                if (piece.bytes.len > self.alg.len - self.len) {
                    self.refused = true;
                } else {
                    @memcpy(self.alg[self.len..][0..piece.bytes.len], piece.bytes);
                    self.len += piece.bytes.len;
                }
                if (piece.last) self.taking = false;
            },
            .begin, .number, .bool, .null => self.refused = true,
            .end => {},
        }
    }

    pub fn raw(_: *HeaderReader, _: []const u8) void {}

    pub fn twice(self: *HeaderReader, key: HeaderKey) void {
        switch (key) {
            .unknown => {},
            .alg => self.refused = true,
        }
    }
};

/// Whether a token's header names one signing algorithm, and not `none`.
fn signedHeader(json_text: []const u8) bool {
    var h: HeaderReader = .{};
    h.w = HeaderReader.Walker.init(&h);
    h.w.feed(json_text) catch |err| switch (err) {
        error.Syntax, error.TooDeep, error.NumberTooLong => return false,
    };
    h.w.finish() catch |err| switch (err) {
        error.Syntax, error.TooDeep, error.NumberTooLong => return false,
    };
    if (h.refused or h.found != 1 or h.taking or h.len == 0 or h.w.loneHalves() > 0) return false;
    return !std.ascii.eqlIgnoreCase(h.alg[0..h.len], "none");
}

/// The ChatGPT account id an access token (a JWT) names, copied into `out`; null when the
/// credential is no such token, names none, or names one in a way two readers could read apart.
///
/// The token is read strictly: three segments of canonical base64url, a header that names a
/// signing algorithm other than `none`, and a payload of valid UTF-8 JSON with no UTF-16 half
/// alone. Its signature is not checked here, and need not be for what this answer decides,
/// which is only whether a request may carry the token to OpenAI's hosts: OpenAI checks it. A
/// token made up or changed inside the computer to name this computer's account fails there
/// (401) and carries nothing out, and a real token of another account carries that account's
/// id, signed, which matches no sign-in of this computer and is refused at the boundary.
pub fn chatgptAccount(credential: []const u8, out: *[account_max]u8) ?[]const u8 {
    const token = tokenOf(credential);
    if (token.len == 0 or token.len > token_max) return null;
    if (std.mem.count(u8, token, ".") != 2) return null;
    var parts = std.mem.splitScalar(u8, token, '.');
    const header_seg = parts.next() orelse return null;
    const payload_seg = parts.next() orelse return null;
    const signature_seg = parts.next() orelse return null;
    if (!canonicalB64(signature_seg)) return null;
    var json_buf: [token_max]u8 = undefined;
    const header = decodeSegment(header_seg, &json_buf) orelse return null;
    if (!std.unicode.utf8ValidateSlice(header) or !signedHeader(header)) return null;
    const payload = decodeSegment(payload_seg, &json_buf) orelse return null;
    if (!std.unicode.utf8ValidateSlice(payload)) return null;
    var claims: ClaimReader = .{};
    claims.w = ClaimReader.Walker.init(&claims);
    claims.w.feed(payload) catch |err| switch (err) {
        error.Syntax, error.TooDeep, error.NumberTooLong => return null,
    };
    claims.w.finish() catch |err| switch (err) {
        error.Syntax, error.TooDeep, error.NumberTooLong => return null,
    };
    if (claims.refused or claims.found != 1 or claims.taking or claims.len == 0) return null;
    if (claims.w.loneHalves() > 0) return null;
    @memcpy(out[0..claims.len], claims.id[0..claims.len]);
    return out[0..claims.len];
}

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// What the boundary's sink was handed, line by line, each with its side.
const Lines = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn sink(self: *Lines) model.Sink {
        return .{ .ctx = self, .line = line };
    }

    fn line(ctx: *anyopaque, side: model.Side, text: []const u8) void {
        const self: *Lines = @ptrCast(@alignCast(ctx));
        self.write(side, text) catch |err| switch (err) {
            error.OutOfMemory => self.failed = true,
        };
    }

    fn write(self: *Lines, side: model.Side, text: []const u8) error{OutOfMemory}!void {
        try self.out.appendSlice(testing.allocator, @tagName(side));
        try self.out.append(testing.allocator, ' ');
        try self.out.appendSlice(testing.allocator, text);
        try self.out.append(testing.allocator, '\n');
    }

    fn has(self: *const Lines, want: []const u8) bool {
        return std.mem.find(u8, self.out.items, want) != null;
    }

    fn deinit(self: *Lines) void {
        self.out.deinit(testing.allocator);
    }
};

/// A request read through the boundary's table, in pieces of `step` bytes.
fn readRequest(d: model.Decoders, path: []const u8, framing: model.Framing, docs: []const []const u8, step: usize, lines: *Lines) error{ NoRoute, NoReader }!model.Unreadable!model.RequestRead {
    const r = d.route(path) orelse return error.NoRoute;
    const reader = d.open(r, .request, framing, lines.sink()) orelse return error.NoReader;
    defer reader.release();
    for (docs) |doc| {
        var at: usize = 0;
        while (at < doc.len) : (at += step) reader.plain(doc[at..@min(doc.len, at + step)]);
        switch (framing) {
            .messages => reader.endDocument(),
            .json, .events => {},
        }
    }
    return reader.finishRequest();
}

test "each format's request is routed, read and written as lines, the account apart from the facts" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    // The Responses sample turns on `web_search`, which OpenAI runs.
    const cases = [_]struct { path: []const u8, name: []const u8, body: []const u8, want: []const u8, past: bool }{
        .{ .path = "/v1/messages", .name = "anthropic-messages", .body = dec.anthropic.sample_request, .want = "request model_asked=claude-fable-5-2\n", .past = false },
        .{ .path = "/v1/responses", .name = "openai-responses", .body = dec.responses.sample_request, .want = "request tool_declared index=2 runs=provider kind=web_search name=\n", .past = true },
        .{ .path = "/v1/chat/completions", .name = "openai-chat", .body = dec.chat.sample_request, .want = "request model_asked=", .past = false },
        .{ .path = "/v1beta/models/gemini-3-pro:generateContent", .name = "gemini", .body = dec.gemini.sample_request, .want = "request ", .past = false },
    };
    for (cases) |case| {
        const r = d.route(case.path) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(case.name, r.name);
        for ([_]usize{ case.body.len, 1, 7 }) |step| {
            var lines: Lines = .{};
            defer lines.deinit();
            const read = try (try readRequest(d, case.path, .json, &.{case.body}, step, &lines));
            try testing.expect(!lines.failed);
            try testing.expectEqual(@as(u64, 1), read.documents);
            try testing.expectEqual(case.past, read.tools_past_boundary);
            try testing.expect(lines.has(case.want));
            // Every line of the program's account is marked, and none is written bare.
            try testing.expect(lines.has("request program.messages="));
            try testing.expect(!lines.has("request messages="));
        }
    }
    try testing.expectEqual(@as(?model.Route, null), d.route("/v1/messages/batches"));
    try testing.expectEqual(@as(?model.Route, null), d.route("/v1beta/cachedContents"));
}

test "a route keeps the format's number and the model a Gemini path names" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    for (std.enums.values(dec.Format)) |f| {
        try testing.expectEqual(@as(?dec.Format, f), formatOf(formatNumber(f)));
    }
    try testing.expectEqual(@as(?dec.Format, null), formatOf(200));
    const g = d.route("/v1beta/models/gemini-3-pro:streamGenerateContent") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("gemini-3-pro", g.model orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?dec.Format, .gemini), formatOf(g.format));
    const a = d.route("/api/anthropic/v1/messages") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?[]const u8, null), a.model);
    // A number no decoder gave opens no reader: the side stays unread.
    var lines: Lines = .{};
    defer lines.deinit();
    try testing.expectEqual(@as(?model.Reader, null), d.open(.{ .format = 99, .name = "x" }, .request, .json, lines.sink()));
}

test "a tool the provider runs is past the boundary, in every format" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const cases = [_]struct { path: []const u8, body: []const u8 }{
        .{ .path = "/v1/messages", .body =
        \\{"model":"m","max_tokens":5,"tools":[{"type":"web_search_20250305","name":"web_search"}],"messages":[{"role":"user","content":"hi"}]}
        },
        .{ .path = "/v1/responses", .body =
        \\{"model":"m","tools":[{"type":"web_search"}],"input":"hi"}
        },
        .{ .path = "/v1beta/models/gemini-3-pro:generateContent", .body =
        \\{"tools":[{"googleSearch":{}}],"contents":[{"role":"user","parts":[{"text":"hi"}]}]}
        },
    };
    for (cases) |case| {
        var lines: Lines = .{};
        defer lines.deinit();
        const read = try (try readRequest(d, case.path, .json, &.{case.body}, case.body.len, &lines));
        try testing.expect(read.tools_past_boundary);
        try testing.expect(lines.has("runs=provider"));
    }
}

test "a request that cannot be read is refused, whatever the reason" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const bad = [_][]const u8{
        "{\"model\":\"m\",", // cut short
        "not json at all",
        "", // no document
        "{\"model\":\"m\"}{", // a second document cut
    };
    for (bad) |body| {
        var lines: Lines = .{};
        defer lines.deinit();
        try testing.expectError(error.Unreadable, try readRequest(d, "/v1/messages", .json, &.{body}, 3, &lines));
    }
    // Deeper than the tokenizer holds.
    var deep: [dec.json.depth_max + 10]u8 = @splat('[');
    var lines: Lines = .{};
    defer lines.deinit();
    try testing.expectError(error.Unreadable, try readRequest(d, "/v1/chat/completions", .json, &.{&deep}, deep.len, &lines));
    // A reader of a reply reads no request.
    const r = d.route("/v1/messages") orelse return error.TestUnexpectedResult;
    const reply = d.open(r, .reply, .json, lines.sink()) orelse return error.TestUnexpectedResult;
    defer reply.release();
    reply.plain(dec.anthropic.sample_reply);
    try testing.expectError(error.Unreadable, reply.finishRequest());
}

test "a reply is read as JSON, as events and as WebSocket messages" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const r = d.route("/v1/messages") orelse return error.TestUnexpectedResult;

    var json_lines: Lines = .{};
    defer json_lines.deinit();
    const one = d.open(r, .reply, .json, json_lines.sink()) orelse return error.TestUnexpectedResult;
    one.plain(dec.anthropic.sample_reply);
    const read_one = one.finishReply();
    one.release();
    try testing.expectEqual(@as(u64, 1), read_one.documents);
    try testing.expectEqual(@as(u64, 0), read_one.unread);
    try testing.expect(json_lines.has("reply model_answered=claude-fable-5-2-20261101\n"));
    try testing.expect(json_lines.has("reply tool_call index=2 runs=program kind=tool_use id=toolu_01A name=bash\n"));

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    for (dec.anthropic.sample_stream) |doc| {
        try stream.appendSlice(testing.allocator, "event: message\ndata: ");
        try stream.appendSlice(testing.allocator, doc);
        try stream.appendSlice(testing.allocator, "\n\n");
    }
    var event_lines: Lines = .{};
    defer event_lines.deinit();
    const events = d.open(r, .reply, .events, event_lines.sink()) orelse return error.TestUnexpectedResult;
    var at: usize = 0;
    while (at < stream.items.len) : (at += 5) events.plain(stream.items[at..@min(stream.items.len, at + 5)]);
    const read_events = events.finishReply();
    // A second finish answers as the first did.
    try testing.expectEqual(read_events, events.finishReply());
    events.release();
    try testing.expectEqual(@as(u64, dec.anthropic.sample_stream.len), read_events.documents);
    try testing.expectEqual(@as(u64, 0), read_events.unread);
    try testing.expect(event_lines.has("reply model_answered=claude-fable-5-2-20261101\n"));

    var ws_lines: Lines = .{};
    defer ws_lines.deinit();
    const ws = d.open(r, .reply, .messages, ws_lines.sink()) orelse return error.TestUnexpectedResult;
    for (dec.anthropic.sample_stream) |doc| {
        ws.plain(doc);
        ws.endDocument();
    }
    ws.plain("not json");
    ws.endDocument();
    const read_ws = ws.finishReply();
    ws.release();
    try testing.expectEqual(@as(u64, dec.anthropic.sample_stream.len + 1), read_ws.documents);
    try testing.expectEqual(@as(u64, 1), read_ws.unread);
    try testing.expectEqualStrings(event_lines.out.items, ws_lines.out.items);
}

test "a request sent as WebSocket messages is read message by message" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var lines: Lines = .{};
    defer lines.deinit();
    const docs = [_][]const u8{
        \\{"type":"response.create","model":"gpt-6","input":"hi"}
        ,
        \\{"type":"response.create","model":"gpt-6","tools":[{"type":"file_search"}],"input":"again"}
        ,
    };
    const read = try (try readRequest(d, "/v1/responses", .messages, &docs, 4, &lines));
    try testing.expectEqual(@as(u64, 2), read.documents);
    try testing.expect(read.tools_past_boundary);
}

test "a fact with control characters is written escaped, and never too long for its line" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var lines: Lines = .{};
    defer lines.deinit();
    const body = "{\"model\":\"evil\\nmodel_asked=forged\\u001b[2J\",\"max_tokens\":1,\"messages\":[]}";
    _ = try (try readRequest(d, "/v1/messages", .json, &.{body}, body.len, &lines));
    try testing.expect(lines.has("request model_asked=evil\\u000amodel_asked=forged\\u001b[2J\n"));
    try testing.expect(!lines.has("\nmodel_asked=forged"));
    var sink_lines: Lines = .{};
    defer sink_lines.deinit();
    var ls: LineSink = .{ .sink = sink_lines.sink(), .side = .request };
    // A control character takes six bytes escaped: a tool call at the decoders' longest kind (32),
    // id and name (128 each) still fits the line.
    const kind: [32]u8 = @splat(0x01);
    const long: [128]u8 = @splat(0x01);
    ls.fact(.{ .tool_call = .{ .index = 0, .kind = &kind, .id = &long, .name = &long, .runs = .program } });
    ls.account(.{ .tool_result = .{ .id = &long, .bytes = 3 } });
    try testing.expect(!sink_lines.has("too long"));
    const huge: [line_max]u8 = @splat(0x01);
    ls.fact(.{ .model_asked = &huge });
    ls.account(.{ .client_tag = &huge });
    try testing.expect(sink_lines.has("request (a fact too long to write)\n"));
    try testing.expect(sink_lines.has("request program.(an account too long to write)\n"));
}

/// A token `<header>.<payload>.<signature>`, each segment base64url without padding.
fn makeTokenWith(buf: []u8, header: []const u8, payload: []const u8, signature: []const u8) []const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    var at: usize = 0;
    for ([_][]const u8{ header, payload, signature }, 0..) |part, i| {
        if (i > 0) {
            buf[at] = '.';
            at += 1;
        }
        at += enc.encode(buf[at..], part).len;
    }
    return buf[0..at];
}

/// A token signed with RS256, whose signature is not checked here.
fn makeToken(buf: []u8, payload: []const u8) []const u8 {
    return makeTokenWith(buf, "{\"alg\":\"RS256\",\"typ\":\"JWT\"}", payload, "signature-bytes");
}

test "a sign-in's renewed token names the same account, and another account's does not" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    var b3: [512]u8 = undefined;
    const t1 = makeToken(&b1, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\",\"chatgpt_plan_type\":\"pro\"},\"exp\":2}");
    const t2 = makeToken(&b2, "{\"exp\":3,\"https://api.openai.com/auth\":{\"chatgpt_plan_type\":\"pro\",\"chatgpt_account_id\":\"acct-1\"}}");
    const t3 = makeToken(&b3, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-2\"},\"exp\":2}");
    var header: [600]u8 = undefined;
    const bearer = try std.fmt.bufPrint(&header, "Bearer {s}", .{t1});
    try testing.expectEqualStrings("acct-1", d.accountOf("chatgpt.com", bearer) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("acct-1", d.accountOf("chatgpt.com", t2) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("acct-2", d.accountOf("chatgpt.com", t3) orelse return error.TestUnexpectedResult);
    // The answer is the thread's own copy: the credential's bytes may go.
    const got = d.accountOf("chatgpt.com", t1) orelse return error.TestUnexpectedResult;
    @memset(&b1, 'x');
    try testing.expectEqualStrings("acct-1", got);
}

test "a credential that names no account, or names one doubtfully, names none" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const long_id: [account_max + 1]u8 = @splat('a');
    const payloads = [_][]const u8{
        // Not where the claim is.
        "{\"chatgpt_account_id\":\"acct-1\"}",
        "{\"https://api.openai.com/auth\":[{\"chatgpt_account_id\":\"acct-1\"}]}",
        "{\"x\":{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}}}",
        "{\"https://api.openai.com/auth\":{\"inner\":{\"chatgpt_account_id\":\"acct-1\"}}}",
        // Two readers could read two accounts.
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\",\"chatgpt_account_id\":\"acct-2\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"},\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-2\"}}",
        // Not a string, empty, too long, cut.
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":7}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"" ++ long_id ++ "\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}",
        "[]",
    };
    for (payloads) |p| {
        var b: [1024]u8 = undefined;
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", makeToken(&b, p)));
    }
    const plain = [_][]const u8{ "", "sk-proj-abc", "Bearer sk-ant-oat01-xyz", "a.!!!.b", "a.b", "a.b.c.d", "Basic dXNlcjpwYXNz" };
    for (plain) |c| try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.openai.com", c));
    var long: [token_max + 10]u8 = @splat('a');
    long[10] = '.';
    long[20] = '.';
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("api.openai.com", &long));
}

test "a token is read only on OpenAI's hosts, and only when written strictly" {
    var adapter = Adapter.init(testing.allocator);
    const d = adapter.decoders();
    const claim = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"}}";
    var b: [1024]u8 = undefined;
    const good = makeToken(&b, claim);
    for ([_][]const u8{ "chatgpt.com", "api.openai.com", "API.OpenAI.com.", "ab.chatgpt.com" }) |host| {
        try testing.expectEqualStrings("acct-1", d.accountOf(host, good) orelse return error.TestUnexpectedResult);
    }
    for ([_][]const u8{ "api.anthropic.com", "evilopenai.com", "openai.com.evil.net", "chatgpt.co", "", "." }) |host| {
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf(host, good));
    }
    var c: [1024]u8 = undefined;
    const refused = [_][]const u8{
        // alg none, in any case, or missing, empty, twice, not a string.
        makeTokenWith(&c, "{\"alg\":\"none\"}", claim, "s"),
    };
    for (refused) |t| try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", t));
    const headers = [_][]const u8{
        "{\"alg\":\"NoNe\"}",
        "{\"typ\":\"JWT\"}",
        "{\"alg\":\"\"}",
        "{\"alg\":\"RS256\",\"alg\":\"none\"}",
        "{\"alg\":7}",
        "{\"x\":{\"alg\":\"RS256\"}}",
        "{\"alg\":\"RS\\ud800\"}",
        "not json",
    };
    for (headers) |h| {
        var hb: [1024]u8 = undefined;
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", makeTokenWith(&hb, h, claim, "sig")));
    }
    // A payload with bytes that are not UTF-8, or a UTF-16 half alone.
    const payloads = [_][]const u8{
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-\xff\"}}",
        "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-1\"},\"x\":\"\\ud800\"}",
    };
    for (payloads) |p| {
        var pb: [1024]u8 = undefined;
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", makeToken(&pb, p)));
    }
    // Segments not written one way only: an empty signature, padding, a stray character,
    // whitespace, a length no bytes give, bits past the last byte, a fourth segment.
    var e: [1024]u8 = undefined;
    const empty_sig = makeTokenWith(&e, "{\"alg\":\"RS256\"}", claim, "");
    try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", empty_sig));
    var forms: [6][1100]u8 = undefined;
    const variants = [_][]const u8{ "=", "==", " ", "!", "A", ".sig" };
    for (variants, &forms) |v, *f| {
        @memcpy(f[0..good.len], good);
        @memcpy(f[good.len..][0..v.len], v);
        try testing.expectEqual(@as(?[]const u8, null), d.accountOf("chatgpt.com", f[0 .. good.len + v.len]));
    }
    try testing.expect(canonicalB64("AA"));
    try testing.expect(!canonicalB64("AB"));
    try testing.expect(canonicalB64("AAA"));
    try testing.expect(!canonicalB64("AAB"));
    try testing.expect(!canonicalB64("AAAAA"));
    try testing.expect(!canonicalB64("AA=="));
}

test "a line at the sink's longest, of characters and backslashes, reaches the record whole and valid" {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.Pipe;
    defer _ = std.c.close(fds[0]);
    var record: boundary.record.Record = .{ .fd = fds[1], .gpa = testing.allocator, .computer = "c1" };
    var rs: boundary.relay.RecordSink = .{ .record = &record, .conn = 1, .request = 2 };
    var ls: LineSink = .{ .sink = rs.sink(), .side = .request };
    // 500 backslashes, each written `\\` on the line and `\\\\` in the record, and 500 "é".
    var text: [1500]u8 = undefined;
    @memset(text[0..500], '\\');
    for (0..500) |i| @memcpy(text[500 + 2 * i ..][0..2], "é");
    ls.fact(.{ .model_asked = &text });
    _ = std.c.close(fds[1]);
    var got: [8192]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const rc = std.c.read(fds[0], got[n..].ptr, got.len - n);
        if (rc <= 0) break;
        n += @intCast(rc);
    }
    const line = got[0..n];
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();
    const fact = switch (parsed.value) {
        .object => |o| o.get("fact") orelse return error.TestUnexpectedResult,
        else => return error.TestUnexpectedResult,
    };
    var want: [2100]u8 = undefined;
    const prefix = "model_asked=";
    @memcpy(want[0..prefix.len], prefix);
    @memset(want[prefix.len..][0..1000], '\\');
    @memcpy(want[prefix.len + 1000 ..][0..1000], text[500..]);
    switch (fact) {
        .string => |s| try testing.expectEqualStrings(want[0 .. prefix.len + 2000], s),
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(prefix.len + 2000 <= line_max);
}
