//! Anthropic's Messages format: a request to `/v1/messages`, and its reply as one JSON document
//! or as a stream of events (`adapters-follow-formats`).
//!
//! A reply read whole and the same reply read as a stream give the same facts. In a stream each
//! event is one JSON document: `message_start` wraps the message, `content_block_start` opens a
//! block, `content_block_delta` carries a piece of it, and `message_delta` ends with the stop
//! reason and the counts. Hidden reasoning (`thinking`, its signature, `redacted_thinking`) is
//! counted in bytes and never passed on.

const std = @import("std");
const json = @import("json.zig");
const walk = @import("walk.zig");
const facts = @import("facts.zig");
const tools = @import("tools.zig");

pub const ReplyKey = enum {
    unknown,
    type,
    message,
    id,
    model,
    content,
    content_block,
    index,
    delta,
    partial_json,
    name,
    input,
    thinking,
    signature,
    data,
    stop_reason,
    usage,
    input_tokens,
    output_tokens,
    cache_read_input_tokens,
    cache_creation_input_tokens,
    cache_creation,
    ephemeral_5m_input_tokens,
    ephemeral_1h_input_tokens,
    service_tier,
    @"error",
};

fn isToolKind(kind: []const u8) bool {
    return std.mem.endsWith(u8, kind, "tool_use");
}

const whole = facts.whole;

