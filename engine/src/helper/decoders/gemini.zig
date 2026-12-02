//! Google's generateContent format: a request to `...:generateContent` or
//! `...:streamGenerateContent`, and its reply as one JSON document, as a stream of events, or as
//! one JSON array that grows (`adapters-follow-formats`).
//!
//! The model asked for is in the request's path, not its body. A reply's parts hold text, calls
//! (`functionCall`, whole in one part) and thoughts. A thought's text and its signature are
//! counted in bytes and never passed on. Google's code-assist service wraps the same request
//! under `request` and the same reply under `response`: both are read the same way.

const std = @import("std");
const json = @import("json.zig");
const walk = @import("walk.zig");
const facts = @import("facts.zig");
const tools = @import("tools.zig");

const whole = facts.whole;

pub const ReplyKey = enum {
    unknown,
    response,
    modelVersion,
    responseId,
    candidates,
    finishReason,
    content,
    parts,
    text,
    thought,
    thoughtSignature,
    functionCall,
    name,
    id,
    args,
    usageMetadata,
    promptTokenCount,
    candidatesTokenCount,
    totalTokenCount,
    cachedContentTokenCount,
    thoughtsTokenCount,
    toolUsePromptTokenCount,
    @"error",
    status,
    executableCode,
};

pub fn Reply(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        scratch: facts.Text(160) = .{},
        /// Of the part being read.
        is_thought: bool = false,
        text_bytes: u64 = 0,
        has_call: bool = false,
        /// Code the provider ran, in its container (`tools-the-provider-runs`).
        has_code: bool = false,
        call_id: facts.Text(128) = .{},
        call_name: facts.Text(128) = .{},
        told: bool = false,
        /// Of the whole reply.
        calls: u32 = 0,
        reasoning: u64 = 0,
        said_id: facts.Text(128) = .{},
        said_model: facts.Text(128) = .{},

        const Self = @This();
        const K = ReplyKey;
        const W = walk.Walker(K, Self);

        pub fn init(self: *Self, sink: *Sink) void {
            self.* = .{ .sink = sink, .w = undefined };
            self.w = W.init(self);
        }

        pub fn feed(self: *Self, bytes: []const u8) json.Error!void {
            return self.w.feed(bytes);
        }

        pub fn end(self: *Self) json.Error!void {
            defer {
                self.w.reset();
                self.scratch.clear();
            }
            try self.w.finish();
        }

        pub fn finish(self: *Self) void {
            if (self.reasoning != 0) self.sink.fact(.{ .reasoning_bytes = self.reasoning });
            self.reasoning = 0;
        }

        fn tell(self: *Self) void {
            if (self.told) return;
            self.told = true;
            // A part holds one call: one that names both is no call a reader agrees on.
            const runs: tools.Runner = if (self.has_call and self.has_code) .unknown else if (self.has_code) .provider else .program;
            const kind = if (self.has_code and !self.has_call) "executableCode" else "functionCall";
            self.sink.fact(.{ .tool_call = .{ .index = self.calls, .kind = kind, .id = self.call_id.slice(), .name = self.call_name.slice(), .runs = runs, .cut = self.call_id.cut or self.call_name.cut } });
        }

        pub fn twice(self: *Self, key: K) void {
            switch (key) {
                .modelVersion, .candidates, .usageMetadata, .functionCall, .executableCode, .name, .args, .finishReason, .promptTokenCount, .candidatesTokenCount => self.sink.fact(.{ .twice = @tagName(key) }),
                else => {},
            }
        }

        pub fn raw(self: *Self, bytes: []const u8) void {
            self.sink.fact(.{ .tool_input = .{ .index = self.calls, .bytes = bytes } });
        }

        pub fn value(self: *Self, w: *W, v: walk.Value) void {
            const full = w.path();
            const p = if (walk.startsWith(K, full, &.{.response})) full[1..] else full;
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            const part: ?[]const K = if (walk.startsWith(K, p, &.{ .candidates, .content, .parts })) p[3..] else null;
            switch (v) {
                .begin => |c| {
                    if (part) |pp| {
                        if (c.isObject() and pp.len == 0) {
                            self.is_thought = false;
                            self.text_bytes = 0;
                            self.has_call = false;
                            self.has_code = false;
                            self.call_id.clear();
                            self.call_name.clear();
                            self.told = false;
                        } else if (is(pp, &.{.functionCall})) {
                            self.has_call = true;
                        } else if (is(pp, &.{.executableCode})) {
                            self.has_code = true;
                            self.tell();
                            w.captureRaw();
                        } else if (is(pp, &.{ .functionCall, .args })) {
                            // The name usually comes first: the call is told before its input.
                            if (self.call_name.set) self.tell();
                            w.captureRaw();
                        }
                    }
                },
                .end => |c| {
                    if (part) |pp| {
                        if (c.isObject() and pp.len == 0) {
                            if (self.has_call or self.has_code) {
                                self.tell();
                                self.sink.fact(.{ .tool_call_end = self.calls });
                                self.calls += 1;
                            }
                            if (self.is_thought) self.reasoning += self.text_bytes;
                        }
                    }
                },
                .string => |piece| {
                    if (part) |pp| {
                        if (is(pp, &.{.text})) {
                            self.text_bytes += piece.bytes.len;
                        } else if (is(pp, &.{.thoughtSignature})) {
                            self.reasoning += piece.bytes.len;
                        } else if (is(pp, &.{ .functionCall, .name })) {
                            self.call_name.add(piece.bytes);
                        } else if (is(pp, &.{ .functionCall, .id })) {
                            self.call_id.add(piece.bytes);
                        }
                        return;
                    }
                    if (is(p, &.{.modelVersion})) {
                        if (whole(&self.scratch, piece)) |text| {
                            if (!self.said_model.eql(text)) {
                                self.said_model.clear();
                                self.said_model.add(text);
                                self.sink.fact(.{ .model_answered = text });
                                if (self.scratch.cut) self.sink.fact(.{ .cut = "model_answered" });
                            }
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.responseId})) {
                        if (whole(&self.scratch, piece)) |text| {
                            if (!self.said_id.eql(text)) {
                                self.said_id.clear();
                                self.said_id.add(text);
                                self.sink.fact(.{ .reply_id = text });
                                if (self.scratch.cut) self.sink.fact(.{ .cut = "reply_id" });
                            }
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .candidates, .finishReason })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .stop = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "stop" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .@"error", .status })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .failure = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "failure" });
                            self.scratch.clear();
                        }
                    }
                },
                .number => |text| {
                    const kind: facts.Tokens = if (is(p, &.{ .usageMetadata, .promptTokenCount }))
                        .input
                    else if (is(p, &.{ .usageMetadata, .candidatesTokenCount }))
                        .output
                    else if (is(p, &.{ .usageMetadata, .totalTokenCount }))
                        .total
                    else if (is(p, &.{ .usageMetadata, .cachedContentTokenCount }))
                        .cache_read
                    else if (is(p, &.{ .usageMetadata, .thoughtsTokenCount }))
                        .reasoning
                    else if (is(p, &.{ .usageMetadata, .toolUsePromptTokenCount }))
                        .tool_prompt
                    else
                        return;
                    if (json.count(text)) |n| self.sink.fact(.{ .tokens = .{ .kind = kind, .n = n } });
                },
                .bool => |b| {
                    if (part) |pp| {
                        if (is(pp, &.{.thought})) self.is_thought = b;
                    }
                },
                .null => {},
            }
        }
    };
}

