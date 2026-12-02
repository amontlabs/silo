//! The decoders read whole calls: the format a path picks, each format's stream as events in
//! pieces of any size, a request refused when it cannot be read cleanly, a UTF-16 half alone,
//! the tools a request turns on and who runs them, the calls a reply says the provider ran, the
//! line between facts and the program's account, and the bounds of what is held. Several cases
//! are the regressions of the boundary's audits (`research/2026-12-01-boundary-wave3-hardening`,
//! `research/2026-12-02-boundary-and-storage-wave5-counter-audit`).

const std = @import("std");
const decoders = @import("decoders.zig");
const trace = @import("trace.zig");
const facts = decoders.facts;
const tools = decoders.tools;
const anthropic = decoders.anthropic;
const responses = decoders.responses;
const chat = decoders.chat;
const gemini = decoders.gemini;
const Format = decoders.Format;
const testing = std.testing;
const gpa = testing.allocator;

const Lines = trace.Lines;
const LinesBody = decoders.Body(Lines);

/// One side of a call read through a `Body`, whole or in pieces, and what it gave.
const Read = struct {
    out: std.ArrayList(u8) = .empty,
    lines: Lines,
    body: *LinesBody,

    fn init(r: *Read, format: Format, side: decoders.Side, framing: decoders.Framing) error{OutOfMemory}!void {
        r.* = .{ .lines = undefined, .body = try gpa.create(LinesBody) };
        r.lines = .{ .out = &r.out, .gpa = gpa };
        r.body.init(format, side, framing, &r.lines);
    }

    fn deinit(r: *Read) void {
        r.lines.deinit();
        r.out.deinit(gpa);
        gpa.destroy(r.body);
    }

    fn feed(r: *Read, bytes: []const u8, rnd: ?std.Random) void {
        var at: usize = 0;
        while (at < bytes.len) {
            const n = if (rnd) |x| @min(bytes.len - at, 1 + x.uintLessThan(usize, 11)) else bytes.len - at;
            r.body.plain(bytes[at..][0..n]);
            at += n;
        }
    }
};

/// Reads a request whole and in pieces, and returns what the whole reading gave. Both readings
/// must agree, on the facts and on the verdict.
fn request(format: Format, bytes: []const u8, out: *std.ArrayList(u8)) (decoders.Unreadable || error{ OutOfMemory, TestUnexpectedResult, TestExpectedEqual, TestExpectedError, TestUnexpectedError })!decoders.RequestRead {
    var prng = std.Random.DefaultPrng.init(bytes.len);
    var whole: Read = undefined;
    try whole.init(format, .request, .json);
    defer whole.deinit();
    whole.feed(bytes, null);
    whole.body.finish();
    try testing.expect(!whole.lines.failed);
    for (0..20) |_| {
        var cut: Read = undefined;
        try cut.init(format, .request, .json);
        defer cut.deinit();
        cut.feed(bytes, prng.random());
        cut.body.finish();
        try testing.expectEqualStrings(whole.out.items, cut.out.items);
        const a = whole.body.request();
        const b = cut.body.request();
        if (a) |x| {
            const y = b catch return error.TestUnexpectedResult;
            try testing.expectEqual(x, y);
        } else |e| {
            try testing.expectError(e, b);
        }
    }
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, whole.out.items);
    return whole.body.request();
}

test "the format follows the path" {
    const expectFormat = struct {
        fn f(want: Format, path: []const u8) !void {
            const r = decoders.route(path) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(want, r.format);
        }
    }.f;
    try expectFormat(.anthropic_messages, "/v1/messages");
    try expectFormat(.openai_responses, "/v1/responses");
    try expectFormat(.openai_responses, "/backend-api/codex/responses");
    try expectFormat(.openai_chat, "/v1/chat/completions");
    try expectFormat(.gemini, "/v1beta/models/gemini-3-pro:streamGenerateContent");
    const g = decoders.route("/v1beta/models/gemini-3-pro:generateContent") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("gemini-3-pro", g.model orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(?decoders.Route, null), decoders.route("/v1/messages/count_tokens"));
    try testing.expectEqual(@as(?decoders.Route, null), decoders.route("/v1//messages"));
    try testing.expectEqual(@as(?decoders.Route, null), decoders.route("/v1/models"));
}

/// The documents of a sample stream, as the events a host sends.
fn asEvents(docs: []const []const u8, done: bool, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    for (docs) |doc| {
        try out.appendSlice(gpa, "event: message\ndata: ");
        try out.appendSlice(gpa, doc);
        try out.appendSlice(gpa, "\n\n");
    }
    if (done) try out.appendSlice(gpa, "data: [DONE]\n\n");
}