pub fn Reply(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        /// Of the document being read: the event's type, its index, and the block it describes.
        event_type: facts.Text(40) = .{},
        index: ?u32 = null,
        kind: facts.Text(32) = .{},
        id: facts.Text(128) = .{},
        name: facts.Text(128) = .{},
        /// Whether the block's call was already told.
        told: bool = false,
        scratch: facts.Text(160) = .{},
        /// Of the whole reply.
        open: u64 = 0,
        reasoning: u64 = 0,

        const Self = @This();
        const K = ReplyKey;
        const W = walk.Walker(K, Self);

        pub fn init(self: *Self, sink: *Sink) void {
            self.* = .{ .sink = sink, .w = undefined };
            self.w = W.init(self);
        }

        /// Bytes of one JSON document: the whole reply, or one event of a stream.
        pub fn feed(self: *Self, bytes: []const u8) json.Error!void {
            return self.w.feed(bytes);
        }

        /// The document ended; the next bytes start another.
        pub fn end(self: *Self) json.Error!void {
            defer self.resetDocument();
            try self.w.finish();
            if (self.event_type.eql("content_block_start") and isToolKind(self.kind.slice())) {
                self.tell(self.index orelse 0);
            } else if (self.event_type.eql("content_block_stop")) {
                const i = self.index orelse 0;
                if (i < 64 and self.open & (@as(u64, 1) << @intCast(i)) != 0) {
                    self.open &= ~(@as(u64, 1) << @intCast(i));
                    self.sink.fact(.{ .tool_call_end = i });
                }
            }
        }

        fn resetDocument(self: *Self) void {
            self.w.reset();
            self.event_type.clear();
            self.index = null;
            self.resetBlock();
            self.scratch.clear();
        }

        fn resetBlock(self: *Self) void {
            self.kind.clear();
            self.id.clear();
            self.name.clear();
            self.told = false;
        }

        /// Nothing more comes of this reply.
        pub fn finish(self: *Self) void {
            if (self.reasoning != 0) self.sink.fact(.{ .reasoning_bytes = self.reasoning });
            self.reasoning = 0;
        }

        fn tell(self: *Self, index: u32) void {
            if (self.told) return;
            self.told = true;
            if (index < 64) self.open |= @as(u64, 1) << @intCast(index);
            const kind = self.kind.slice();
            self.sink.fact(.{ .tool_call = .{ .index = index, .kind = kind, .id = self.id.slice(), .name = self.name.slice(), .cut = self.id.cut or self.name.cut, .runs = if (self.kind.cut) .unknown else tools.anthropicCall(kind) } });
        }

        pub fn twice(self: *Self, key: K) void {
            switch (key) {
                .model, .id, .stop_reason, .usage, .input_tokens, .output_tokens, .content, .type, .name, .input => self.sink.fact(.{ .twice = @tagName(key) }),
                else => {},
            }
        }

        pub fn raw(self: *Self, bytes: []const u8) void {
            // The input of a block of a reply read whole.
            self.sink.fact(.{ .tool_input = .{ .index = self.w.indexAt(1) orelse 0, .bytes = bytes } });
        }

        pub fn value(self: *Self, w: *W, v: walk.Value) void {
            const full = w.path();
            // `message_start` wraps the message: its fields are read as the message's own.
            const wrapped = walk.startsWith(K, full, &.{.message});
            const p = if (wrapped) full[1..] else full;
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            switch (v) {
                .begin => |c| {
                    if (c.isObject() and is(p, &.{.content}) and w.indexAt(full.len) != null) {
                        self.resetBlock();
                    } else if (is(p, &.{ .content, .input })) {
                        self.tell(w.indexAt(full.len - 1) orelse 0);
                        w.captureRaw();
                    } else if (c.isObject() and is(p, &.{.content_block})) {
                        self.resetBlock();
                    }
                },
                .end => |c| {
                    if (!c.isObject() or !is(p, &.{.content})) return;
                    if (w.indexAt(full.len)) |i| {
                        if (isToolKind(self.kind.slice())) {
                            self.tell(i);
                            if (i < 64) self.open &= ~(@as(u64, 1) << @intCast(i));
                            self.sink.fact(.{ .tool_call_end = i });
                        }
                    }
                },
                .string => |piece| {
                    if (is(p, &.{.model})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .model_answered = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "model_answered" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.id})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .reply_id = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "reply_id" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.stop_reason}) or is(p, &.{ .delta, .stop_reason })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .stop = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "stop" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .usage, .service_tier })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .tier_answered = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "tier_answered" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .@"error", .type })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .failure = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "failure" });
                            self.scratch.clear();
                        }
                    } else if (!wrapped and is(p, &.{.type})) {
                        self.event_type.add(piece.bytes);
                    } else if (is(p, &.{ .content_block, .type }) or is(p, &.{ .content, .type })) {
                        self.kind.add(piece.bytes);
                    } else if (is(p, &.{ .content_block, .id }) or is(p, &.{ .content, .id })) {
                        self.id.add(piece.bytes);
                    } else if (is(p, &.{ .content_block, .name }) or is(p, &.{ .content, .name })) {
                        self.name.add(piece.bytes);
                    } else if (is(p, &.{ .delta, .partial_json })) {
                        if (piece.bytes.len > 0) self.sink.fact(.{ .tool_input = .{ .index = self.index orelse 0, .bytes = piece.bytes } });
                    } else if (is(p, &.{ .delta, .thinking }) or is(p, &.{ .delta, .signature }) or
                        is(p, &.{ .content_block, .thinking }) or is(p, &.{ .content_block, .signature }) or is(p, &.{ .content_block, .data }) or
                        is(p, &.{ .content, .thinking }) or is(p, &.{ .content, .signature }) or is(p, &.{ .content, .data }))
                    {
                        self.reasoning += piece.bytes.len;
                    }
                },
                .number => |text| {
                    if (!wrapped and is(p, &.{.index})) {
                        if (json.count(text)) |n| self.index = std.math.cast(u32, n);
                        return;
                    }
                    const kind: facts.Tokens = if (is(p, &.{ .usage, .input_tokens }))
                        .input
                    else if (is(p, &.{ .usage, .output_tokens }))
                        .output
                    else if (is(p, &.{ .usage, .cache_read_input_tokens }))
                        .cache_read
                    else if (is(p, &.{ .usage, .cache_creation_input_tokens }))
                        .cache_write
                    else if (is(p, &.{ .usage, .cache_creation, .ephemeral_5m_input_tokens }))
                        .cache_write_5m
                    else if (is(p, &.{ .usage, .cache_creation, .ephemeral_1h_input_tokens }))
                        .cache_write_1h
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
    max_tokens,
    thinking,
    type,
    budget_tokens,
    output_config,
    effort,
    speed,
    service_tier,
    metadata,
    user_id,
    messages,
    content,
    tool_use_id,
    tools,
    name,
    mcp_servers,
    plugins,
    id,
};