pub const RequestKey = enum {
    unknown,
    request,
    model,
    session_id,
    generationConfig,
    thinkingConfig,
    thinkingBudget,
    thinkingLevel,
    maxOutputTokens,
    contents,
    parts,
    functionResponse,
    name,
    id,
    response,
    tools,
    functionDeclarations,
    function_declarations,
    cachedContent,
    cached_content,
};

/// A request. What it asks the provider for is facts; its contents, and the tool results in
/// them, are the program's account. Each key of an element of `tools` turns on one kind of tool:
/// each function it declares is told as the program's, and every other kind with who runs it.
pub fn Request(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        scratch: facts.Text(256) = .{},
        contents: u64 = 0,
        has_result: bool = false,
        id: facts.Text(128) = .{},
        name: facts.Text(128) = .{},
        bytes: u64 = 0,
        /// Of the function declared being read.
        tool: tools.Tool = .{},
        /// Of the whole request.
        declared_now: tools.Count = .{},
        declared: tools.Count = .{},

        const Self = @This();
        const K = RequestKey;
        const W = walk.Walker(K, Self);

        pub fn init(self: *Self, sink: *Sink) void {
            self.* = .{ .sink = sink, .w = undefined };
            self.w = W.init(self);
        }

        pub fn feed(self: *Self, bytes: []const u8) json.Error!void {
            return self.w.feed(bytes);
        }

        pub fn end(self: *Self) json.Error!void {
            // The next document is a request of its own: a WebSocket message after this one
            // holds nothing of what this one held.
            defer {
                self.w.reset();
                self.contents = 0;
                self.has_result = false;
                self.id.clear();
                self.name.clear();
                self.bytes = 0;
                self.tool.reset();
                self.declared_now = .{};
                self.scratch.clear();
            }
            try self.w.finish();
            self.sink.account(.{ .messages = self.contents });
            self.sink.fact(.{ .tools = self.declared_now.total() });
        }

        pub fn twice(self: *Self, key: K) void {
            switch (key) {
                .model, .generationConfig, .thinkingConfig, .thinkingBudget, .thinkingLevel, .contents, .tools, .request, .cachedContent, .cached_content => self.sink.fact(.{ .twice = @tagName(key) }),
                else => {},
            }
        }

        pub fn raw(self: *Self, bytes: []const u8) void {
            self.bytes += bytes.len;
        }

        pub fn declare(self: *Self, runs: tools.Runner, kind: []const u8) void {
            const index: u32 = @intCast(@min(self.declared_now.total(), std.math.maxInt(u32)));
            self.declared_now.add(runs);
            self.declared.add(runs);
            self.sink.fact(.{ .tool_declared = .{ .index = index, .runs = runs, .kind = kind, .name = self.tool.name.slice(), .cut = self.tool.name.cut } });
            self.tool.reset();
        }

        /// The kind a key of an element of `tools` turns on, by the key's text.
        fn declareKey(self: *Self, w: *W) void {
            if (w.keyText()) |text| {
                self.declare(tools.geminiTool(.{ .written = text }), text);
            } else {
                self.declare(.unknown, "");
            }
        }

        fn toolValue(self: *Self, w: *W, v: walk.Value, p: []const K, nested: usize) void {
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            if (is(p, &.{.tools})) {
                // An element of `tools` that is not an object is no tool a reader agrees on.
                const element = w.indexAt(nested + 1) != null;
                switch (v) {
                    .begin => |c| if ((element and !c.isObject()) or (!element and c.isObject())) self.declare(.unknown, ""),
                    .string => |piece| if (piece.last) self.declare(.unknown, ""),
                    .number, .bool => self.declare(.unknown, ""),
                    .null => if (element) self.declare(.unknown, ""),
                    .end => {},
                }
                return;
            }
            const functions = is(p, &.{ .tools, .functionDeclarations }) or is(p, &.{ .tools, .function_declarations });
            if (p.len == 2 and !functions) {
                // Any other key of a tool turns on the kind it names, once: an element of a
                // list under it sits at the same path, and is not another tool.
                if (w.indexAt(nested + 2) != null) return;
                switch (v) {
                    .begin => self.declareKey(w),
                    .string => |piece| if (piece.last) self.declareKey(w),
                    .number, .bool, .null => self.declareKey(w),
                    .end => {},
                }
                return;
            }
            const element = w.indexAt(nested + 2) != null;
            if (functions and element) {
                // A function the request declares: the program runs it.
                switch (v) {
                    .begin => |c| if (c.isObject()) self.tool.reset() else self.declare(.unknown, ""),
                    .end => |c| if (c.isObject()) self.declare(.program, ""),
                    .string => |piece| if (piece.last) self.declare(.unknown, ""),
                    .number, .bool, .null => self.declare(.unknown, ""),
                }
            } else if (is(p, &.{ .tools, .functionDeclarations, .name }) or is(p, &.{ .tools, .function_declarations, .name })) {
                switch (v) {
                    .string => |piece| self.tool.namePiece(piece),
                    else => {},
                }
            }
        }

        pub fn value(self: *Self, w: *W, v: walk.Value) void {
            const full = w.path();
            const p = if (walk.startsWith(K, full, &.{.request})) full[1..] else full;
            const nested = full.len - p.len;
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            if (walk.startsWith(K, p, &.{.tools})) return self.toolValue(w, v, p, nested);
            // Cached content holds what a request cached before, tools among them, which this
            // request does not write: any value of it is a tool Silo cannot read.
            if (is(p, &.{.cachedContent}) or is(p, &.{.cached_content})) {
                if (v.carries()) self.declare(.unknown, "cachedContent");
                return;
            }
            switch (v) {
                .begin => |c| {
                    if (c.isObject() and is(p, &.{.contents}) and w.indexAt(nested + 1) != null) {
                        self.contents += 1;
                    } else if (c.isObject() and is(p, &.{ .contents, .parts }) and w.indexAt(nested + 2) != null) {
                        self.has_result = false;
                        self.id.clear();
                        self.name.clear();
                        self.bytes = 0;
                    } else if (is(p, &.{ .contents, .parts, .functionResponse })) {
                        self.has_result = true;
                    } else if (is(p, &.{ .contents, .parts, .functionResponse, .response })) {
                        w.captureRaw();
                    }
                },
                .end => |c| {
                    if (c.isObject() and is(p, &.{ .contents, .parts }) and w.indexAt(nested + 2) != null) {
                        // A result names its call by id, or by the function's name when it has none.
                        if (self.has_result) self.sink.account(.{ .tool_result = .{ .id = if (self.id.set) self.id.slice() else self.name.slice(), .bytes = self.bytes, .cut = if (self.id.set) self.id.cut else self.name.cut } });
                    }
                },
                .string => |piece| {
                    if (is(full, &.{.model})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .model_asked = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "model_asked" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.session_id})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.account(.{ .client_tag = text });
                            if (self.scratch.cut) self.sink.account(.{ .cut = "client_tag" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .generationConfig, .thinkingConfig, .thinkingLevel })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .effort = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "effort" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .contents, .parts, .functionResponse, .name })) {
                        self.name.add(piece.bytes);
                    } else if (is(p, &.{ .contents, .parts, .functionResponse, .id })) {
                        self.id.add(piece.bytes);
                    }
                },
                .number => |text| {
                    if (is(p, &.{ .generationConfig, .thinkingConfig, .thinkingBudget })) {
                        if (json.count(text)) |n| self.sink.fact(.{ .thinking_budget = n });
                    } else if (is(p, &.{ .generationConfig, .maxOutputTokens })) {
                        if (json.count(text)) |n| self.sink.fact(.{ .max_output = n });
                    }
                },
                .bool, .null => {},
            }
        }
    };
}

