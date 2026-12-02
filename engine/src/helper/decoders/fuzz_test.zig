//! Every reader of the decoders, as a fuzz target (`fuzz-untrusted-parsers`): the JSON
//! tokenizer, the four format decoders on both sides of a call, the event reader under them, and
//! the reader's view of escaped text. A target takes any bytes without a crash, a hang or a broken
//! assertion, and checks what it reads against something else: Zig's own JSON scanner, or the
//! same reader fed the same bytes in other pieces. `zig build test` runs each on its corpus;
//! `zig build test-decoders --fuzz` fuzzes them where the system supports it.
//!
//! Who runs each tool a request turns on is a rule that must hold on every path, so it has a
//! model-based test of its own: random lists of tools, written in every spelling the formats
//! allow, are read one tool more at a time and checked against a reference model after every
//! step.
//!
//! Tests planted with a broken reader show the targets catch it (`check-must-catch-a-fault`).
//!
//! An input is two slices: the bytes under test, and eight bytes that decide how they are cut
//! into pieces and which variant runs.

const std = @import("std");
const decoders = @import("decoders.zig");
const trace = @import("trace.zig");
const json = decoders.json;
const sse = decoders.sse;
const tools = decoders.tools;
const unescape = decoders.unescape;
const anthropic = decoders.anthropic;
const responses = decoders.responses;
const chat = decoders.chat;
const gemini = decoders.gemini;
const Format = decoders.Format;
const Smith = std.testing.Smith;
const testing = std.testing;
const gpa = testing.allocator;

const Input = struct {
    data: []const u8,
    knob: u64,
};

fn take(smith: *Smith, buf: []u8) Input {
    const n = smith.sliceWithHash(buf, 0x5101);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5102);
    return .{ .data = buf[0..n], .knob = std.mem.readInt(u64, &knob, .little) };
}

/// A corpus entry as `take` reads it.
fn entry(list: *std.ArrayList([]const u8), data: []const u8, knob: u64) error{OutOfMemory}!void {
    const out = try gpa.alloc(u8, 4 + data.len + 4 + 8);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..][0..data.len], data);
    std.mem.writeInt(u32, out[4 + data.len ..][0..4], 8, .little);
    std.mem.writeInt(u64, out[8 + data.len ..][0..8], knob, .little);
    try list.append(gpa, out);
}

fn freeCorpus(list: *std.ArrayList([]const u8)) void {
    for (list.items) |e| gpa.free(e);
    list.deinit(gpa);
}

/// Every seed, once for each of the 16 variants the knob's high bits pick.
fn corpusOf(list: *std.ArrayList([]const u8), seeds: []const []const u8) error{OutOfMemory}!void {
    for (seeds, 0..) |seed, i| {
        for (0..16) |variant| {
            const knob = (@as(u64, variant) << 56) | (0x9E3779B97F4A7C15 *% @as(u64, i + 1));
            try entry(list, seed, knob);
        }
    }
}

/// The next piece's size: 1 to `max`, and now and then the whole rest.
fn piece(r: std.Random, left: usize, max: usize) usize {
    if (r.uintLessThan(u8, 16) == 0) return left;
    return @min(left, 1 + r.uintLessThan(usize, max));
}

/// How bytes reach a reader: the real way, or broken on purpose by a planted test.
const Feed = *const fn (body: *Body, bytes: []const u8) void;

fn feedAsTheyCome(body: *Body, bytes: []const u8) void {
    body.plain(bytes);
}

// ---------------------------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------------------------

/// Whether `data` holds a `\u` escape of a UTF-16 half (`\uD800` to `\uDFFF`, either case).
fn hasSurrogateEscape(data: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, data, i, "\\u")) |at| : (i = at + 1) {
        if (at + 4 > data.len) return false;
        const a = std.ascii.toLower(data[at + 2]);
        const b = std.ascii.toLower(data[at + 3]);
        if (a == 'd' and ((b >= '8' and b <= '9') or (b >= 'a' and b <= 'f'))) return true;
    }
    return false;
}