test "each format's sample stream, as events in pieces of any size, gives its facts" {
    const cases = [_]struct { Format, []const []const u8, bool, []const u8 }{
        .{ .anthropic_messages, &anthropic.sample_stream, false, anthropic.sample_stream_facts },
        .{ .openai_responses, &responses.sample_stream, false, responses.sample_stream_facts },
        .{ .openai_chat, &chat.sample_stream, true, chat.sample_stream_facts },
        .{ .gemini, &gemini.sample_stream, false, gemini.sample_stream_facts },
    };
    var prng = std.Random.DefaultPrng.init(121);
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (cases) |case| {
        try asEvents(case[1], case[2], &stream);
        for (0..60) |round| {
            var r: Read = undefined;
            try r.init(case[0], .reply, .events);
            defer r.deinit();
            r.feed(stream.items, if (round == 0) null else prng.random());
            r.body.finish();
            try testing.expectEqualStrings(case[3], r.out.items);
            const read = r.body.reply();
            try testing.expectEqual(@as(u64, 0), read.unread);
            try testing.expectEqual(@as(u64, case[1].len), read.documents);
        }
    }
}

test "an event of a reply that is not JSON is counted, and the events after it are read" {
    var r: Read = undefined;
    try r.init(.anthropic_messages, .reply, .events);
    defer r.deinit();
    r.body.plain("data: {\"type\":\"message_start\",\"message\":{\"model\":\"m1\"}}\n\n");
    r.body.plain("data: {not json}\n\n");
    r.body.plain("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n");
    r.body.plain("data: {\"type\":\"cut short");
    r.body.finish();
    try testing.expectEqualStrings("model_answered=m1\nstop=end_turn\n", r.out.items);
    const read = r.body.reply();
    try testing.expectEqual(@as(u64, 4), read.documents);
    try testing.expectEqual(@as(u64, 2), read.unread);
}

test "a request and a reply read whole" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const read = try request(.openai_chat, chat.sample_request, &out);
    try testing.expectEqualStrings(chat.sample_request_facts, out.items);
    try testing.expectEqual(@as(u64, 1), read.documents);
    try testing.expect(!read.toolsPastBoundary());

    var r: Read = undefined;
    try r.init(.gemini, .reply, .json);
    defer r.deinit();
    r.body.plain(gemini.sample_reply);
    r.body.finish();
    try testing.expectEqualStrings(gemini.sample_reply_facts, r.out.items);
}

test "a request that cannot be read cleanly is refused, by why, in every format" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const deep: [200]u8 = @splat('[');
    const long_number = "{\"max_tokens\":" ++ @as([80]u8, @splat('9')) ++ "}";
    const Case = struct { []const u8, decoders.Unreadable };
    const cases = [_]Case{
        .{ "{\"model\":\"m\",oops}", error.NotJson },
        .{ "{\"model\":\"m\"}{\"model\":\"n\"}", error.NotJson },
        .{ "{\"model\":\"m\"} trailing", error.NotJson },
        .{ "{\"model\":\"m\",\"a\":\"\x01\"}", error.NotJson },
        .{ "{\"model\":\"m\",\"messages\":[", error.CutShort },
        .{ "{\"model\":\"m\",\"s\":\"\\ud8", error.CutShort },
        .{ "", error.NoDocument },
        .{ &deep, error.TooDeep },
        .{ long_number, error.NumberTooLong },
    };
    for ([_]Format{ .anthropic_messages, .openai_responses, .openai_chat, .gemini }) |format| {
        for (cases) |case| {
            try testing.expectError(case[1], request(format, case[0], &out));
        }
        // The same request, read cleanly, is not refused.
        _ = try request(format, "{\"model\":\"m\"}", &out);
    }
}

test "a request's WebSocket messages: one that cannot be read refuses the whole" {
    var r: Read = undefined;
    try r.init(.openai_responses, .request, .messages);
    defer r.deinit();
    r.body.plain("{\"type\":\"response.create\",\"model\":\"m\"}");
    r.body.endDocument();
    _ = try r.body.request();
    r.body.plain("{\"type\":\"response.create\",");
    r.body.endDocument();
    r.body.finish();
    try testing.expectError(error.CutShort, r.body.request());
}

