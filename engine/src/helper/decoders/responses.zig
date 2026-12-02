//! OpenAI's Responses format: a request to `/responses`, and its reply as one JSON document, as
//! a stream of events, or as the same events in WebSocket messages (`adapters-follow-formats`).
//!
//! A stream says most things several times: an item is opened, filled by deltas, closed, and
//! given once more in `response.completed`. The facts are taken from one place each: an item
//! from the event that closes it (`response.output_item.done`), and the counts, the model and
//! the status from the response object. Over a WebSocket the program sends `response.create`
//! messages, read as requests; `previous_response_id` ties each to the reply before it.
//! Encrypted reasoning is counted in bytes and never passed on.

const std = @import("std");
const json = @import("json.zig");
const walk = @import("walk.zig");
const facts = @import("facts.zig");
const tools = @import("tools.zig");

const whole = facts.whole;

pub const ReplyKey = enum {
    unknown,
    type,
    response,
    id,
    model,
    status,
    incomplete_details,
    reason,
    usage,
    input_tokens,
    output_tokens,
    total_tokens,
    input_tokens_details,
    cached_tokens,
    output_tokens_details,
    reasoning_tokens,
    previous_response_id,
    conversation,
    service_tier,
    output,
    item,
    output_index,
    call_id,
    name,
    arguments,
    input,
    action,
    encrypted_content,
    @"error",
    code,
};

fn isCallKind(kind: []const u8) bool {
    return std.mem.endsWith(u8, kind, "_call");
}