fn checkJson(data: []const u8, knob: u64) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    var theirs: std.ArrayList(u8) = .empty;
    defer theirs.deinit(gpa);

    const mine: ?json.Error = if (trace.traceOf(gpa, data, null, 0, &whole)) |_| null else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax, error.TooDeep, error.NumberTooLong => |e| e,
    };
    // Read in pieces, a document gives the same events, or the same refusal.
    const cut: ?json.Error = if (trace.traceOf(gpa, data, prng.random(), 7, &pieces)) |_| null else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax, error.TooDeep, error.NumberTooLong => |e| e,
    };
    try testing.expectEqual(mine, cut);
    // Zig's own scanner reads the same document the same way.
    const std_ok = try trace.stdTrace(gpa, data, &theirs);
    if (mine) |err| {
        // The scanner has no limit of depth or of a number's length; this tokenizer has both.
        if (std_ok) switch (err) {
            error.TooDeep, error.NumberTooLong => {},
            error.Syntax => return error.RefusedWhatTheScannerReads,
        };
    } else {
        try testing.expectEqualStrings(whole.items, pieces.items);
        if (std_ok) {
            try testing.expectEqualStrings(theirs.items, whole.items);
        } else {
            // The two differences kept on purpose, both read the way the hosts' readers read
            // them, and refused by the scanner: bytes that are not UTF-8 pass here as they are,
            // and a UTF-16 half alone is read as U+FFFD.
            try testing.expect(!std.unicode.utf8ValidateSlice(data) or hasSurrogateEscape(data));
        }
    }
}

fn fuzzJson(_: void, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const in = take(smith, &buf);
    try checkJson(in.data, in.knob);
}

const json_seeds = [_][]const u8{
    "{\"a\":[1,2,{\"b\":null}],\"c\":\"x\\ny\\u00e9\\ud83d\\ude00\",\"d\":-1.5e-7,\"\":{}}",
    "[[[[[[[[[[[[[[[[\"deep\"]]]]]]]]]]]]]]]]",
    "  [ true , false , null , 0 , -0 , 1E+2 ]  ",
    "\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"",
    "{\"k\":\"\xc3\xa9\xf0\x9f\x98\x80\"}",
    "{\"s\":\"\\ud800\",\"t\":\"\\udc00\\ud83d\\ude00\\ud83dx\"}",
    "{\"a\":1}{",
};

test "fuzz: json" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &json_seeds);
    try testing.fuzz({}, fuzzJson, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// The four formats
// ---------------------------------------------------------------------------------------------

const Lines = trace.Lines;
const Body = decoders.Body(Lines);

/// What a body read gave, besides its facts.
const Outcome = struct {
    reply: decoders.ReplyRead,
    request: decoders.Unreadable!decoders.RequestRead,
};

fn runBody(format: Format, side: decoders.Side, framing: decoders.Framing, data: []const u8, r: ?std.Random, feed: Feed, out: *std.ArrayList(u8)) anyerror!Outcome {
    out.clearRetainingCapacity();
    var lines: Lines = .{ .out = out, .gpa = gpa };
    defer lines.deinit();
    const body = try gpa.create(Body);
    defer gpa.destroy(body);
    body.init(format, side, framing, &lines);
    var at: usize = 0;
    while (at < data.len) {
        const n = if (r) |x| piece(x, data.len - at, 9) else data.len - at;
        feed(body, data[at..][0..n]);
        at += n;
    }
    body.finish();
    if (lines.failed) return error.OutOfMemory;
    return .{ .reply = body.reply(), .request = body.request() };
}

fn checkFormats(data: []const u8, knob: u64, feed: Feed) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    const format: Format = switch ((knob >> 56) & 3) {
        0 => .anthropic_messages,
        1 => .openai_responses,
        2 => .openai_chat,
        else => .gemini,
    };
    const side: decoders.Side = if ((knob >> 58) & 1 == 0) .request else .reply;
    const events = (knob >> 59) & 1 == 1;
    const framing: decoders.Framing = switch (side) {
        .request => .json,
        .reply => if (events) .events else .json,
    };
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    const a = try runBody(format, side, framing, data, null, feedAsTheyCome, &whole);
    const b = try runBody(format, side, framing, data, prng.random(), feed, &pieces);
    // The facts, what could not be read and the verdict on a request do not depend on how the
    // bytes were cut.
    try testing.expectEqualStrings(whole.items, pieces.items);
    try testing.expectEqual(a.reply, b.reply);
    if (a.request) |x| {
        const y = b.request catch return error.VerdictDependsOnPieces;
        try testing.expectEqual(x, y);
        // A request read cleanly had no document it could not read.
        try testing.expectEqual(@as(u64, 0), a.reply.unread);
    } else |err| {
        try testing.expectError(err, b.request);
    }
    // What comes out is never more than what went in, with the lines each fact takes.
    try testing.expect(a.reply.documents <= data.len);
}

