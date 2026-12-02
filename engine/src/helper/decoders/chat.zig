//! OpenAI's Chat Completions format: a request to `/chat/completions`, and its reply as one JSON
//! document or as a stream of chunks (`adapters-follow-formats`).
//!
//! In a stream a tool call comes in pieces: its first piece carries its id and name, and each
//! later one a few more bytes of its arguments, tied to the call by its `index`. Several calls
//! can be under way at once. Each piece is passed on with its call's index as it comes, and the
//! calls end when the choice gives its finish reason.

const std = @import("std");
const json = @import("json.zig");
const walk = @import("walk.zig");
const facts = @import("facts.zig");
const tools = @import("tools.zig");

const whole = facts.whole;

pub const ReplyKey = enum {
    unknown,
    id,
    model,
    service_tier,
    choices,
    finish_reason,
    message,
    delta,
    tool_calls,
    index,
    type,
    function,
    name,
    arguments,
    usage,
    prompt_tokens,
    completion_tokens,
    total_tokens,
    prompt_tokens_details,
    cached_tokens,
    completion_tokens_details,
    reasoning_tokens,
    @"error",
    code,
    custom,
    input,
};

pub fn Reply(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        scratch: facts.Text(160) = .{},
        /// Of the tool call element being read.
        call_index: ?u32 = null,
        call_id: facts.Text(128) = .{},
        call_name: facts.Text(128) = .{},
        /// The call's `type`, and whether its name or input sit under `custom`.
        call_kind: facts.Text(32) = .{},
        call_custom: bool = false,
        told: bool = false,
        /// Of the whole reply: what was already said, so that a stream says it once.
        said_id: facts.Text(128) = .{},
        said_model: facts.Text(128) = .{},
        said_tier: facts.Text(32) = .{},
        open: u64 = 0,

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
            self.closeAll();
        }

        /// Ends every call still under way, lowest index first.
        fn closeAll(self: *Self) void {
            var i: u32 = 0;
            while (self.open != 0) : (i += 1) {
                const bit = @as(u64, 1) << @intCast(i);
                if (self.open & bit != 0) {
                    self.open &= ~bit;
                    self.sink.fact(.{ .tool_call_end = i });
                }
            }
        }

        fn index(self: *Self, w: *W, n: usize) u32 {
            return self.call_index orelse w.indexAt(n) orelse 0;
        }

        fn tell(self: *Self, i: u32) void {
            if (self.told) return;
            self.told = true;
            if (i < 64) self.open |= @as(u64, 1) << @intCast(i);
            // A call that names no type is the kind its name and input sit under.
            const kind = if (self.call_kind.set) self.call_kind.slice() else if (self.call_custom) "custom" else "function";
            const program = !self.call_kind.cut and (std.mem.eql(u8, kind, "function") or std.mem.eql(u8, kind, "custom"));
            self.sink.fact(.{ .tool_call = .{
                .index = i,
                .kind = kind,
                .id = self.call_id.slice(),
                .name = self.call_name.slice(),
                .cut = self.call_id.cut or self.call_name.cut or self.call_kind.cut,
                .runs = if (program) .program else .unknown,
            } });
        }

        pub fn twice(self: *Self, key: K) void {
            switch (key) {
                .model, .id, .usage, .choices, .tool_calls, .function, .custom, .name, .arguments, .input, .finish_reason, .prompt_tokens, .completion_tokens => self.sink.fact(.{ .twice = @tagName(key) }),
                else => {},
            }
        }

        pub fn raw(_: *Self, _: []const u8) void {}

        pub fn value(self: *Self, w: *W, v: walk.Value) void {
            const p = w.path();
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            // A tool call: an element of `tool_calls`, under the message of a reply read whole or
            // the delta of a chunk.
            const call: ?[]const K = if (walk.startsWith(K, p, &.{ .choices, .message, .tool_calls }) or walk.startsWith(K, p, &.{ .choices, .delta, .tool_calls })) p[3..] else null;
            switch (v) {
                .begin => |c| {
                    if (call) |cp| {
                        if (c.isObject() and cp.len == 0) {
                            self.call_index = null;
                            self.call_id.clear();
                            self.call_name.clear();
                            self.call_kind.clear();
                            self.call_custom = false;
                            self.told = false;
                        }
                    }
                },
                .end => |c| {
                    if (call) |cp| {
                        if (c.isObject() and cp.len == 0) {
                            // The piece that names the call tells it, even with no arguments yet.
                            if (self.call_id.set or self.call_name.set) self.tell(self.index(w, 3));
                            if (walk.startsWith(K, p, &.{ .choices, .message })) self.closeAll();
                        }
                    }
                },
                .string => |piece| {
                    if (call) |cp| {
                        if (is(cp, &.{.id})) {
                            self.call_id.add(piece.bytes);
                        } else if (is(cp, &.{.type})) {
                            self.call_kind.add(piece.bytes);
                        } else if (is(cp, &.{ .function, .name }) or is(cp, &.{ .custom, .name })) {
                            self.call_custom = self.call_custom or walk.startsWith(K, cp, &.{.custom});
                            self.call_name.add(piece.bytes);
                        } else if (is(cp, &.{ .function, .arguments }) or is(cp, &.{ .custom, .input })) {
                            self.call_custom = self.call_custom or walk.startsWith(K, cp, &.{.custom});
                            if (self.call_id.set or self.call_name.set) self.tell(self.index(w, 3));
                            if (piece.bytes.len > 0) self.sink.fact(.{ .tool_input = .{ .index = self.index(w, 3), .bytes = piece.bytes } });
                        }
                        return;
                    }
                    if (is(p, &.{.id})) {
                        if (whole(&self.scratch, piece)) |text| {
                            if (!self.said_id.eql(text)) {
                                self.said_id.clear();
                                self.said_id.add(text);
                                self.sink.fact(.{ .reply_id = text });
                                if (self.scratch.cut) self.sink.fact(.{ .cut = "reply_id" });
                            }
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.model})) {
                        if (whole(&self.scratch, piece)) |text| {
                            if (!self.said_model.eql(text)) {
                                self.said_model.clear();
                                self.said_model.add(text);
                                self.sink.fact(.{ .model_answered = text });
                                if (self.scratch.cut) self.sink.fact(.{ .cut = "model_answered" });
                            }
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.service_tier})) {
                        if (whole(&self.scratch, piece)) |text| {
                            if (!self.said_tier.eql(text)) {
                                self.said_tier.clear();
                                self.said_tier.add(text);
                                self.sink.fact(.{ .tier_answered = text });
                                if (self.scratch.cut) self.sink.fact(.{ .cut = "tier_answered" });
                            }
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .choices, .finish_reason })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.closeAll();
                            self.sink.fact(.{ .stop = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "stop" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .@"error", .type }) or is(p, &.{ .@"error", .code })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .failure = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "failure" });
                            self.scratch.clear();
                        }
                    }
                },
                .number => |text| {
                    if (call) |cp| {
                        if (is(cp, &.{.index})) {
                            if (json.count(text)) |n| self.call_index = std.math.cast(u32, n);
                        }
                        return;
                    }
                    const kind: facts.Tokens = if (is(p, &.{ .usage, .prompt_tokens }))
                        .input
                    else if (is(p, &.{ .usage, .completion_tokens }))
                        .output
                    else if (is(p, &.{ .usage, .total_tokens }))
                        .total
                    else if (is(p, &.{ .usage, .prompt_tokens_details, .cached_tokens }))
                        .cache_read
                    else if (is(p, &.{ .usage, .completion_tokens_details, .reasoning_tokens }))
                        .reasoning
                    else
                        return;
                    if (json.count(text)) |n| self.sink.fact(.{ .tokens = .{ .kind = kind, .n = n } });
                },
                .bool, .null => {},
            }
        }
    };
}