test "a UTF-16 half alone in a request is read as U+FFFD, counted, and the rest is read" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // Finding 7 of Wave 3: a half alone before the model hid the model from a reader that
    // stopped at it, while the provider read on.
    const doc = "{\"system\":\"\\ud800\",\"model\":\"claude-fable-5-2\",\"messages\":[{\"role\":\"user\",\"content\":\"\\udc00x\\ud83d\"}]," ++
        "\"tools\":[{\"type\":\"web_s\\u0065arch_20250305\",\"name\":\"web_search\"}]}";
    const read = try request(.anthropic_messages, doc, &out);
    try testing.expectEqual(@as(u32, 3), read.lone_halves);
    try testing.expect(std.mem.find(u8, out.items, "model_asked=claude-fable-5-2\n") != null);
    // What follows the halves is still read: the tool after them is the provider's.
    try testing.expect(read.toolsPastBoundary());
    try testing.expectEqual(@as(u32, 1), read.tools.provider);
    // A half alone in a key makes it another key, which is read as no key of the format.
    const in_key = try request(.anthropic_messages, "{\"mod\\ud800el\":\"m\",\"model\":\"n\"}", &out);
    try testing.expectEqual(@as(u32, 1), in_key.lone_halves);
    try testing.expectEqualStrings("model_asked=n\nprogram.messages=0\ntools=0\n", out.items);
    // A reply counts its halves too.
    var r: Read = undefined;
    try r.init(.openai_chat, .reply, .events);
    defer r.deinit();
    r.body.plain("data: {\"model\":\"\\ud800m\"}\n\ndata: {\"id\":\"\\udfff\"}\n\n");
    r.body.finish();
    try testing.expectEqual(@as(u32, 2), r.body.reply().lone_halves);
    try testing.expectEqualStrings("model_answered=\u{FFFD}m\nreply_id=\u{FFFD}\n", r.out.items);
}

/// A request in `format` that turns on the tools `list` writes, the way the format writes them.
fn withTools(comptime format: Format, comptime list: []const u8) []const u8 {
    return switch (format) {
        .anthropic_messages => "{\"model\":\"m\",\"messages\":[],\"tools\":[" ++ list ++ "]}",
        .openai_responses => "{\"model\":\"m\",\"input\":[],\"tools\":[" ++ list ++ "]}",
        .openai_chat => "{\"model\":\"m\",\"messages\":[],\"tools\":[" ++ list ++ "]}",
        .gemini => "{\"contents\":[],\"tools\":[" ++ list ++ "]}",
    };
}

test "the tools a request turns on, and who runs them, in every format" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const Case = struct { Format, []const u8, tools.Count };
    const cases = [_]Case{
        // Anthropic: a tool with no type is the program's; a type the provider runs, a type
        // Silo does not know, and a type written so two readers could read it differently.
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"name\":\"bash\",\"input_schema\":{\"type\":\"object\"}}"), .{ .program = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"custom\",\"name\":\"x\"},{\"type\":\"bash_20250124\",\"name\":\"bash\"}"), .{ .program = 2 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}"), .{ .provider = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"web_fetch_20250910\",\"name\":\"web_fetch\"},{\"type\":\"code_execution_20250825\"}"), .{ .provider = 2 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"teleport_20270101\",\"name\":\"t\"}"), .{ .unknown = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"typ\\u0065\":\"web_s\\u0065arch_20250305\"}"), .{ .provider = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":\"custom\",\"type\":\"web_search_20250305\"}"), .{ .unknown = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":[\"custom\"]}"), .{ .unknown = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"type\":null,\"name\":\"x\"}"), .{ .unknown = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "\"web_search\""), .{ .unknown = 1 } },
        .{ .anthropic_messages, withTools(.anthropic_messages, "[{\"type\":\"custom\"}]"), .{ .program = 1, .unknown = 1 } },
        .{ .anthropic_messages, "{\"tools\":[{\"name\":\"a\"}],\"tools\":[{\"type\":\"web_search_20250305\"}]}", .{ .program = 1, .provider = 1 } },
        .{ .anthropic_messages, "{\"tools\":{\"type\":\"web_search_20250305\"}}", .{ .unknown = 1 } },
        .{ .anthropic_messages, "{\"mcp_servers\":[{\"type\":\"url\",\"url\":\"https://mcp.example\",\"name\":\"x\"}],\"tools\":[]}", .{ .provider = 1 } },
        .{ .anthropic_messages, "{\"mcp_servers\":[],\"tools\":null}", .{} },
        // A key that only looks like `type` deep inside a tool's schema is not its kind.
        .{ .anthropic_messages, withTools(.anthropic_messages, "{\"name\":\"x\",\"input_schema\":{\"type\":\"web_search_20250305\",\"properties\":{\"type\":{\"type\":\"string\"}}}}"), .{ .program = 1 } },
        // OpenAI's Responses.
        .{ .openai_responses, withTools(.openai_responses, "{\"type\":\"function\",\"name\":\"f\"},{\"type\":\"custom\",\"name\":\"c\"}"), .{ .program = 2 } },
        .{ .openai_responses, withTools(.openai_responses, "{\"type\":\"web_search\"},{\"type\":\"mcp\",\"server_label\":\"x\",\"server_url\":\"https://x\"}"), .{ .provider = 2 } },
        .{ .openai_responses, withTools(.openai_responses, "{\"type\":\"file_search\"},{\"type\":\"code_interpreter\"},{\"type\":\"image_generation\"}"), .{ .provider = 3 } },
        .{ .openai_responses, withTools(.openai_responses, "{\"name\":\"f\"}"), .{ .unknown = 1 } },
        .{ .openai_responses, "{\"type\":\"response.create\",\"response\":{\"tools\":[{\"type\":\"web_search_preview\"}]}}", .{ .provider = 1 } },
        // OpenAI's Chat Completions: a function, and the search `web_search_options` asks for.
        .{ .openai_chat, withTools(.openai_chat, "{\"type\":\"function\",\"function\":{\"name\":\"f\"}}"), .{ .program = 1 } },
        .{ .openai_chat, withTools(.openai_chat, "{\"type\":\"web_search\"}"), .{ .unknown = 1 } },
        .{ .openai_chat, "{\"model\":\"m\",\"web_search_options\":{}}", .{ .provider = 1 } },
        .{ .openai_chat, "{\"model\":\"m\",\"web_search_options\":null}", .{} },
        // Google's: each key of a tool turns on one kind, as Google writes it or in snake case.
        .{ .gemini, withTools(.gemini, "{\"functionDeclarations\":[{\"name\":\"a\"},{\"name\":\"b\"}]}"), .{ .program = 2 } },
        .{ .gemini, withTools(.gemini, "{\"googleSearch\":{}},{\"url_context\":{}},{\"codeExecution\":{}}"), .{ .provider = 3 } },
        .{ .gemini, withTools(.gemini, "{\"function_declarations\":[{\"name\":\"a\"}],\"google_search\":{}}"), .{ .program = 1, .provider = 1 } },
        .{ .gemini, withTools(.gemini, "{\"g\\u006fogleSearch\":{}}"), .{ .provider = 1 } },
        .{ .gemini, withTools(.gemini, "{\"somethingNew\":{}}"), .{ .unknown = 1 } },
        .{ .gemini, withTools(.gemini, "{\"" ++ @as([60]u8, @splat('g')) ++ "\":{}}"), .{ .unknown = 1 } },
        .{ .gemini, withTools(.gemini, "\"googleSearch\""), .{ .unknown = 1 } },
        .{ .gemini, "{\"request\":{\"tools\":[{\"googleSearch\":{}}]}}", .{ .provider = 1 } },
        // A key of a tool turns on its kind once, whatever its value holds.
        .{ .gemini, withTools(.gemini, "{\"mcpServers\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"googleSearch\":[\"x\",\"y\"]}"), .{ .provider = 2 } },
    };
    for (cases, 0..) |case, i| {
        errdefer std.log.err("case {d}: {s}", .{ i, case[1] });
        const read = try request(case[0], case[1], &out);
        try testing.expectEqual(case[2], read.tools);
        try testing.expectEqual(case[2].provider > 0 or case[2].unknown > 0, read.toolsPastBoundary());
        // Each tool is told as a fact, and the count is the number told.
        var told: u64 = 0;
        var lines = std.mem.splitScalar(u8, out.items, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "tool_declared ")) told += 1;
        }
        try testing.expectEqual(case[2].total(), told);
    }
}