fn fuzzFormats(_: void, smith: *Smith) anyerror!void {
    var buf: [8192]u8 = undefined;
    const in = take(smith, &buf);
    try checkFormats(in.data, in.knob, feedAsTheyCome);
}

const format_seeds = [_][]const u8{
    anthropic.sample_request,
    anthropic.sample_reply,
    responses.sample_request,
    responses.sample_reply,
    chat.sample_request,
    chat.sample_reply,
    gemini.sample_request,
    gemini.sample_reply,
    "data: " ++ anthropic.sample_stream[0] ++ "\n\ndata: " ++ anthropic.sample_stream[9] ++ "\n\ndata: " ++ anthropic.sample_stream[12] ++ "\n\ndata: " ++ anthropic.sample_stream[13] ++ "\n\ndata: " ++ anthropic.sample_stream[14] ++ "\n\n",
    "data: " ++ responses.sample_stream[0] ++ "\n\ndata: " ++ responses.sample_stream[8] ++ "\n\ndata: " ++ responses.sample_stream[9] ++ "\n\n",
    "data: " ++ chat.sample_stream[1] ++ "\n\ndata: " ++ chat.sample_stream[3] ++ "\n\ndata: " ++ chat.sample_stream[4] ++ "\n\ndata: " ++ chat.sample_stream[5] ++ "\n\ndata: [DONE]\n\n",
    "data: " ++ gemini.sample_stream[1] ++ "\r\n\r\ndata: " ++ gemini.sample_stream[2] ++ "\r\n\r\n",
    "{\"model\":\"m\",\"tools\":[{\"type\":\"web_search_20250305\"},{\"typ\\u0065\":\"custom\",\"type\":\"x\"}],\"mcp_servers\":[{\"name\":\"s\"}]}",
    "{\"contents\":[],\"tools\":[{\"googleSearch\":{},\"functionDeclarations\":[{\"name\":\"f\"}]},{\"newKind\":1}]}",
    "{\"model\":\"sonar-pro\",\"plugins\":[{\"id\":\"web\"}],\"messages\":[]}",
    "{\"model\":\"m\",\"prompt\":{\"id\":\"p\"},\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"container_auto\"}}]}",
    "{\"contents\":[],\"cachedContent\":\"cachedContents/x\"}",
    "{\"model\":\"m\",\"web_search_options\":{},\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"f\"}}]}",
    "{\"system\":\"\\ud800\",\"model\":\"m\",\"messages\":[{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"\\udc00\"}]}]}",
};

test "fuzz: formats" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &format_seeds);
    try testing.fuzz({}, fuzzFormats, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------------------------

const Tape = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,

    pub fn data(t: *Tape, bytes: []const u8) void {
        t.out.appendSlice(gpa, bytes) catch |err| switch (err) {
            error.OutOfMemory => t.failed = true,
        };
    }
    pub fn dispatch(t: *Tape) void {
        t.out.append(gpa, 0) catch |err| switch (err) {
            error.OutOfMemory => t.failed = true,
        };
    }
};

fn checkEvents(data: []const u8, knob: u64) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    var whole: Tape = .{};
    defer whole.out.deinit(gpa);
    var pieces: Tape = .{};
    defer pieces.out.deinit(gpa);
    var a: sse.Reader = .{};
    a.feed(data, &whole);
    var b: sse.Reader = .{};
    var at: usize = 0;
    while (at < data.len) {
        const n = piece(prng.random(), data.len - at, 5);
        b.feed(data[at..][0..n], &pieces);
        at += n;
    }
    if (whole.failed or pieces.failed) return error.OutOfMemory;
    try testing.expectEqualSlices(u8, whole.out.items, pieces.out.items);
    // Data never grows: what comes out is no longer than what went in.
    try testing.expect(whole.out.items.len <= data.len + 1);
}