pub const RequestKey = enum {
    unknown,
    model,
    stream,
    reasoning_effort,
    service_tier,
    max_completion_tokens,
    max_tokens,
    prompt_cache_key,
    messages,
    role,
    tool_call_id,
    content,
    tools,
    type,
    function,
    name,
    web_search_options,
    plugins,
    id,
};

/// A request. What it asks the provider for is facts; its messages, and the tool results in
/// them, are the program's account. Each tool it turns on is told with who runs it, and so is
/// the search the provider runs when the request asks for `web_search_options`.
pub fn Request(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        scratch: facts.Text(256) = .{},
        messages: u64 = 0,
        role: facts.Text(16) = .{},
        id: facts.Text(128) = .{},
        bytes: u64 = 0,
        /// Of the tool being read.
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
                self.messages = 0;
                self.role.clear();
                self.id.clear();
                self.bytes = 0;
                self.tool.reset();
                self.declared_now = .{};
                self.scratch.clear();
            }
            try self.w.finish();
            self.sink.account(.{ .messages = self.messages });
            self.sink.fact(.{ .tools = self.declared_now.total() });
        }

        pub fn twice(self: *Self, key: K) void {
            switch (key) {
                .model, .stream, .reasoning_effort, .service_tier, .messages, .tools, .max_tokens, .max_completion_tokens, .web_search_options, .plugins => self.sink.fact(.{ .twice = @tagName(key) }),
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

        /// A tool: an object, read to its end. Anything else in `tools` is no tool a reader
        /// agrees on, and is told as one of a kind Silo does not know.
        fn toolValue(self: *Self, w: *W, v: walk.Value, p: []const K) void {
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            const element = w.indexAt(1) != null;
            if (is(p, &.{.tools})) switch (v) {
                .begin => |c| {
                    if (c.isObject() and element) {
                        self.tool.reset();
                    } else if (element or c.isObject()) {
                        self.declare(.unknown, "");
                    }
                },
                .end => |c| if (c.isObject() and element) {
                    const kind = self.tool.written();
                    const word = switch (kind) {
                        .written => |text| text,
                        .absent, .unclear => "",
                    };
                    self.declare(tools.chatTool(kind), word);
                },
                .string => |piece| if (piece.last) self.declare(.unknown, ""),
                .number, .bool => self.declare(.unknown, ""),
                .null => if (element) self.declare(.unknown, ""),
            } else if (is(p, &.{ .tools, .type })) switch (v) {
                .string => |piece| self.tool.kindPiece(piece),
                .begin, .number, .bool, .null => self.tool.kindOther(),
                .end => {},
            } else if (is(p, &.{ .tools, .function, .name }) or is(p, &.{ .tools, .name })) switch (v) {
                .string => |piece| self.tool.namePiece(piece),
                else => {},
            };
        }

        pub fn value(self: *Self, w: *W, v: walk.Value) void {
            const p = w.path();
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            if (walk.startsWith(K, p, &.{.tools})) return self.toolValue(w, v, p);
            if (tools.pluginsValue(K, self, w, v, p, 0)) return;
            // Any value but `null` asks the provider to search the web for the model.
            if (is(p, &.{.web_search_options})) {
                if (v.carries()) self.declare(.provider, "web_search_options");
                return;
            }
            switch (v) {
                .begin => |c| {
                    if (c.isObject() and is(p, &.{.messages}) and w.indexAt(1) != null) {
                        self.messages += 1;
                        self.role.clear();
                        self.id.clear();
                        self.bytes = 0;
                    } else if (is(p, &.{ .messages, .content })) {
                        w.captureRaw();
                    }
                },
                .end => |c| {
                    if (c.isObject() and is(p, &.{.messages}) and w.indexAt(1) != null) {
                        if (self.role.eql("tool")) self.sink.account(.{ .tool_result = .{ .id = self.id.slice(), .bytes = self.bytes, .cut = self.id.cut } });
                    }
                },
                .string => |piece| {
                    if (is(p, &.{.model})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .model_asked = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "model_asked" });
                            // A model that searches the web is a tool the provider runs; one whose
                            // name was cut may be.
                            if (self.scratch.cut) {
                                self.declare(.unknown, "model");
                            } else if (tools.searchModel(text)) {
                                self.declare(.provider, "search_model");
                            }
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.reasoning_effort})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .effort = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "effort" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.service_tier})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .speed = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "speed" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.prompt_cache_key})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.account(.{ .client_tag = text });
                            if (self.scratch.cut) self.sink.account(.{ .cut = "client_tag" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .messages, .role })) {
                        self.role.add(piece.bytes);
                    } else if (is(p, &.{ .messages, .tool_call_id })) {
                        self.id.add(piece.bytes);
                    } else if (is(p, &.{ .messages, .content })) {
                        self.bytes += piece.bytes.len;
                    }
                },
                .number => |text| {
                    if (is(p, &.{.max_completion_tokens}) or is(p, &.{.max_tokens})) {
                        if (json.count(text)) |n| self.sink.fact(.{ .max_output = n });
                    }
                },
                .bool => |b| {
                    if (is(p, &.{.stream})) self.sink.fact(.{ .stream = b });
                },
                .null => {},
            }
        }
    };
}