test "the calls a reply says the provider ran are told as the provider's" {
    const Case = struct { Format, decoders.Framing, []const u8, []const u8 };
    const cases = [_]Case{
        .{ .anthropic_messages, .json, "{\"content\":[{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_1\",\"name\":\"web_search\",\"input\":{\"query\":\"q\"}}," ++
            "{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_1\",\"content\":[]},{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"bash\",\"input\":{}}]}", "tool_call index=0 runs=provider kind=server_tool_use id=srvtoolu_1 name=web_search\ntool_input index=0 {\"query\":\"q\"}\n" ++
            "tool_call index=2 runs=program kind=tool_use id=toolu_2 name=bash\ntool_input index=2 {}\n" },
        .{ .anthropic_messages, .events, "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"mcp_tool_use\",\"id\":\"m1\",\"name\":\"lookup\",\"input\":{}}}\n\n" ++
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n", "tool_call index=0 runs=provider kind=mcp_tool_use id=m1 name=lookup\ntool_input index=0 \n" },
        .{ .openai_responses, .json, "{\"output\":[{\"type\":\"web_search_call\",\"id\":\"ws_1\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"q\"}}]}", "tool_call index=0 runs=provider kind=web_search_call id=ws_1 name=\ntool_input index=0 {\"type\":\"search\",\"query\":\"q\"}\n" },
        .{ .gemini, .json, "{\"candidates\":[{\"content\":{\"parts\":[{\"executableCode\":{\"language\":\"PYTHON\",\"code\":\"print(1)\"}},{\"codeExecutionResult\":{\"outcome\":\"OUTCOME_OK\"}}]}}]}", "tool_call index=0 runs=provider kind=executableCode id= name=\ntool_input index=0 {\"language\":\"PYTHON\",\"code\":\"print(1)\"}\n" },
    };
    var prng = std.Random.DefaultPrng.init(5);
    for (cases) |case| {
        for (0..30) |round| {
            var r: Read = undefined;
            try r.init(case[0], .reply, case[1]);
            defer r.deinit();
            r.feed(case[2], if (round == 0) null else prng.random());
            r.body.finish();
            try testing.expectEqualStrings(case[3], r.out.items);
        }
    }
}

/// Counts what a decoder gives on each side of the line.
const Sides = struct {
    facts: u64 = 0,
    accounts: u64 = 0,
    tool_results: u64 = 0,

    pub fn fact(s: *Sides, _: facts.Fact) void {
        s.facts += 1;
    }
    pub fn account(s: *Sides, a: facts.Account) void {
        s.accounts += 1;
        switch (a) {
            .tool_result => s.tool_results += 1,
            .messages, .previous_reply, .conversation, .client_tag, .cut => {},
        }
    }
};

test "a request's turns and tool results are the program's account, and a reply holds none" {
    const cases = [_]struct { Format, []const u8, []const u8, u64 }{
        .{ .anthropic_messages, anthropic.sample_request, anthropic.sample_reply, 2 },
        .{ .openai_responses, responses.sample_request, responses.sample_reply, 2 },
        .{ .openai_chat, chat.sample_request, chat.sample_reply, 1 },
        .{ .gemini, gemini.sample_request, gemini.sample_reply, 2 },
    };
    for (cases) |case| {
        var sides: Sides = .{};
        const body = try gpa.create(decoders.Body(Sides));
        defer gpa.destroy(body);
        body.init(case[0], .request, .json, &sides);
        body.plain(case[1]);
        body.finish();
        _ = try body.request();
        try testing.expectEqual(case[3], sides.tool_results);
        try testing.expect(sides.accounts > case[3]);
        // A reply is what the provider answered: all of it is facts.
        var answered: Sides = .{};
        body.init(case[0], .reply, .json, &answered);
        body.plain(case[2]);
        body.finish();
        try testing.expectEqual(@as(u64, 0), answered.accounts);
        try testing.expect(answered.facts > 0);
    }
}

/// Takes facts and accounts and holds nothing.
const Discard = struct {
    pub fn fact(_: *Discard, _: facts.Fact) void {}
    pub fn account(_: *Discard, _: facts.Account) void {}
};

test "what a decoder holds is fixed: a string of any length passes in pieces" {
    // Every buffer is part of the reader, whose size does not depend on what it reads.
    comptime std.debug.assert(@sizeOf(decoders.Body(Discard)) < 64 * 1024);
    var sink: Discard = .{};
    const body = try gpa.create(decoders.Body(Discard));
    defer gpa.destroy(body);
    body.init(.anthropic_messages, .request, .json, &sink);
    body.plain("{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":\"");
    const chunk: [4096]u8 = @splat('a');
    for (0..512) |_| body.plain(&chunk);
    body.plain("\"}],\"tools\":[{\"type\":\"web_search_20250305\"}]}");
    body.finish();
    const read = try body.request();
    try testing.expectEqual(@as(u32, 1), read.tools.provider);
    // An event's data of any length passes the same way.
    body.init(.openai_chat, .reply, .events, &sink);
    body.plain("data: {\"id\":\"");
    for (0..512) |_| body.plain(&chunk);
    body.plain("\"}\n\n");
    body.finish();
    try testing.expectEqual(@as(u64, 0), body.reply().unread);
}

// ---------------------------------------------------------------------------------------------
// Round 2 of the review
// ---------------------------------------------------------------------------------------------

/// Reads `bytes` as a request of `format`, and says what it turns on past the boundary.
fn expectTools(format: Format, bytes: []const u8, want: tools.Count) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const read = try request(format, bytes, &out);
    try testing.expectEqual(want, read.tools);
    try testing.expectEqual(want.pastBoundary(), read.toolsPastBoundary());
}