fn fuzzEvents(_: void, smith: *Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const in = take(smith, &buf);
    try checkEvents(in.data, in.knob);
}

const event_seeds = [_][]const u8{
    "event: a\ndata: {\"x\":1}\n\ndata: one\ndata: two\n\n: comment\r\ndata: crlf\r\n\r\n",
    "\xEF\xBB\xBFdata: after a mark\n\nid: 1\nretry: 5\ndata\n\ndata:no space\r\rdata: [DONE]\n\n",
    "\xEF\xBBdata: x\n\n\xEF\xBB\xBFdata: y\n\n",
};

test "fuzz: events" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &event_seeds);
    try testing.fuzz({}, fuzzEvents, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// The reader's view of escaped text
// ---------------------------------------------------------------------------------------------

const ViewByte = struct { b: u8, from: u64, to: u64, escaped: bool };

/// A sink that takes the view byte by byte.
const Bytes = struct {
    out: std.ArrayList(ViewByte) = .empty,
    failed: bool = false,
    pub fn view(s: *Bytes, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(gpa, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch |err| switch (err) {
            error.OutOfMemory => s.failed = true,
        };
    }
};

/// A sink that also takes runs, as the boundary's own sinks do.
const Runs = struct {
    out: std.ArrayList(ViewByte) = .empty,
    failed: bool = false,
    pub fn view(s: *Runs, b: u8, from: u64, to: u64, esc: bool) void {
        s.out.append(gpa, .{ .b = b, .from = from, .to = to, .escaped = esc }) catch |err| switch (err) {
            error.OutOfMemory => s.failed = true,
        };
    }
    pub fn viewRun(s: *Runs, run: []const u8, from: u64, dropped: bool) void {
        for (run, 0..) |b, k| s.view(b, from + k, from + k + 1, dropped and k == 0);
    }
};

fn viewInPieces(comptime Sink: type, text: []const u8, nest: bool, rnd: ?std.Random) anyerror!std.ArrayList(ViewByte) {
    var sink: Sink = .{};
    var u: unescape.Unescaper = .{ .opts = .{ .nest = nest } };
    var at: usize = 0;
    while (at < text.len) {
        const n = if (rnd) |r| @min(text.len - at, 1 + r.uintLessThan(usize, 9)) else text.len;
        u.feed(text[at..][0..n], &sink);
        at += n;
    }
    u.finish(&sink);
    if (sink.failed) {
        sink.out.deinit(gpa);
        return error.OutOfMemory;
    }
    return sink.out;
}

fn checkView(text: []const u8, knob: u64) anyerror!void {
    var prng = std.Random.DefaultPrng.init(knob);
    for ([_]bool{ false, true }) |nest| {
        var whole = try viewInPieces(Bytes, text, nest, null);
        defer whole.deinit(gpa);
        var pieces = try viewInPieces(Runs, text, nest, prng.random());
        defer pieces.deinit(gpa);
        try testing.expectEqualSlices(ViewByte, whole.items, pieces.items);
        // Each byte names text no longer than the bound, in order: the bytes of one escape
        // name the same text, and the next byte starts where they end.
        for (whole.items, 0..) |v, i| {
            try testing.expect(v.to > v.from and v.to - v.from <= unescape.Unescaper.text_per_byte);
            if (i > 0) {
                const p = whole.items[i - 1];
                try testing.expect((v.from == p.from and v.to == p.to) or v.from >= p.to);
            }
        }
    }
}

fn fuzzView(_: void, smith: *Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const in = take(smith, &buf);
    try checkView(in.data, in.knob);
}

const view_seeds = [_][]const u8{
    "a%5C%2Fb %5Cu002Bc a\\u00252Fb a%25252Fb a&amp;#x2F;b %26%2347%3Bc",
    "a&#x000000002F;b&#0000000043;c a&#43b&#x2F;c&#61 a&sol;b&plus;c&equals;d",
    "\xff\xfek\x00e\x00y\x00=\x00a\x00/\x00b\x00 data: x\r\ndata: y\n\\n\\r",
};

test "fuzz: the view of escaped text" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try corpusOf(&corpus, &view_seeds);
    try testing.fuzz({}, fuzzView, .{ .corpus = corpus.items });
}

test "the view is the same in any pieces and through either sink, on random text of escapes" {
    // Wave 5's bounded fuzzing of the view, kept as a test.
    const alphabet = "%%%\\\\\\&&&#;xXuU0123456789abcdefABCDEF/+=nrtd:a s\r\n\x00lgtamp";
    var prng = std.Random.DefaultPrng.init(20261202);
    const rnd = prng.random();
    var text: [240]u8 = undefined;
    for (0..2_000) |i| {
        const len = 1 + rnd.uintLessThan(usize, text.len);
        for (text[0..len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        try checkView(text[0..len], i);
    }
}

// ---------------------------------------------------------------------------------------------
// Who runs each tool: a model-based test
// ---------------------------------------------------------------------------------------------

/// A tool as a request writes it, and what a reader must count of it.
const Written = struct { text: []const u8, count: tools.Count };

const anthropic_tools = [_]Written{
    .{ .text = "{\"name\":\"t\",\"input_schema\":{\"type\":\"object\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"custom\",\"name\":\"t\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"bash_20250124\",\"name\":\"bash\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"text_edit\\u006fr_20250728\",\"name\":\"e\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"web_fetch_20250910\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"code_execution_20250825\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"typ\\u0065\":\"web_search_20250305\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"custom\",\"type\":\"web_search_20250305\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"bash_2025x\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":7}", .count = .{ .unknown = 1 } },
    .{ .text = "\"web_search\"", .count = .{ .unknown = 1 } },
};
const responses_tools = [_]Written{
    .{ .text = "{\"type\":\"function\",\"name\":\"f\",\"parameters\":{\"type\":\"object\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"custom\",\"name\":\"c\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"local_shell\"}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"shell\",\"environment\":{\"type\":\"local\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"environment\":{\"type\":\"container_auto\"},\"type\":\"shell\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"shell\",\"environment\":{}}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"web_search\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"web_se\\u0061rch_preview\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"mcp\",\"server_label\":\"s\",\"server_url\":\"https://s\"}", .count = .{ .provider = 1 } },
    .{ .text = "{\"type\":\"file_search\",\"vector_store_ids\":[]}", .count = .{ .provider = 1 } },
    .{ .text = "{\"name\":\"no_type\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"functions\"}", .count = .{ .unknown = 1 } },
};
const chat_tools = [_]Written{
    .{ .text = "{\"type\":\"function\",\"function\":{\"name\":\"f\",\"parameters\":{\"type\":\"object\"}}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"custom\",\"custom\":{\"name\":\"c\"}}", .count = .{ .program = 1 } },
    .{ .text = "{\"type\":\"web_search\"}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"function\":{\"name\":\"f\"}}", .count = .{ .unknown = 1 } },
    .{ .text = "{\"type\":\"function\",\"type\":\"function\"}", .count = .{ .unknown = 1 } },
};
const gemini_tools = [_]Written{
    .{ .text = "{\"functionDeclarations\":[{\"name\":\"a\"}]}", .count = .{ .program = 1 } },
    .{ .text = "{\"function_declarations\":[{\"name\":\"a\"},{\"name\":\"b\"}]}", .count = .{ .program = 2 } },
    .{ .text = "{\"googleSearch\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"google_search\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"urlContext\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"g\\u006fogleSearch\":{}}", .count = .{ .provider = 1 } },
    .{ .text = "{\"codeExecution\":{},\"functionDeclarations\":[]}", .count = .{ .provider = 1 } },
    .{ .text = "{\"newThing\":{}}", .count = .{ .unknown = 1 } },
    .{ .text = "\"googleSearch\"", .count = .{ .unknown = 1 } },
};

fn writtenOf(format: Format) []const Written {
    return switch (format) {
        .anthropic_messages => &anthropic_tools,
        .openai_responses => &responses_tools,
        .openai_chat => &chat_tools,
        .gemini => &gemini_tools,
    };
}

/// The reference model: what a request with these tools turns on, counted by who runs them.
fn modelCount(list: []const Written) tools.Count {
    var c: tools.Count = .{};
    for (list) |w| {
        c.program += w.count.program;
        c.provider += w.count.provider;
        c.unknown += w.count.unknown;
    }
    return c;
}

/// Writes a request in `format` holding `list`, the tools split at `split` between two `tools`
/// keys of one object, as a reader that takes the last key would not see the first.
fn writeRequest(format: Format, list: []const Written, split: usize, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    const head = switch (format) {
        .anthropic_messages => "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]",
        .openai_responses => "{\"model\":\"m\",\"input\":[{\"type\":\"message\",\"role\":\"user\",\"content\":\"hi\"}]",
        .openai_chat => "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]",
        .gemini => "{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"hi\"}]}]",
    };
    try out.appendSlice(gpa, head);
    const parts = [2][]const Written{ list[0..split], list[split..] };
    for (parts) |part| {
        try out.appendSlice(gpa, ",\"tools\":[");
        for (part, 0..) |w, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, w.text);
        }
        try out.append(gpa, ']');
    }
    try out.append(gpa, '}');
}

/// How a request's tools are counted: by the decoders, or broken on purpose by a planted test.
const CountTools = *const fn (format: Format, request: []const u8, rnd: std.Random) anyerror!tools.Count;

fn countByDecoder(format: Format, request: []const u8, rnd: std.Random) anyerror!tools.Count {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const outcome = try runBody(format, .request, .json, request, rnd, feedAsTheyCome, &out);
    const read = try outcome.request;
    // Each tool is told as a fact, as many as are counted.
    var told: u64 = 0;
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "tool_declared ")) told += 1;
    }
    try testing.expectEqual(read.tools.total(), told);
    return read.tools;
}