const testing = std.testing;
const trace = @import("trace.zig");

pub const sample_request =
    \\{"model":"gpt-6.1-terra","stream":true,"stream_options":{"include_usage":true},"reasoning_effort":"medium",
    \\ "service_tier":"flex","max_completion_tokens":4096,
    \\ "tools":[{"type":"function","function":{"name":"read_file","parameters":{"type":"object"}}}],
    \\ "messages":[{"role":"system","content":"You are Aider."},{"role":"user","content":"fix the bug"},
    \\  {"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a.py\"}"}}]},
    \\  {"role":"tool","tool_call_id":"call_1","content":"print('hi')\n"}]}
;

pub const sample_request_facts =
    \\model_asked=gpt-6.1-terra
    \\stream=true
    \\effort=medium
    \\speed=flex
    \\max_output=4096
    \\tool_declared index=0 runs=program kind=function name=read_file
    \\program.tool_result id=call_1 bytes=12
    \\program.messages=4
    \\tools=1
    \\
;

pub const sample_reply =
    \\{"id":"chatcmpl-9x","object":"chat.completion","created":1764500000,"model":"gpt-6.1-terra-2026-09-12",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":null,
    \\   "tool_calls":[{"id":"call_2","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"b.py\"}"}},
    \\                 {"id":"call_3","type":"function","function":{"name":"run","arguments":"{}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":900,"completion_tokens":40,"total_tokens":940,
    \\          "prompt_tokens_details":{"cached_tokens":768,"audio_tokens":0},"completion_tokens_details":{"reasoning_tokens":16}},
    \\ "service_tier":"flex","system_fingerprint":"fp_1"}
;

pub const sample_reply_facts =
    \\reply_id=chatcmpl-9x
    \\model_answered=gpt-6.1-terra-2026-09-12
    \\tool_call index=0 runs=program kind=function id=call_2 name=read_file
    \\tool_input index=0 {"path":"b.py"}
    \\tool_call index=1 runs=program kind=function id=call_3 name=run
    \\tool_input index=1 {}
    \\stop=tool_calls
    \\tokens.input=900
    \\tokens.output=40
    \\tokens.total=940
    \\tokens.cache_read=768
    \\tokens.reasoning=16
    \\tier_answered=flex
    \\
;

/// Two calls under way at once, their pieces interleaved.
pub const sample_stream = [_][]const u8{
    \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","service_tier":"flex","choices":[{"index":0,"delta":{"role":"assistant","content":null},"finish_reason":null}],"usage":null}
    ,
    \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_2","type":"function","function":{"name":"read_file","arguments":""}}]},"finish_reason":null}],"usage":null}
    ,
    \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]},"finish_reason":null}],"usage":null}
    ,
    \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_3","type":"function","function":{"name":"run","arguments":"{"}}]},"finish_reason":null}],"usage":null}
    ,
    \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"b.py\"}"}},{"index":1,"function":{"arguments":"}"}}]},"finish_reason":null}],"usage":null}
    ,
    \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"usage":null}
    ,
    \\{"id":"chatcmpl-9x","object":"chat.completion.chunk","model":"gpt-6.1-terra-2026-09-12","choices":[],"usage":{"prompt_tokens":900,"completion_tokens":40,"total_tokens":940,"prompt_tokens_details":{"cached_tokens":768},"completion_tokens_details":{"reasoning_tokens":16}}}
    ,
};

pub const sample_stream_facts =
    \\reply_id=chatcmpl-9x
    \\model_answered=gpt-6.1-terra-2026-09-12
    \\tier_answered=flex
    \\tool_call index=0 runs=program kind=function id=call_2 name=read_file
    \\tool_call index=1 runs=program kind=function id=call_3 name=run
    \\tool_input index=0 {"path":"b.py"}
    \\tool_input index=1 {}
    \\stop=tool_calls
    \\tokens.input=900
    \\tokens.output=40
    \\tokens.total=940
    \\tokens.cache_read=768
    \\tokens.reasoning=16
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

test "a request's facts, whole and in pieces" {
    var prng = std.Random.DefaultPrng.init(51);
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
}

test "a reply read whole, and a stream whose two calls arrive interleaved" {
    var prng = std.Random.DefaultPrng.init(52);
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
    }
}
