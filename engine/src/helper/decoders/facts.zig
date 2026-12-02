//! What a format decoder says of a model call (`model-calls-in-the-record`), on two sides of a
//! line that the types keep:
//!
//! - a `Fact` is something read from the bytes that passed the boundary and that the boundary can
//!   stand behind: what the request asks the provider for (the model, the effort, the tools it
//!   turns on) and what the provider answered (the model that answered, the token counts, the
//!   tool calls in its reply, that hidden reasoning passed and its size);
//! - an `Account` is what the program inside the computer wrote of its own conversation, and
//!   that nothing outside can check: the turns it sent, the tool results it says came back, the
//!   ids it ties turns and conversations with. A hostile program can write anything there, so it
//!   is the program's unverified account, never a fact.
//!
//! A sink takes them by two methods, `fact(Fact)` and `account(Account)`, so the one is never
//! passed for the other. What the boundary sees around the bytes (the host, the status, the
//! sizes and the timing) is the boundary's own and does not come from here.
//!
//! A decoder gives no opinion and holds no price, budget or account: those are for extensions
//! (`adapters-follow-formats`). It gives each fact when it reads it, so a count that the provider
//! sends twice in one stream is given twice, and whoever keeps the record takes the last. Text in
//! a fact is valid during the call only.

const std = @import("std");
const json = @import("json.zig");
const tools = @import("tools.zig");
const shown = @import("shown.zig");

pub const Format = enum {
    anthropic_messages,
    openai_responses,
    openai_chat,
    gemini,

    pub fn name(f: Format) []const u8 {
        return switch (f) {
            .anthropic_messages => "anthropic-messages",
            .openai_responses => "openai-responses",
            .openai_chat => "openai-chat",
            .gemini => "gemini",
        };
    }
};

pub const Side = enum { request, reply };

pub const Tokens = enum {
    input,
    output,
    cache_read,
    cache_write,
    cache_write_5m,
    cache_write_1h,
    reasoning,
    tool_prompt,
    total,
};

pub const ToolCall = struct {
    /// Which call of the reply: the provider's own index.
    index: u32,
    /// The provider's word for the kind of call, such as `tool_use` or `web_search_call`.
    kind: []const u8,
    id: []const u8,
    name: []const u8,
    /// Who runs it: the program in the computer, or the provider (`tools-the-provider-runs`).
    runs: tools.Runner,
    /// Whether the id or the name was longer than what is kept, and is cut.
    cut: bool = false,
};

/// A tool the request turns on (`tools-the-provider-runs`).
pub const ToolDeclared = struct {
    /// Its place among the tools the request turns on.
    index: u32,
    /// Who runs it. `unknown` is a kind Silo does not know.
    runs: tools.Runner,
    /// The provider's word for its kind: a `type`, or a key in Google's format. Empty for a tool
    /// the program defines by its name and input alone.
    kind: []const u8,
    name: []const u8,
    /// Whether the name was longer than what is kept, and is cut.
    cut: bool = false,
};

pub const Fact = union(enum) {
    // In a request: what it asks the provider for.
    model_asked: []const u8,
    stream: bool,
    effort: []const u8,
    /// The kind of thinking asked for, in the provider's word.
    thinking: []const u8,
    thinking_budget: u64,
    /// The speed or service tier asked for.
    speed: []const u8,
    max_output: u64,
    /// How many tools the request turns on.
    tools: u64,
    tool_declared: ToolDeclared,

    // In a reply: what the provider answered.
    model_answered: []const u8,
    /// The service tier the provider says it used.
    tier_answered: []const u8,
    reply_id: []const u8,
    /// The reply the provider says this one follows, and the conversation it says it belongs to.
    previous_reply: []const u8,
    conversation: []const u8,
    stop: []const u8,
    tokens: struct { kind: Tokens, n: u64 },
    tool_call: ToolCall,
    /// The next bytes of a call's input, as JSON text.
    tool_input: struct { index: u32, bytes: []const u8 },
    tool_call_end: u32,
    /// Hidden reasoning passed: its size, never its content.
    reasoning_bytes: u64,
    /// The kind of error the provider answered.
    failure: []const u8,

    // On either side.
    /// A key that carries a fact came twice in one object: two readers may take different ones.
    twice: []const u8,
    /// The text of the fact of this name, just given, was longer than what is kept and is cut.
    cut: []const u8,
};

/// What the program wrote of its own conversation, in a request.
pub const Account = union(enum) {
    /// How many turns the request holds: messages, input items or contents.
    messages: u64,
    /// A tool call's result the program says came back: the call's id and the result's size.
    tool_result: struct { id: []const u8, bytes: u64, cut: bool = false },
    /// The reply the program says this request follows.
    previous_reply: []const u8,
    /// The conversation the program says this request belongs to.
    conversation: []const u8,
    /// What the program sends to tell its sessions apart.
    client_tag: []const u8,
    /// The text of the line of this name, just given, was longer than what is kept and is cut.
    cut: []const u8,
};