/// The model a request's path names: `/v1beta/models/gemini-3-pro:generateContent` gives
/// `gemini-3-pro`. Null when the path names none.
pub fn modelInPath(path: []const u8) ?[]const u8 {
    const colon = std.mem.findScalarLast(u8, path, ':') orelse return null;
    const marker = "/models/";
    const start = std.mem.findLast(u8, path[0..colon], marker) orelse return null;
    const model = path[start + marker.len .. colon];
    return if (model.len == 0) null else model;
}

const testing = std.testing;
const trace = @import("trace.zig");

pub const sample_request =
    \\{"contents":[{"role":"user","parts":[{"text":"what is in this folder?"}]},
    \\  {"role":"model","parts":[{"functionCall":{"name":"list_directory","args":{"path":"."}}}]},
    \\  {"role":"user","parts":[{"functionResponse":{"name":"list_directory","response":{"output":"a.txt"}}},
    \\                          {"functionResponse":{"id":"fc-2","name":"read_file","response":{"output":"hi"}}}]}],
    \\ "systemInstruction":{"parts":[{"text":"You are Gemini CLI."}]},
    \\ "tools":[{"functionDeclarations":[{"name":"list_directory"},{"name":"read_file"},{"name":"run_shell_command"}]}],
    \\ "generationConfig":{"temperature":0,"maxOutputTokens":65536,"thinkingConfig":{"includeThoughts":true,"thinkingBudget":8192,"thinkingLevel":"HIGH"}}}