/// A request. What it asks the provider for is facts; its turns, and the tool results in them,
/// are the program's account. Each tool it turns on is told with who runs it, and so is each
/// MCP server it asks Anthropic to connect to.
pub fn Request(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        scratch: facts.Text(256) = .{},
        messages: u64 = 0,
        /// Of the content block being read: its type, the call it answers, and its size.
        kind: facts.Text(32) = .{},
        id: facts.Text(128) = .{},
        bytes: u64 = 0,
        /// Of the tool, or the MCP server, being read.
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
                self.kind.clear();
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
                .model, .stream, .max_tokens, .thinking, .output_config, .effort, .speed, .service_tier, .messages, .tools, .budget_tokens, .mcp_servers, .plugins => self.sink.fact(.{ .twice = @tagName(key) }),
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
                    self.declare(tools.anthropicTool(kind), word);
                },
                .string => |piece| if (piece.last) self.declare(.unknown, ""),
                .number, .bool => self.declare(.unknown, ""),
                .null => if (element) self.declare(.unknown, ""),
            } else if (is(p, &.{ .tools, .type })) switch (v) {
                .string => |piece| self.tool.kindPiece(piece),
                .begin => self.tool.kindOther(),
                .number, .bool, .null => self.tool.kindOther(),
                .end => {},
            } else if (is(p, &.{ .tools, .name })) switch (v) {
                .string => |piece| self.tool.namePiece(piece),
                else => {},
            };
        }

        /// An MCP server Anthropic connects to itself: an element of `mcp_servers`, or any
        /// value of it that is not a list, told when its name is read.
        fn serverValue(self: *Self, w: *W, v: walk.Value, p: []const K) void {
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            const element = w.indexAt(1) != null;
            if (is(p, &.{.mcp_servers})) switch (v) {
                .begin => |c| {
                    if (c.isObject() and element) {
                        self.tool.reset();
                    } else if (element or c.isObject()) {
                        self.declare(.provider, "mcp_servers");
                    }
                },
                .end => |c| if (c.isObject() and element) self.declare(.provider, "mcp_servers"),
                .string => |piece| if (piece.last) self.declare(.provider, "mcp_servers"),
                .number, .bool => self.declare(.provider, "mcp_servers"),
                .null => if (element) self.declare(.provider, "mcp_servers"),
            } else if (is(p, &.{ .mcp_servers, .name })) switch (v) {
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
            if (walk.startsWith(K, p, &.{.mcp_servers})) return self.serverValue(w, v, p);
            // A gateway that serves this format (OpenRouter's) also takes its plugins and its
            // `:online` models, which search the web for the model.
            if (tools.pluginsValue(K, self, w, v, p, 0)) return;
            switch (v) {
                .begin => |c| {
                    if (c.isObject() and is(p, &.{.messages}) and w.indexAt(1) != null) {
                        self.messages += 1;
                    } else if (c.isObject() and is(p, &.{ .messages, .content }) and w.indexAt(2) != null) {
                        self.kind.clear();
                        self.id.clear();
                        self.bytes = 0;
                    } else if (is(p, &.{ .messages, .content, .content })) {
                        w.captureRaw();
                    }
                },
                .end => |c| {
                    if (c.isObject() and is(p, &.{ .messages, .content }) and w.indexAt(2) != null) {
                        if (self.kind.eql("tool_result")) self.sink.account(.{ .tool_result = .{ .id = self.id.slice(), .bytes = self.bytes, .cut = self.id.cut } });
                    }
                },
                .string => |piece| {
                    if (is(p, &.{.model})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .model_asked = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "model_asked" });
                            // A model that searches the web is a tool the provider runs; one
                            // whose name was cut may be.
                            if (self.scratch.cut) {
                                self.declare(.unknown, "model");
                            } else if (tools.searchModel(text)) {
                                self.declare(.provider, "search_model");
                            }
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .thinking, .type })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .thinking = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "thinking" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .output_config, .effort })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .effort = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "effort" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.speed}) or is(p, &.{.service_tier})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .speed = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "speed" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .metadata, .user_id })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.account(.{ .client_tag = text });
                            if (self.scratch.cut) self.sink.account(.{ .cut = "client_tag" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .messages, .content, .type })) {
                        self.kind.add(piece.bytes);
                    } else if (is(p, &.{ .messages, .content, .tool_use_id })) {
                        self.id.add(piece.bytes);
                    } else if (is(p, &.{ .messages, .content, .content })) {
                        self.bytes += piece.bytes.len;
                    }
                },
                .number => |text| {
                    if (is(p, &.{.max_tokens})) {
                        if (json.count(text)) |n| self.sink.fact(.{ .max_output = n });
                    } else if (is(p, &.{ .thinking, .budget_tokens })) {
                        if (json.count(text)) |n| self.sink.fact(.{ .thinking_budget = n });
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
    \\{"model":"claude-fable-5-2","max_tokens":32000,"stream":true,
    \\ "thinking":{"type":"adaptive","budget_tokens":16000},"output_config":{"effort":"high"},"speed":"fast",
    \\ "metadata":{"user_id":"user_abc_account_def_session_0123"},
    \\ "system":[{"type":"text","text":"You are an agent.","cache_control":{"type":"ephemeral"}}],
    \\ "tools":[{"name":"bash","input_schema":{"type":"object"}},{"name":"edit","input_schema":{"type":"object"}}],
    \\ "messages":[
    \\  {"role":"user","content":"list the files"},
    \\  {"role":"assistant","content":[{"type":"thinking","thinking":"hm","signature":"c2ln"},{"type":"tool_use","id":"toolu_01A","name":"bash","input":{"command":"ls"}}]},
    \\  {"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01A","content":"a.txt\nb.txt"},
    \\                             {"type":"tool_result","tool_use_id":"toolu_01B","content":[{"type":"text","text":"ok"}]}]}
    \\ ]}
;