test "a Chat Completions request for a search model or with plugins reaches past the boundary" {
    const search = [_][]const u8{ "gpt-5-search-api", "gpt-4o-search-preview", "GPT-4O-Search-Preview", "openai/gpt-5:online", "sonar", "sonar-pro", "perplexity/sonar-deep-research" };
    for (search) |name| {
        var buf: [128]u8 = undefined;
        const doc = try std.fmt.bufPrint(&buf, "{{\"model\":\"{s}\",\"messages\":[]}}", .{name});
        try expectTools(.openai_chat, doc, .{ .provider = 1 });
        try expectTools(.openai_responses, doc, .{ .provider = 1 });
    }
    // A model written with an escape, and in pieces, is the same model.
    try expectTools(.openai_chat, "{\"model\":\"sonar\\u002dpro\",\"messages\":[]}", .{ .provider = 1 });
    for ([_][]const u8{ "gpt-5", "gpt-5-mini", "research-model", "claude-fable-5-2" }) |name| {
        var buf: [128]u8 = undefined;
        const doc = try std.fmt.bufPrint(&buf, "{{\"model\":\"{s}\",\"messages\":[]}}", .{name});
        try expectTools(.openai_chat, doc, .{});
    }
    try expectTools(.openai_chat, "{\"model\":\"m\",\"plugins\":[{\"id\":\"web\",\"max_results\":3}]}", .{ .provider = 1 });
    try expectTools(.openai_chat, "{\"model\":\"m\",\"plugins\":[{\"id\":\"file-parser\"},{\"id\":\"web\"}]}", .{ .provider = 1, .unknown = 1 });
    try expectTools(.openai_chat, "{\"model\":\"m\",\"plugins\":[{\"max_results\":3}]}", .{ .unknown = 1 });
    try expectTools(.openai_chat, "{\"model\":\"m\",\"plugins\":[\"web\"]}", .{ .unknown = 1 });
    try expectTools(.openai_chat, "{\"model\":\"m\",\"plugins\":{\"id\":\"web\"}}", .{ .unknown = 1 });
    try expectTools(.openai_chat, "{\"model\":\"m\",\"plugins\":[]}", .{});
    try expectTools(.openai_chat, "{\"model\":\"m\",\"plugins\":null}", .{});
    try expectTools(.openai_responses, "{\"model\":\"m\",\"input\":[],\"plugins\":[{\"id\":\"web\"}]}", .{ .provider = 1 });
}