;

pub const sample_request_facts =
    \\program.tool_result id=list_directory bytes=18
    \\program.tool_result id=fc-2 bytes=15
    \\tool_declared index=0 runs=program kind= name=list_directory
    \\tool_declared index=1 runs=program kind= name=read_file
    \\tool_declared index=2 runs=program kind= name=run_shell_command
    \\max_output=65536
    \\thinking_budget=8192
    \\effort=HIGH
    \\program.messages=3
    \\tools=3
    \\
;

pub const sample_reply =
    \\{"candidates":[{"content":{"role":"model","parts":[
    \\     {"thought":true,"text":"The user wants a listing."},
    \\     {"text":"Let me look.","thoughtSignature":"CiQB0e2Kb3"},
    \\     {"functionCall":{"name":"list_directory","args":{"path":".","depth":1}}},
    \\     {"functionCall":{"id":"fc-9","name":"read_file","args":{"path":"a.txt"}}}]},
    \\   "finishReason":"STOP","index":0}],
    \\ "usageMetadata":{"promptTokenCount":5000,"candidatesTokenCount":120,"totalTokenCount":5200,
    \\                  "cachedContentTokenCount":4096,"thoughtsTokenCount":80,"toolUsePromptTokenCount":12},
    \\ "modelVersion":"gemini-3.8-flash","responseId":"abc123"}