pub fn Reply(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        /// Of the document being read.
        event_type: facts.Text(64) = .{},
        output_index: ?u32 = null,
        kind: facts.Text(40) = .{},
        item_id: facts.Text(128) = .{},
        call_id: facts.Text(128) = .{},
        name: facts.Text(128) = .{},
        told: bool = false,
        scratch: facts.Text(160) = .{},
        /// Of the whole reply: what was already said, so that a stream says it once.
        said_id: facts.Text(128) = .{},
        said_model: facts.Text(128) = .{},
        said_stop: facts.Text(40) = .{},
        reasoning: u64 = 0,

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
            defer self.resetDocument();
            try self.w.finish();
            // An item closed by its event: the call is told if its input did not tell it already.
            if (self.event_type.eql("response.output_item.done") and isCallKind(self.kind.slice())) {
                const i = self.output_index orelse 0;
                self.tell(i);
                self.sink.fact(.{ .tool_call_end = i });
            }
        }

        fn resetDocument(self: *Self) void {
            self.w.reset();
            self.event_type.clear();
            self.output_index = null;
            self.resetItem();
            self.scratch.clear();
        }

        fn resetItem(self: *Self) void {
            self.kind.clear();
            self.item_id.clear();
            self.call_id.clear();
            self.name.clear();
            self.told = false;
        }

        pub fn finish(self: *Self) void {
            if (self.reasoning != 0) self.sink.fact(.{ .reasoning_bytes = self.reasoning });
            self.reasoning = 0;
        }

        fn tell(self: *Self, index: u32) void {
            if (self.told) return;
            self.told = true;
            const id = if (self.call_id.set) self.call_id.slice() else self.item_id.slice();
            const kind = self.kind.slice();
            self.sink.fact(.{ .tool_call = .{ .index = index, .kind = kind, .id = id, .name = self.name.slice(), .cut = self.call_id.cut or self.item_id.cut or self.name.cut, .runs = if (self.kind.cut) .unknown else tools.responsesCall(kind) } });
        }

        pub fn twice(self: *Self, key: K) void {
            switch (key) {
                .model, .id, .status, .usage, .output, .item, .call_id, .name, .arguments, .input, .input_tokens, .output_tokens => self.sink.fact(.{ .twice = @tagName(key) }),
                else => {},
            }
        }

        pub fn raw(self: *Self, bytes: []const u8) void {
            self.sink.fact(.{ .tool_input = .{ .index = self.itemIndex(), .bytes = bytes } });
        }

        /// The index of the item being read: the event's, or its place in `output`.
        fn itemIndex(self: *Self) u32 {
            return self.output_index orelse self.w.indexAt(1) orelse 0;
        }

        pub fn value(self: *Self, w: *W, v: walk.Value) void {
            const full = w.path();
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            const in_stream = self.event_type.set;
            // The response object: at the root of a reply read whole, under `response` in an event.
            const wrapped = walk.startsWith(K, full, &.{.response});
            const r = if (wrapped) full[1..] else full;
            // An item: an element of `output` in a reply read whole, `item` in the event that
            // closes it. The copy of the items in a stream's last event is left out.
            const done = self.event_type.eql("response.output_item.done");
            const item: ?[]const K = if (!wrapped and walk.startsWith(K, full, &.{.item}) and done)
                full[1..]
            else if (!wrapped and !in_stream and walk.startsWith(K, full, &.{.output}))
                full[1..]
            else
                null;

            switch (v) {
                .begin => |c| {
                    if (item) |ip| {
                        if (c.isObject() and ip.len == 0) {
                            self.resetItem();
                        } else if (is(ip, &.{.action})) {
                            self.tell(self.itemIndex());
                            w.captureRaw();
                        }
                    }
                },
                .end => |c| {
                    if (item) |ip| {
                        if (c.isObject() and ip.len == 0 and walk.startsWith(K, full, &.{.output}) and isCallKind(self.kind.slice())) {
                            const i = self.itemIndex();
                            self.tell(i);
                            self.sink.fact(.{ .tool_call_end = i });
                        }
                    }
                },
                .string => |piece| {
                    if (item) |ip| {
                        if (is(ip, &.{.type})) {
                            self.kind.add(piece.bytes);
                        } else if (is(ip, &.{.id})) {
                            self.item_id.add(piece.bytes);
                        } else if (is(ip, &.{.call_id})) {
                            self.call_id.add(piece.bytes);
                        } else if (is(ip, &.{.name})) {
                            self.name.add(piece.bytes);
                        } else if (is(ip, &.{.arguments}) or is(ip, &.{.input})) {
                            self.tell(self.itemIndex());
                            if (piece.bytes.len > 0) self.sink.fact(.{ .tool_input = .{ .index = self.itemIndex(), .bytes = piece.bytes } });
                        } else if (is(ip, &.{.encrypted_content})) {
                            self.reasoning += piece.bytes.len;
                        }
                        return;
                    }
                    if (!wrapped and is(full, &.{.type}) and !is(full, &.{.item})) {
                        // The root's `type`: an event's name in a stream, `response` or nothing in a
                        // reply read whole.
                        self.scratch.add(piece.bytes);
                        if (piece.last) {
                            if (std.mem.startsWith(u8, self.scratch.slice(), "response.") or self.scratch.eql("error")) {
                                self.event_type.add(self.scratch.slice());
                            }
                            self.scratch.clear();
                        }
                        return;
                    }
                    if (wrapped or !in_stream) {
                        if (is(r, &.{.id})) {
                            if (whole(&self.scratch, piece)) |text| {
                                if (!self.said_id.eql(text)) {
                                    self.said_id.clear();
                                    self.said_id.add(text);
                                    self.sink.fact(.{ .reply_id = text });
                                    if (self.scratch.cut) self.sink.fact(.{ .cut = "reply_id" });
                                }
                                self.scratch.clear();
                            }
                        } else if (is(r, &.{.model})) {
                            if (whole(&self.scratch, piece)) |text| {
                                if (!self.said_model.eql(text)) {
                                    self.said_model.clear();
                                    self.said_model.add(text);
                                    self.sink.fact(.{ .model_answered = text });
                                    if (self.scratch.cut) self.sink.fact(.{ .cut = "model_answered" });
                                }
                                self.scratch.clear();
                            }
                        } else if (is(r, &.{.status}) or is(r, &.{ .incomplete_details, .reason })) {
                            if (whole(&self.scratch, piece)) |text| {
                                // A reply under way has no outcome yet.
                                const under_way = std.mem.eql(u8, text, "in_progress") or std.mem.eql(u8, text, "queued");
                                if (!under_way and !self.said_stop.eql(text)) {
                                    self.said_stop.clear();
                                    self.said_stop.add(text);
                                    self.sink.fact(.{ .stop = text });
                                    if (self.scratch.cut) self.sink.fact(.{ .cut = "stop" });
                                }
                                self.scratch.clear();
                            }
                        } else if (is(r, &.{.previous_response_id})) {
                            if (whole(&self.scratch, piece)) |text| {
                                if (!(wrapped and !self.event_type.eql("response.created"))) {
                                    self.sink.fact(.{ .previous_reply = text });
                                    if (self.scratch.cut) self.sink.fact(.{ .cut = "previous_reply" });
                                }
                                self.scratch.clear();
                            }
                        } else if (is(r, &.{ .conversation, .id })) {
                            if (whole(&self.scratch, piece)) |text| {
                                if (!(wrapped and !self.event_type.eql("response.created"))) {
                                    self.sink.fact(.{ .conversation = text });
                                    if (self.scratch.cut) self.sink.fact(.{ .cut = "conversation" });
                                }
                                self.scratch.clear();
                            }
                        } else if (is(r, &.{.service_tier})) {
                            if (whole(&self.scratch, piece)) |text| {
                                if (!(wrapped and !self.event_type.eql("response.completed"))) {
                                    self.sink.fact(.{ .tier_answered = text });
                                    if (self.scratch.cut) self.sink.fact(.{ .cut = "tier_answered" });
                                }
                                self.scratch.clear();
                            }
                        } else if (is(r, &.{ .@"error", .code }) or is(r, &.{ .@"error", .type })) {
                            if (whole(&self.scratch, piece)) |text| {
                                self.sink.fact(.{ .failure = text });
                                if (self.scratch.cut) self.sink.fact(.{ .cut = "failure" });
                                self.scratch.clear();
                            }
                        }
                    }
                    if (!wrapped and self.event_type.eql("error") and is(full, &.{.code})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .failure = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "failure" });
                            self.scratch.clear();
                        }
                    }
                },
                .number => |text| {
                    if (!wrapped and is(full, &.{.output_index})) {
                        if (json.count(text)) |n| self.output_index = std.math.cast(u32, n);
                        return;
                    }
                    if (!(wrapped or !in_stream)) return;
                    const kind: facts.Tokens = if (is(r, &.{ .usage, .input_tokens }))
                        .input
                    else if (is(r, &.{ .usage, .output_tokens }))
                        .output
                    else if (is(r, &.{ .usage, .total_tokens }))
                        .total
                    else if (is(r, &.{ .usage, .input_tokens_details, .cached_tokens }))
                        .cache_read
                    else if (is(r, &.{ .usage, .output_tokens_details, .reasoning_tokens }))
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
    type,
    response,
    model,
    stream,
    reasoning,
    effort,
    service_tier,
    previous_response_id,
    conversation,
    id,
    prompt_cache_key,
    max_output_tokens,
    tools,
    input,
    call_id,
    output,
    name,
    server_label,
    environment,
    plugins,
    prompt,
};