/// Random lists of tools, each read one tool more at a time, in random pieces, and checked
/// against the model after every step.
fn checkTools(seed: u64, rounds: usize, count: CountTools) anyerror!void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(gpa);
    var list: [10]Written = undefined;
    for (0..rounds) |_| {
        const format: Format = switch (rnd.uintLessThan(u8, 4)) {
            0 => .anthropic_messages,
            1 => .openai_responses,
            2 => .openai_chat,
            else => .gemini,
        };
        const written = writtenOf(format);
        const n = rnd.uintAtMost(usize, list.len);
        for (list[0..n]) |*w| w.* = written[rnd.uintLessThan(usize, written.len)];
        for (0..n + 1) |step| {
            const split = rnd.uintAtMost(usize, step);
            try writeRequest(format, list[0..step], split, &request);
            const want = modelCount(list[0..step]);
            const got = try count(format, request.items, rnd);
            try testing.expectEqual(want, got);
            try testing.expectEqual(want.pastBoundary(), got.pastBoundary());
        }
    }
}

test "who runs each tool, on random lists of tools in every spelling, against a model" {
    try checkTools(20261202, 300, countByDecoder);
}

// ---------------------------------------------------------------------------------------------
// Planted: the targets catch a reader that is broken
// ---------------------------------------------------------------------------------------------

test "planted: a reader that takes a kind Silo does not know for the program's is caught" {
    const lenient = struct {
        fn count(format: Format, request: []const u8, rnd: std.Random) anyerror!tools.Count {
            var c = try countByDecoder(format, request, rnd);
            c.program += c.unknown;
            c.unknown = 0;
            return c;
        }
    }.count;
    try testing.expectError(error.TestExpectedEqual, checkTools(20261202, 300, lenient));
}

test "planted: a reader that loses a byte where the bytes were cut is caught" {
    const dropping = struct {
        fn feed(body: *Body, bytes: []const u8) void {
            body.plain(bytes[0 .. bytes.len - @intFromBool(bytes.len == 1)]);
        }
    }.feed;
    var caught = false;
    for (format_seeds, 0..) |seed, i| {
        for (0..16) |variant| {
            const knob = (@as(u64, variant) << 56) | (0x9E3779B97F4A7C15 *% @as(u64, i + 1));
            checkFormats(seed, knob, dropping) catch |err| switch (err) {
                error.TestExpectedEqual, error.VerdictDependsOnPieces, error.TestExpectedError, error.TestUnexpectedError => caught = true,
                else => return err,
            };
        }
    }
    try testing.expect(caught);
}