;

pub const sample_reply_facts =
    \\tool_call index=0 runs=program kind=functionCall id= name=list_directory
    \\tool_input index=0 {"path":".","depth":1}
    \\tool_call index=1 runs=program kind=functionCall id=fc-9 name=read_file
    \\tool_input index=1 {"path":"a.txt"}
    \\stop=STOP
    \\tokens.input=5000
    \\tokens.output=120
    \\tokens.total=5200
    \\tokens.cache_read=4096
    \\tokens.reasoning=80
    \\tokens.tool_prompt=12
    \\model_answered=gemini-3.8-flash
    \\reply_id=abc123
    \\reasoning_bytes=35
    \\
;

/// The same reply in three events, the code-assist way: each wrapped under `response`.
pub const sample_stream = [_][]const u8{
    \\{"response":{"candidates":[{"content":{"role":"model","parts":[{"thought":true,"text":"The user wants a listing."}]},"index":0}],"usageMetadata":{"promptTokenCount":5000,"totalTokenCount":5000},"modelVersion":"gemini-3.8-flash","responseId":"abc123"}}
    ,
    \\{"response":{"candidates":[{"content":{"role":"model","parts":[{"text":"Let me look.","thoughtSignature":"CiQB0e2Kb3"},{"functionCall":{"name":"list_directory","args":{"path":".","depth":1}}}]},"index":0}],"modelVersion":"gemini-3.8-flash","responseId":"abc123"}}
    ,
    \\{"response":{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"id":"fc-9","name":"read_file","args":{"path":"a.txt"}}}]},"finishReason":"STOP","index":0}],"usageMetadata":{"promptTokenCount":5000,"candidatesTokenCount":120,"totalTokenCount":5200,"cachedContentTokenCount":4096,"thoughtsTokenCount":80,"toolUsePromptTokenCount":12},"modelVersion":"gemini-3.8-flash","responseId":"abc123"}}
    ,
};

