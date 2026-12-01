//! What a format parser says of a model call (`model-calls-in-the-record`).
//!
//! A fact is one thing read from the bytes of a request or a reply: the model asked for, a token
//! count, a tool call. A parser gives no opinion and holds no price, budget or account: those
//! are for extensions (`adapters-follow-formats`). It gives each fact when it reads it, so a
//! count that the provider sends twice in one stream is given twice, and whoever keeps the
//! record takes the last.
//!
//! Text in a fact is valid during the call only.

const std = @import("std");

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
    /// The provider's word for the kind of call, such as `tool_use` or `function_call`.
    kind: []const u8,
    id: []const u8,
    name: []const u8,
};

pub const Fact = union(enum) {
    // In a request.
    model_asked: []const u8,
    stream: bool,
    effort: []const u8,
    /// The kind of thinking asked for, in the provider's word.
    thinking: []const u8,
    thinking_budget: u64,
    /// The speed or service tier asked for.
    speed: []const u8,
    max_output: u64,
    messages: u64,
    tools: u64,
    previous_reply: []const u8,
    conversation: []const u8,
    /// What the program sends to tell its sessions apart.
    client_tag: []const u8,
    /// A tool call's result, sent back: the call's id and the result's size.
    tool_result: struct { id: []const u8, bytes: u64 },

    // In a reply.
    model_answered: []const u8,
    /// The service tier the provider says it used.
    tier_answered: []const u8,
    reply_id: []const u8,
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
};

/// One fact as text, in `buf`. A piece of a tool call's input has no text of its own: null.
pub fn asText(buf: []u8, f: Fact) ?[]const u8 {
    const p = std.fmt.bufPrint;
    return switch (f) {
        .model_asked => |v| p(buf, "model_asked={s}", .{v}),
        .stream => |v| p(buf, "stream={}", .{v}),
        .effort => |v| p(buf, "effort={s}", .{v}),
        .thinking => |v| p(buf, "thinking={s}", .{v}),
        .thinking_budget => |v| p(buf, "thinking_budget={d}", .{v}),
        .speed => |v| p(buf, "speed={s}", .{v}),
        .max_output => |v| p(buf, "max_output={d}", .{v}),
        .messages => |v| p(buf, "messages={d}", .{v}),
        .tools => |v| p(buf, "tools={d}", .{v}),
        .previous_reply => |v| p(buf, "previous_reply={s}", .{v}),
        .conversation => |v| p(buf, "conversation={s}", .{v}),
        .client_tag => |v| p(buf, "client_tag={s}", .{v}),
        .tool_result => |v| p(buf, "tool_result id={s} bytes={d}", .{ v.id, v.bytes }),
        .model_answered => |v| p(buf, "model_answered={s}", .{v}),
        .tier_answered => |v| p(buf, "tier_answered={s}", .{v}),
        .reply_id => |v| p(buf, "reply_id={s}", .{v}),
        .stop => |v| p(buf, "stop={s}", .{v}),
        .tokens => |v| p(buf, "tokens.{t}={d}", .{ v.kind, v.n }),
        .tool_call => |v| p(buf, "tool_call index={d} kind={s} id={s} name={s}", .{ v.index, v.kind, v.id, v.name }),
        .tool_input, .tool_call_end => return null,
        .reasoning_bytes => |v| p(buf, "reasoning_bytes={d}", .{v}),
        .failure => |v| p(buf, "failure={s}", .{v}),
        .twice => |v| p(buf, "twice={s}", .{v}),
    } catch "(a fact too long to write)";
}

/// Writes each fact as one line of text, with each tool call's input joined and written when the
/// call ends. For tests.
pub const Lines = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    inputs: [8]std.ArrayList(u8) = @splat(.empty),

    pub fn deinit(l: *Lines) void {
        for (&l.inputs) |*i| i.deinit(l.gpa);
    }

    pub fn fact(l: *Lines, f: Fact) void {
        l.write(f) catch @panic("OOM");
    }

    fn write(l: *Lines, f: Fact) !void {
        var buf: [1024]u8 = undefined;
        switch (f) {
            .tool_input => |v| {
                if (v.index < l.inputs.len) try l.inputs[v.index].appendSlice(l.gpa, v.bytes);
            },
            .tool_call_end => |index| {
                try l.out.appendSlice(l.gpa, std.fmt.bufPrint(&buf, "tool_input index={d}", .{index}) catch unreachable);
                if (index < l.inputs.len) {
                    try l.out.append(l.gpa, ' ');
                    try l.out.appendSlice(l.gpa, l.inputs[index].items);
                    l.inputs[index].clearRetainingCapacity();
                }
                try l.out.append(l.gpa, '\n');
            },
            else => {
                try l.out.appendSlice(l.gpa, asText(&buf, f).?);
                try l.out.append(l.gpa, '\n');
            },
        }
    }
};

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
pub fn whole(text: anytype, piece: @import("json.zig").Piece) ?[]const u8 {
    text.add(piece.bytes);
    return if (piece.last) text.slice() else null;
}