/// A text of a program or a host, to be written into a line: see `shown.zig`.
fn S(text: []const u8) shown.Shown {
    return .{ .text = text };
}

/// " cut=true" for a text that was cut, and nothing else.
fn cutMark(cut: bool) []const u8 {
    return if (cut) " cut=true" else "";
}

/// One fact as text, in `buf`, with every text written so that it cannot change the line. A
/// piece of a tool call's input has no text of its own: null.
pub fn asText(buf: []u8, f: Fact) ?[]const u8 {
    const p = std.fmt.bufPrint;
    const text = switch (f) {
        .model_asked => |v| p(buf, "model_asked={f}", .{S(v)}),
        .stream => |v| p(buf, "stream={}", .{v}),
        .effort => |v| p(buf, "effort={f}", .{S(v)}),
        .thinking => |v| p(buf, "thinking={f}", .{S(v)}),
        .thinking_budget => |v| p(buf, "thinking_budget={d}", .{v}),
        .speed => |v| p(buf, "speed={f}", .{S(v)}),
        .max_output => |v| p(buf, "max_output={d}", .{v}),
        .tools => |v| p(buf, "tools={d}", .{v}),
        .tool_declared => |v| p(buf, "tool_declared index={d} runs={t} kind={f} name={f}{s}", .{ v.index, v.runs, S(v.kind), S(v.name), cutMark(v.cut) }),
        .model_answered => |v| p(buf, "model_answered={f}", .{S(v)}),
        .tier_answered => |v| p(buf, "tier_answered={f}", .{S(v)}),
        .reply_id => |v| p(buf, "reply_id={f}", .{S(v)}),
        .previous_reply => |v| p(buf, "previous_reply={f}", .{S(v)}),
        .conversation => |v| p(buf, "conversation={f}", .{S(v)}),
        .stop => |v| p(buf, "stop={f}", .{S(v)}),
        .tokens => |v| p(buf, "tokens.{t}={d}", .{ v.kind, v.n }),
        .tool_call => |v| p(buf, "tool_call index={d} runs={t} kind={f} id={f} name={f}{s}", .{ v.index, v.runs, S(v.kind), S(v.id), S(v.name), cutMark(v.cut) }),
        .tool_input, .tool_call_end => return null,
        .reasoning_bytes => |v| p(buf, "reasoning_bytes={d}", .{v}),
        .failure => |v| p(buf, "failure={f}", .{S(v)}),
        .twice => |v| p(buf, "twice={f}", .{S(v)}),
        .cut => |v| p(buf, "cut={f}", .{S(v)}),
    };
    return text catch |err| switch (err) {
        error.NoSpaceLeft => "(a fact too long to write)",
    };
}

/// One line of the program's account as text, in `buf`, written as `asText` writes a fact.
pub fn accountText(buf: []u8, a: Account) []const u8 {
    const p = std.fmt.bufPrint;
    const text = switch (a) {
        .messages => |v| p(buf, "messages={d}", .{v}),
        .tool_result => |v| p(buf, "tool_result id={f} bytes={d}{s}", .{ S(v.id), v.bytes, cutMark(v.cut) }),
        .previous_reply => |v| p(buf, "previous_reply={f}", .{S(v)}),
        .conversation => |v| p(buf, "conversation={f}", .{S(v)}),
        .client_tag => |v| p(buf, "client_tag={f}", .{S(v)}),
        .cut => |v| p(buf, "cut={f}", .{S(v)}),
    };
    return text catch |err| switch (err) {
        error.NoSpaceLeft => "(an account too long to write)",
    };
}

/// A short text kept whole: a model's name, an id. What does not fit is cut, and `cut` says so.
pub fn Text(comptime max: usize) type {
    return struct {
        buf: [max]u8 = undefined,
        len: usize = 0,
        cut: bool = false,
        set: bool = false,

        pub fn add(t: *@This(), bytes: []const u8) void {
            t.set = true;
            const n = @min(bytes.len, max - t.len);
            @memcpy(t.buf[t.len..][0..n], bytes[0..n]);
            t.len += n;
            if (n < bytes.len) t.cut = true;
        }

        pub fn slice(t: *const @This()) []const u8 {
            return t.buf[0..t.len];
        }

        pub fn clear(t: *@This()) void {
            t.len = 0;
            t.cut = false;
            t.set = false;
        }

        pub fn eql(t: *const @This(), other: []const u8) bool {
            return !t.cut and std.mem.eql(u8, t.slice(), other);
        }
    };
}

/// Adds a piece of a string to `text`, and returns the whole text once its last piece came. The
/// caller clears `text` after use.
pub fn whole(text: anytype, piece: json.Piece) ?[]const u8 {
    text.add(piece.bytes);
    return if (piece.last) text.slice() else null;
}