/// A request body, or a `response.create` message sent over a WebSocket. What it asks the
/// provider for is facts; its input items, the tool results among them and the ids that tie it
/// to a conversation are the program's account. Each tool it turns on is told with who runs it.
pub fn Request(comptime Sink: type) type {
    return struct {
        sink: *Sink,
        w: W,
        scratch: facts.Text(256) = .{},
        items: u64 = 0,
        kind: facts.Text(40) = .{},
        id: facts.Text(128) = .{},
        bytes: u64 = 0,
        /// A WebSocket message of another type than `response.create` is no request.
        other_message: bool = false,
        /// Of the tool being read.
        tool: tools.Tool = .{},
        /// Of the document being read, and of every document so far.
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
            defer {
                self.w.reset();
                self.items = 0;
                self.declared_now = .{};
                self.other_message = false;
                self.scratch.clear();
            }
            try self.w.finish();
            if (self.other_message) return;
            self.sink.account(.{ .messages = self.items });
            self.sink.fact(.{ .tools = self.declared_now.total() });
        }

        pub fn twice(self: *Self, key: K) void {
            switch (key) {
                .model, .stream, .reasoning, .effort, .service_tier, .previous_response_id, .conversation, .tools, .input => self.sink.fact(.{ .twice = @tagName(key) }),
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

        /// A model that searches the web for the request is a tool the provider runs; one whose
        /// name was cut may be.
        fn declareModel(self: *Self, text: []const u8) void {
            if (self.scratch.cut) {
                self.declare(.unknown, "model");
            } else if (tools.searchModel(text)) {
                self.declare(.provider, "search_model");
            }
        }

        /// A tool: an object, read to its end. Anything else in `tools` is no tool a reader
        /// agrees on, and is told as one of a kind Silo does not know.
        fn toolValue(self: *Self, w: *W, v: walk.Value, p: []const K, nested: usize) void {
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            const element = w.indexAt(nested + 1) != null;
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
                    self.declare(tools.responsesTool(kind, self.tool.environment()), word);
                },
                .string => |piece| if (piece.last) self.declare(.unknown, ""),
                .number, .bool => self.declare(.unknown, ""),
                .null => if (element) self.declare(.unknown, ""),
            } else if (is(p, &.{ .tools, .type })) switch (v) {
                .string => |piece| self.tool.kindPiece(piece),
                .begin, .number, .bool, .null => self.tool.kindOther(),
                .end => {},
            } else if (is(p, &.{ .tools, .environment })) switch (v) {
                .begin => |c| if (c.isObject()) self.tool.envObject() else self.tool.envOther(),
                .string, .number, .bool, .null => self.tool.envOther(),
                .end => {},
            } else if (is(p, &.{ .tools, .environment, .type })) switch (v) {
                .string => |piece| self.tool.envPiece(piece),
                .begin, .number, .bool, .null => self.tool.envOther(),
                .end => {},
            } else if (is(p, &.{ .tools, .name }) or is(p, &.{ .tools, .server_label })) switch (v) {
                .string => |piece| self.tool.namePiece(piece),
                else => {},
            };
        }

        pub fn value(self: *Self, w: *W, v: walk.Value) void {
            const full = w.path();
            // Some clients nest the request under `response`.
            const p = if (walk.startsWith(K, full, &.{.response})) full[1..] else full;
            const nested = full.len - p.len;
            const is = struct {
                fn f(path: []const K, comptime want: []const K) bool {
                    return walk.is(K, path, want);
                }
            }.f;
            if (walk.startsWith(K, p, &.{.tools})) return self.toolValue(w, v, p, nested);
            if (tools.pluginsValue(K, self, w, v, p, nested)) return;
            // A saved prompt may turn on tools of its own, which this request does not write: any
            // value of it is a tool Silo cannot read.
            if (is(p, &.{.prompt})) {
                if (v.carries()) self.declare(.unknown, "prompt");
                return;
            }
            switch (v) {
                .begin => |c| {
                    if (is(p, &.{.input}) and w.indexAt(nested + 1) != null) {
                        self.items += 1;
                        if (c.isObject()) {
                            self.kind.clear();
                            self.id.clear();
                            self.bytes = 0;
                        }
                    } else if (is(p, &.{ .input, .output })) {
                        w.captureRaw();
                    }
                },
                .end => |c| {
                    if (c.isObject() and is(p, &.{.input}) and w.indexAt(nested + 1) != null) {
                        if (std.mem.endsWith(u8, self.kind.slice(), "_output")) self.sink.account(.{ .tool_result = .{ .id = self.id.slice(), .bytes = self.bytes, .cut = self.id.cut } });
                    }
                },
                .string => |piece| {
                    if (nested == 0 and is(p, &.{.type})) {
                        if (whole(&self.scratch, piece)) |text| {
                            if (!std.mem.eql(u8, text, "response.create")) self.other_message = true;
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.model})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.fact(.{ .model_asked = text });
                            if (self.scratch.cut) self.sink.fact(.{ .cut = "model_asked" });
                            self.declareModel(text);
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .reasoning, .effort })) {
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
                    } else if (is(p, &.{.previous_response_id})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.account(.{ .previous_reply = text });
                            if (self.scratch.cut) self.sink.account(.{ .cut = "previous_reply" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.conversation}) or is(p, &.{ .conversation, .id })) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.account(.{ .conversation = text });
                            if (self.scratch.cut) self.sink.account(.{ .cut = "conversation" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{.prompt_cache_key})) {
                        if (whole(&self.scratch, piece)) |text| {
                            self.sink.account(.{ .client_tag = text });
                            if (self.scratch.cut) self.sink.account(.{ .cut = "client_tag" });
                            self.scratch.clear();
                        }
                    } else if (is(p, &.{ .input, .type })) {
                        self.kind.add(piece.bytes);
                    } else if (is(p, &.{ .input, .call_id })) {
                        self.id.add(piece.bytes);
                    } else if (is(p, &.{ .input, .output })) {
                        self.bytes += piece.bytes.len;
                    }
                },
                .number => |text| {
                    if (is(p, &.{.max_output_tokens})) {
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
    \\{"model":"gpt-6.2-sol","stream":true,"store":false,"reasoning":{"effort":"high","summary":"auto"},
    \\ "service_tier":"priority","previous_response_id":"resp_0aa","prompt_cache_key":"thread-77",
    \\ "max_output_tokens":8192,"instructions":"You are Codex.",
    \\ "tools":[{"type":"function","name":"exec_command"},{"type":"custom","name":"apply_patch"},{"type":"web_search"}],
    \\ "input":[{"type":"message","role":"user","content":[{"type":"input_text","text":"run the tests"}]},
    \\          {"type":"function_call","call_id":"call_A","name":"exec_command","arguments":"{\"cmd\":\"ls\"}"},
    \\          {"type":"function_call_output","call_id":"call_A","output":"a.txt\nb.txt"},
    \\          {"type":"custom_tool_call_output","call_id":"call_B","output":[{"type":"input_text","text":"done"}]}]}
;

pub const sample_request_facts =
    \\model_asked=gpt-6.2-sol
    \\stream=true
    \\effort=high
    \\speed=priority
    \\program.previous_reply=resp_0aa
    \\program.client_tag=thread-77
    \\max_output=8192
    \\tool_declared index=0 runs=program kind=function name=exec_command
    \\tool_declared index=1 runs=program kind=custom name=apply_patch
    \\tool_declared index=2 runs=provider kind=web_search name=
    \\program.tool_result id=call_A bytes=11
    \\program.tool_result id=call_B bytes=37
    \\program.messages=4
    \\tools=3
    \\
;

pub const sample_reply =
    \\{"id":"resp_0bb","object":"response","status":"completed","model":"gpt-6.2-sol-2026-10-01",
    \\ "previous_response_id":"resp_0aa","service_tier":"priority",
    \\ "output":[{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"gAAAAABencrypted=="},
    \\           {"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Running."}]},
    \\           {"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":"{\"cmd\":\"cargo test\"}"},
    \\           {"type":"custom_tool_call","id":"ctc_1","call_id":"call_D","name":"apply_patch","input":"*** Begin Patch\n*** End Patch"}],
    \\ "usage":{"input_tokens":12000,"input_tokens_details":{"cached_tokens":11000},"output_tokens":300,
    \\          "output_tokens_details":{"reasoning_tokens":120},"total_tokens":12300}}