test "a Google request that carries cachedContent may hold the provider's tools" {
    try expectTools(.gemini, "{\"contents\":[],\"cachedContent\":\"cachedContents/abc\"}", .{ .unknown = 1 });
    try expectTools(.gemini, "{\"contents\":[],\"cached_content\":\"cachedContents/abc\"}", .{ .unknown = 1 });
    try expectTools(.gemini, "{\"request\":{\"contents\":[],\"cachedContent\":\"cachedContents/abc\"}}", .{ .unknown = 1 });
    try expectTools(.gemini, "{\"contents\":[],\"cachedContent\":null}", .{});
    try expectTools(.gemini, "{\"contents\":[],\"tools\":[{\"googleSearch\":{}}],\"cachedContent\":\"c\"}", .{ .provider = 1, .unknown = 1 });
}

test "a Responses request with a saved prompt may hold the provider's tools" {
    try expectTools(.openai_responses, "{\"model\":\"m\",\"prompt\":{\"id\":\"pmpt_1\",\"version\":\"2\"},\"input\":[]}", .{ .unknown = 1 });
    try expectTools(.openai_responses, "{\"model\":\"m\",\"prompt\":\"pmpt_1\",\"input\":[]}", .{ .unknown = 1 });
    try expectTools(.openai_responses, "{\"model\":\"m\",\"prompt\":null,\"input\":[]}", .{});
    // A key `prompt` inside an input item is no saved prompt.
    try expectTools(.openai_responses, "{\"model\":\"m\",\"input\":[{\"type\":\"message\",\"prompt\":\"x\"}]}", .{});
}

test "the Responses shell tool is the program's only where it runs in the computer" {
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"container_auto\"}}]}", .{ .provider = 1 });
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"container_reference\",\"container_id\":\"c\"}}]}", .{ .provider = 1 });
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"environment\":{\"type\":\"container_auto\"},\"type\":\"shell\"}]}", .{ .provider = 1 });
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"local\"}}]}", .{ .program = 1 });
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\"}]}", .{ .program = 1 });
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":\"local\"},\"environment\":{\"type\":\"container_auto\"}}]}", .{ .unknown = 1 });
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":{\"type\":7}}]}", .{ .unknown = 1 });
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"shell\",\"environment\":\"container_auto\"}]}", .{ .unknown = 1 });
    // The environment of another tool says nothing of the shell.
    try expectTools(.openai_responses, "{\"input\":[],\"tools\":[{\"type\":\"function\",\"environment\":{\"type\":\"container_auto\"}}]}", .{ .program = 1 });
}

test "the path picks a format for a gateway too, and the paths no decoder reads are none" {
    const r = decoders.route("/api/anthropic/v1/messages") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Format.anthropic_messages, r.format);
    // What no decoder reads is never taken for a format: the boundary refuses a request that
    // routes to null on a model host in limited mode.
    for ([_][]const u8{
        "/v1/messages/batches",
        "/v1/messages/count_tokens",
        "/v1/messages/batches/msgbatch_1/results",
        "/v1beta/models/gemini-3-pro:batchGenerateContent",
        "/v1beta/cachedContents",
        "/v1/assistants",
        "/v1/threads/thread_1/runs",
        "/v1/responses/resp_1/cancel",
        "/v1/completions",
        "/v1/messages/",
        "",
    }) |path| try testing.expectEqual(@as(?decoders.Route, null), decoders.route(path));
}