pub const sample_stream_facts =
    \\tokens.input=5000
    \\tokens.total=5000
    \\model_answered=gemini-3.8-flash
    \\reply_id=abc123
    \\tool_call index=0 runs=program kind=functionCall id= name=list_directory
    \\tool_input index=0 {"path":".","depth":1}
    \\tool_call index=1 runs=program kind=functionCall id=fc-9 name=read_file
    \\tool_input index=1 {"path":"a.txt"}
    \\stop=STOP
    \\tokens.input=5000
    \\tokens.output=120
    \\tokens.total=5200
    \\tokens.cache_read=4096
    \\tokens.reasoning=80
    \\tokens.tool_prompt=12
    \\reasoning_bytes=35
    \\
;

fn feedPieces(parser: anytype, doc: []const u8, rnd: ?std.Random) !void {
    var at: usize = 0;
    while (at < doc.len) {
        const n = if (rnd) |r| @min(doc.len - at, 1 + r.uintLessThan(usize, 9)) else doc.len - at;
        try parser.feed(doc[at..][0..n]);
        at += n;
    }
}

test "a request's facts, whole and in pieces, and the model its path names" {
    var prng = std.Random.DefaultPrng.init(61);
    for (0..100) |round| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var lines: trace.Lines = .{ .out = &out, .gpa = testing.allocator };
        defer lines.deinit();
        var req: Request(trace.Lines) = undefined;
        req.init(&lines);
        try feedPieces(&req, sample_request, if (round == 0) null else prng.random());
        try req.end();
        try testing.expectEqualStrings(sample_request_facts, out.items);
    }
    try testing.expectEqualStrings("gemini-3-pro", modelInPath("/v1beta/models/gemini-3-pro:streamGenerateContent").?);
    try testing.expectEqualStrings("gemini-3.8-flash", modelInPath("/v1/projects/p/locations/us/publishers/google/models/gemini-3.8-flash:generateContent").?);
    try testing.expectEqual(@as(?[]const u8, null), modelInPath("/v1internal:streamGenerateContent"));
    try testing.expectEqual(@as(?[]const u8, null), modelInPath("/v1beta/models/"));
}

test "a reply read whole, a stream of events, and one array that grows" {
    var prng = std.Random.DefaultPrng.init(62);
    for (0..100) |round| {
        const rnd = if (round == 0) null else prng.random();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var lines: trace.Lines = .{ .out = &out, .gpa = testing.allocator };
        defer lines.deinit();
        var reply: Reply(trace.Lines) = undefined;
        reply.init(&lines);
        try feedPieces(&reply, sample_reply, rnd);
        try reply.end();
        reply.finish();
        try testing.expectEqualStrings(sample_reply_facts, out.items);

        out.clearRetainingCapacity();
        reply.init(&lines);
        for (sample_stream) |doc| {
            try feedPieces(&reply, doc, rnd);
            try reply.end();
        }
        reply.finish();
        try testing.expectEqualStrings(sample_stream_facts, out.items);

        // Without `alt=sse`, the stream is one JSON array of the same objects.
        out.clearRetainingCapacity();
        reply.init(&lines);
        try reply.feed("[");
        for (sample_stream, 0..) |doc, i| {
            if (i > 0) try reply.feed(",\n");
            try feedPieces(&reply, doc, rnd);
        }
        try reply.feed("]");
        try reply.end();
        reply.finish();
        try testing.expectEqualStrings(sample_stream_facts, out.items);
    }
}