;

pub const sample_reply_facts =
    \\reply_id=resp_0bb
    \\stop=completed
    \\model_answered=gpt-6.2-sol-2026-10-01
    \\previous_reply=resp_0aa
    \\tier_answered=priority
    \\tool_call index=2 runs=program kind=function_call id=call_C name=exec_command
    \\tool_input index=2 {"cmd":"cargo test"}
    \\tool_call index=3 runs=program kind=custom_tool_call id=call_D name=apply_patch
    \\tool_input index=3 *** Begin Patch
    \\*** End Patch
    \\tokens.input=12000
    \\tokens.cache_read=11000
    \\tokens.output=300
    \\tokens.reasoning=120
    \\tokens.total=12300
    \\reasoning_bytes=18
    \\
;

pub const sample_stream = [_][]const u8{
    \\{"type":"response.created","sequence_number":0,"response":{"id":"resp_0bb","object":"response","status":"in_progress","model":"gpt-6.2-sol-2026-10-01","previous_response_id":"resp_0aa","output":[],"usage":null}}
    ,
    \\{"type":"response.in_progress","sequence_number":1,"response":{"id":"resp_0bb","status":"in_progress","model":"gpt-6.2-sol-2026-10-01","output":[]}}
    ,
    \\{"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[]}}
    ,
    \\{"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"gAAAAABencrypted=="}}
    ,
    \\{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":""}}
    ,
    \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":1,"delta":"{\"cmd\":\"cargo"}
    ,
    \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":1,"delta":" test\"}"}
    ,
    \\{"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":1,"arguments":"{\"cmd\":\"cargo test\"}"}
    ,
    \\{"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":"{\"cmd\":\"cargo test\"}"}}
    ,
    \\{"type":"response.completed","response":{"id":"resp_0bb","status":"completed","model":"gpt-6.2-sol-2026-10-01","service_tier":"priority","output":[{"type":"reasoning","id":"rs_1","encrypted_content":"gAAAAABencrypted=="},{"type":"function_call","id":"fc_1","call_id":"call_C","name":"exec_command","arguments":"{\"cmd\":\"cargo test\"}"}],"usage":{"input_tokens":12000,"input_tokens_details":{"cached_tokens":11000},"output_tokens":300,"output_tokens_details":{"reasoning_tokens":120},"total_tokens":12300}}}
    ,
};

pub const sample_stream_facts =
    \\reply_id=resp_0bb
    \\model_answered=gpt-6.2-sol-2026-10-01
    \\previous_reply=resp_0aa
    \\tool_call index=1 runs=program kind=function_call id=call_C name=exec_command
    \\tool_input index=1 {"cmd":"cargo test"}
    \\stop=completed
    \\tier_answered=priority
    \\tokens.input=12000
    \\tokens.cache_read=11000
    \\tokens.output=300
    \\tokens.reasoning=120
    \\tokens.total=12300
    \\reasoning_bytes=18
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

test "a request's facts, whole and in pieces, and a WebSocket message that is no request" {
    var prng = std.Random.DefaultPrng.init(41);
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

        out.clearRetainingCapacity();
        try req.feed("{\"type\":\"response.cancel\",\"response_id\":\"resp_1\"}");
        try req.end();
        try testing.expectEqualStrings("", out.items);
        try req.feed("{\"type\":\"response.create\",\"model\":\"gpt-6.2-sol\",\"previous_response_id\":\"resp_9\",\"input\":[{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"ok\"}]}");
        try req.end();
        try testing.expectEqualStrings("model_asked=gpt-6.2-sol\nprogram.previous_reply=resp_9\nprogram.tool_result id=c1 bytes=2\nprogram.messages=1\ntools=0\n", out.items);
    }
}

test "a reply read whole, and a reply as a stream" {
    var prng = std.Random.DefaultPrng.init(42);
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