test "WebSocket messages are read one by one in every format, and one not ended is cut short" {
    const formats = [_]Format{ .anthropic_messages, .openai_responses, .openai_chat, .gemini };
    for (formats) |format| {
        var r: Read = undefined;
        try r.init(format, .request, .messages);
        defer r.deinit();
        r.body.plain("{\"model\":\"a\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"input\":[{\"type\":\"message\"}],\"contents\":[{}],\"tools\":[{\"type\":\"web_search_20250305\"}]}");
        r.body.endDocument();
        r.body.plain("{\"model\":\"b\"}");
        r.body.endDocument();
        r.body.finish();
        const read = try r.body.request();
        try testing.expectEqual(@as(u64, 2), read.documents);
        // The second message holds none of what the first held.
        try testing.expect(std.mem.endsWith(u8, r.out.items, "model_asked=b\nprogram.messages=0\ntools=0\n"));
    }
    for (formats) |format| {
        var r: Read = undefined;
        try r.init(format, .request, .messages);
        defer r.deinit();
        r.body.plain("{\"model\":\"a\"}");
        r.body.endDocument();
        // A message whose end the caller never said.
        r.body.plain("{\"model\":\"b\",\"tools\":[{\"type\":\"web_search_20250305\"}]}");
        r.body.finish();
        try testing.expectError(error.CutShort, r.body.request());
        try testing.expectEqual(@as(u64, 1), r.body.reply().unread);
    }
}

test "a text cut to fit is never given as whole" {
    const long: [300]u8 = @splat('x');
    var buf: [1024]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const doc = try std.fmt.bufPrint(&buf, "{{\"model\":\"{s}\",\"metadata\":{{\"user_id\":\"{s}\"}}}}", .{ long, long });
    _ = try request(.anthropic_messages, doc, &out);
    try testing.expect(std.mem.find(u8, out.items, "\ncut=model_asked\n") != null);
    try testing.expect(std.mem.find(u8, out.items, "program.cut=client_tag\n") != null);
    // A text that fits says nothing of the kind.
    _ = try request(.anthropic_messages, "{\"model\":\"m\",\"metadata\":{\"user_id\":\"u\"}}", &out);
    try testing.expect(std.mem.find(u8, out.items, "cut=") == null);
    const reply = try std.fmt.bufPrint(&buf, "{{\"id\":\"{s}\",\"model\":\"{s}\",\"stop_reason\":\"{s}\"}}", .{ long, long, long });
    for ([_][]const u8{ "cut=reply_id\n", "cut=model_answered\n", "cut=stop\n" }) |want| {
        var r: Read = undefined;
        try r.init(.anthropic_messages, .reply, .json);
        defer r.deinit();
        r.body.plain(reply);
        r.body.finish();
        try testing.expect(std.mem.find(u8, r.out.items, want) != null);
    }
    // A tool call whose id or name was cut says so on the call.
    var r: Read = undefined;
    try r.init(.openai_chat, .reply, .json);
    defer r.deinit();
    const call = try std.fmt.bufPrint(&buf, "{{\"choices\":[{{\"message\":{{\"tool_calls\":[{{\"id\":\"{s}\",\"function\":{{\"name\":\"f\",\"arguments\":\"{{}}\"}}}}]}}}}]}}", .{long});
    r.body.plain(call);
    r.body.finish();
    try testing.expect(std.mem.find(u8, r.out.items, " cut=true\n") != null);
}

test "Chat Completions custom tool calls are read as custom, and an unknown kind is not the program's" {
    const whole = "{\"choices\":[{\"message\":{\"tool_calls\":[{\"id\":\"c1\",\"type\":\"custom\",\"custom\":{\"name\":\"apply\",\"input\":\"a patch\"}}," ++
        "{\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}," ++
        "{\"id\":\"c3\",\"type\":\"search\",\"search\":{\"name\":\"s\"}}]},\"finish_reason\":\"tool_calls\"}]}";
    const want = "tool_call index=0 runs=program kind=custom id=c1 name=apply\ntool_input index=0 a patch\n" ++
        "tool_call index=1 runs=program kind=function id=c2 name=f\ntool_input index=1 {}\n" ++
        "tool_call index=2 runs=unknown kind=search id=c3 name=\ntool_input index=2 \n" ++
        "stop=tool_calls\n";
    var prng = std.Random.DefaultPrng.init(9);
    for (0..30) |round| {
        var r: Read = undefined;
        try r.init(.openai_chat, .reply, .json);
        defer r.deinit();
        r.feed(whole, if (round == 0) null else prng.random());
        r.body.finish();
        try testing.expectEqualStrings(want, r.out.items);
    }
    // The same in a stream, where the later pieces name no kind.
    const stream = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"custom\",\"custom\":{\"name\":\"apply\",\"input\":\"a \"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"custom\":{\"input\":\"patch\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";
    for (0..30) |round| {
        var r: Read = undefined;
        try r.init(.openai_chat, .reply, .events);
        defer r.deinit();
        r.feed(stream, if (round == 0) null else prng.random());
        r.body.finish();
        try testing.expectEqualStrings("tool_call index=0 runs=program kind=custom id=c1 name=apply\ntool_input index=0 a patch\nstop=tool_calls\n", r.out.items);
    }
}