pub const sample_request_facts =
    \\model_asked=claude-fable-5-2
    \\max_output=32000
    \\stream=true
    \\thinking=adaptive
    \\thinking_budget=16000
    \\effort=high
    \\speed=fast
    \\program.client_tag=user_abc_account_def_session_0123
    \\tool_declared index=0 runs=program kind= name=bash
    \\tool_declared index=1 runs=program kind= name=edit
    \\program.tool_result id=toolu_01A bytes=11
    \\program.tool_result id=toolu_01B bytes=29
    \\program.messages=3
    \\tools=2
    \\
;

pub const sample_reply =
    \\{"id":"msg_01XYZ","type":"message","role":"assistant","model":"claude-fable-5-2-20261101",
    \\ "content":[{"type":"thinking","thinking":"let me look","signature":"EuYBCkQ="},
    \\            {"type":"text","text":"I will list the files."},
    \\            {"type":"tool_use","id":"toolu_01A","name":"bash","input":{"command":"ls -la","timeout":5}}],
    \\ "stop_reason":"tool_use","stop_sequence":null,
    \\ "usage":{"input_tokens":25,"cache_creation_input_tokens":1200,"cache_read_input_tokens":90000,
    \\          "cache_creation":{"ephemeral_5m_input_tokens":1200,"ephemeral_1h_input_tokens":0},
    \\          "output_tokens":64,"service_tier":"standard"}}
;

pub const sample_reply_facts =
    \\reply_id=msg_01XYZ
    \\model_answered=claude-fable-5-2-20261101
    \\tool_call index=2 runs=program kind=tool_use id=toolu_01A name=bash
    \\tool_input index=2 {"command":"ls -la","timeout":5}
    \\stop=tool_use
    \\tokens.input=25
    \\tokens.cache_write=1200
    \\tokens.cache_read=90000
    \\tokens.cache_write_5m=1200
    \\tokens.cache_write_1h=0
    \\tokens.output=64
    \\tier_answered=standard
    \\reasoning_bytes=19
    \\
;

/// The same reply as a stream: one JSON document per event.
pub const sample_stream = [_][]const u8{
    \\{"type":"message_start","message":{"id":"msg_01XYZ","type":"message","role":"assistant","model":"claude-fable-5-2-20261101","content":[],"stop_reason":null,"usage":{"input_tokens":25,"cache_creation_input_tokens":1200,"cache_read_input_tokens":90000,"output_tokens":1}}}
    ,
    \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
    ,
    \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"let me look"}}
    ,
    \\{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EuYBCkQ="}}
    ,
    \\{"type":"content_block_stop","index":0}
    ,
    \\{"type":"ping"}
    ,
    \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
    ,
    \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"I will list the files."}}
    ,
    \\{"type":"content_block_stop","index":1}
    ,
    \\{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_01A","name":"bash","input":{}}}
    ,
    \\{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":""}}
    ,
    \\{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\":\"ls"}}
    ,
    \\{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":" -la\",\"timeout\":5}"}}
    ,
    \\{"type":"content_block_stop","index":2}
    ,
    \\{"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":64}}
    ,
    \\{"type":"message_stop"}
    ,
};

pub const sample_stream_facts =
    \\reply_id=msg_01XYZ
    \\model_answered=claude-fable-5-2-20261101
    \\tokens.input=25
    \\tokens.cache_write=1200
    \\tokens.cache_read=90000
    \\tokens.output=1
    \\tool_call index=2 runs=program kind=tool_use id=toolu_01A name=bash
    \\tool_input index=2 {"command":"ls -la","timeout":5}
    \\stop=tool_use
    \\tokens.output=64
    \\reasoning_bytes=19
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
    var prng = std.Random.DefaultPrng.init(31);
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

test "a reply read whole, and the same reply as a stream" {
    var prng = std.Random.DefaultPrng.init(32);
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

test "an error reply, a key that comes twice, and an event that is not JSON" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var lines: trace.Lines = .{ .out = &out, .gpa = testing.allocator };
    defer lines.deinit();
    var reply: Reply(trace.Lines) = undefined;
    reply.init(&lines);
    try reply.feed("{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}");
    try reply.end();
    try testing.expectEqualStrings("failure=rate_limit_error\n", out.items);

    out.clearRetainingCapacity();
    var req: Request(trace.Lines) = undefined;
    req.init(&lines);
    try req.feed("{\"model\":\"cheap\",\"mod\\u0065l\":\"dear\",\"messages\":[]}");
    try req.end();
    try testing.expectEqualStrings("model_asked=cheap\ntwice=model\nmodel_asked=dear\nprogram.messages=0\ntools=0\n", out.items);

    // One event that is not JSON is refused, and the next is read.
    out.clearRetainingCapacity();
    reply.init(&lines);
    try testing.expectError(error.Syntax, reply.feed("{\"type\":\"message_delta\",oops"));
    try testing.expectError(error.Syntax, reply.end());
    try reply.feed("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}");
    try reply.end();
    try testing.expectEqualStrings("stop=end_turn\ntokens.output=7\n", out.items);
}