test "what a program writes cannot forge a line of the facts" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const doc = "{\"model\":\"m\\nprogram.tool_result id=x bytes=1\",\"metadata\":{\"user_id\":\"a\\r\\nmodel_asked=evil\\u001b[2J\\u202e\\u0000\\\\\"}}";
    _ = try request(.anthropic_messages, doc, &out);
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    var seen: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        seen += 1;
        for (line) |c| try testing.expect(c >= 0x20 and c != 0x7f);
        try testing.expect(!std.mem.startsWith(u8, line, "program.tool_result"));
        try testing.expect(!std.mem.startsWith(u8, line, "model_asked=evil"));
    }
    try testing.expectEqual(@as(usize, 4), seen);
    try testing.expect(std.mem.find(u8, out.items, "model_asked=m\\u000aprogram.tool_result id=x bytes=1\n") != null);
    try testing.expect(std.mem.find(u8, out.items, "\\u202e") != null);
    // A byte that is not UTF-8, and text that is shown as it is.
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("model_asked=\\xffé\\u2028", facts.asText(&buf, .{ .model_asked = "\xffé\u{2028}" }).?);
    try testing.expectEqualStrings("model_asked=plain é 😀", facts.asText(&buf, .{ .model_asked = "plain é 😀" }).?);
}

// ---------------------------------------------------------------------------------------------
// Round 3 of the review
// ---------------------------------------------------------------------------------------------

test "an Anthropic request through a gateway for a search model or with plugins reaches past the boundary" {
    try expectTools(.anthropic_messages, "{\"model\":\"anthropic/claude-fable-5-2:online\",\"messages\":[]}", .{ .provider = 1 });
    try expectTools(.anthropic_messages, "{\"model\":\"claude-fable-5-2\",\"messages\":[]}", .{});
    try expectTools(.anthropic_messages, "{\"model\":\"m\",\"messages\":[],\"plugins\":[{\"id\":\"web\"}]}", .{ .provider = 1 });
    try expectTools(.anthropic_messages, "{\"model\":\"m\",\"plugins\":[{\"id\":\"file-parser\"},{\"id\":\"web\"}]}", .{ .provider = 1, .unknown = 1 });
    try expectTools(.anthropic_messages, "{\"model\":\"m\",\"plugins\":[{\"max_results\":3}]}", .{ .unknown = 1 });
    try expectTools(.anthropic_messages, "{\"model\":\"m\",\"plugins\":{\"id\":\"web\"}}", .{ .unknown = 1 });
    try expectTools(.anthropic_messages, "{\"model\":\"m\",\"plugins\":[]}", .{});
    // A model whose name was cut may be one that searches.
    const long: [300]u8 = @splat('x');
    var buf: [400]u8 = undefined;
    try expectTools(.anthropic_messages, try std.fmt.bufPrint(&buf, "{{\"model\":\"{s}\"}}", .{long}), .{ .unknown = 1 });
}

test "a Google call or result whose id or name was cut says so" {
    const long: [200]u8 = @splat('f');
    var buf: [1024]u8 = undefined;
    var r: Read = undefined;
    try r.init(.gemini, .reply, .json);
    defer r.deinit();
    r.body.plain(try std.fmt.bufPrint(&buf, "{{\"candidates\":[{{\"content\":{{\"parts\":[{{\"functionCall\":{{\"name\":\"{s}\",\"args\":{{}}}}}}]}}}}]}}", .{long}));
    r.body.finish();
    try testing.expect(std.mem.find(u8, r.out.items, "tool_call index=0 runs=program kind=functionCall") != null);
    try testing.expect(std.mem.find(u8, r.out.items, " cut=true\n") != null);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    _ = try request(.gemini, try std.fmt.bufPrint(&buf, "{{\"contents\":[{{\"parts\":[{{\"functionResponse\":{{\"name\":\"{s}\",\"response\":{{}}}}}}]}}]}}", .{long}), &out);
    try testing.expect(std.mem.find(u8, out.items, "program.tool_result id=") != null);
    try testing.expect(std.mem.find(u8, out.items, " cut=true\n") != null);
    _ = try request(.gemini, "{\"contents\":[{\"parts\":[{\"functionResponse\":{\"name\":\"f\",\"response\":{}}}]}]}", &out);
    try testing.expect(std.mem.find(u8, out.items, "cut=") == null);
}

test "a shell call of a Responses reply is not told as the program's" {
    const doc = "{\"output\":[{\"type\":\"shell_call\",\"call_id\":\"c1\",\"action\":{}},{\"type\":\"local_shell_call\",\"call_id\":\"c2\"}]}";
    var r: Read = undefined;
    try r.init(.openai_responses, .reply, .json);
    defer r.deinit();
    r.body.plain(doc);
    r.body.finish();
    try testing.expect(std.mem.find(u8, r.out.items, "runs=unknown kind=shell_call") != null);
    try testing.expect(std.mem.find(u8, r.out.items, "runs=program kind=local_shell_call") != null);
}
