//! Reads one model call: picks the format by the request's path, and turns the bytes of the
//! request and of the reply into facts (`adapters-follow-formats`, `model-calls-in-the-record`).
//!
//! The format follows the path, since one host serves several: `/v1/messages` is Anthropic's
//! Messages, a path ending in `/responses` OpenAI's Responses, one ending in `/chat/completions`
//! OpenAI's Chat Completions, and one ending in `:generateContent` or `:streamGenerateContent`
//! Google's. A reply is one JSON document, or a stream of events with one document each. A
//! document that is not JSON is counted as not read, and the next one is read.

const std = @import("std");
const facts = @import("facts.zig");
const json = @import("json.zig");
const sse = @import("sse.zig");
const anthropic = @import("anthropic.zig");
const responses = @import("responses.zig");
const chat = @import("chat.zig");
const gemini = @import("gemini.zig");

pub const Format = facts.Format;

pub const Route = struct {
    format: Format,
    /// The model the path names, for the format that names it there.
    model: ?[]const u8 = null,
};

/// The format of a request, by its path without the query. Null when no parser reads it.
pub fn route(path: []const u8) ?Route {
    if (std.mem.eql(u8, path, "/v1/messages")) return .{ .format = .anthropic_messages };
    if (std.mem.endsWith(u8, path, "/responses")) return .{ .format = .openai_responses };
    if (std.mem.endsWith(u8, path, "/chat/completions")) return .{ .format = .openai_chat };
    if (std.mem.endsWith(u8, path, ":generateContent") or std.mem.endsWith(u8, path, ":streamGenerateContent")) {
        return .{ .format = .gemini, .model = gemini.modelInPath(path) };
    }
    return null;
}

pub const Framing = enum {
    /// The body is one JSON document.
    json,
    /// The body is a stream of events, each with one JSON document.
    events,
    /// Each message of a WebSocket is one JSON document: the caller ends each with `endDocument`.
    messages,
};

/// Reads the body of one side of a model call, decoded, as it arrives.
pub fn Body(comptime Sink: type) type {
    return struct {
        parser: Parser,
        framing: Framing,
        events: sse.Reader = .{},
        /// The first bytes of an event's data, kept back until they are known not to be the
        /// `[DONE]` that ends OpenAI's streams.
        early: [6]u8 = undefined,
        early_len: u8 = 0,
        /// Whether the document under way is being read, or was refused.
        reading: bool = true,
        started: bool = false,
        documents: u64 = 0,
        /// Documents that were not JSON, or were nested or long past the tokenizer's limits.
        unread: u64 = 0,

        const Self = @This();

        const Parser = union(enum) {
            anthropic_request: anthropic.Request(Sink),
            anthropic_reply: anthropic.Reply(Sink),
            responses_request: responses.Request(Sink),
            responses_reply: responses.Reply(Sink),
            chat_request: chat.Request(Sink),
            chat_reply: chat.Reply(Sink),
            gemini_request: gemini.Request(Sink),
            gemini_reply: gemini.Reply(Sink),
        };

        /// Sets the reader up in place: it holds pointers to itself and must not move after.
        pub fn init(self: *Self, format: Format, side: facts.Side, framing: Framing, sink: *Sink) void {
            self.* = .{ .parser = undefined, .framing = framing };
            switch (format) {
                .anthropic_messages => if (side == .request) {
                    self.parser = .{ .anthropic_request = undefined };
                    self.parser.anthropic_request.init(sink);
                } else {
                    self.parser = .{ .anthropic_reply = undefined };
                    self.parser.anthropic_reply.init(sink);
                },
                .openai_responses => if (side == .request) {
                    self.parser = .{ .responses_request = undefined };
                    self.parser.responses_request.init(sink);
                } else {
                    self.parser = .{ .responses_reply = undefined };
                    self.parser.responses_reply.init(sink);
                },
                .openai_chat => if (side == .request) {
                    self.parser = .{ .chat_request = undefined };
                    self.parser.chat_request.init(sink);
                } else {
                    self.parser = .{ .chat_reply = undefined };
                    self.parser.chat_reply.init(sink);
                },
                .gemini => if (side == .request) {
                    self.parser = .{ .gemini_request = undefined };
                    self.parser.gemini_request.init(sink);
                } else {
                    self.parser = .{ .gemini_reply = undefined };
                    self.parser.gemini_reply.init(sink);
                },
            }
        }

        /// Takes the next bytes of the body, decoded.
        pub fn plain(self: *Self, bytes: []const u8) void {
            switch (self.framing) {
                .json, .messages => self.document(bytes),
                .events => self.events.feed(bytes, self),
            }
        }

        // What the event reader calls.

        pub fn data(self: *Self, bytes: []const u8) void {
            // Held back while the data could still be `[DONE]`.
            var rest = bytes;
            if (self.early_len < self.early.len and !self.started) {
                const n = @min(rest.len, self.early.len - self.early_len);
                @memcpy(self.early[self.early_len..][0..n], rest[0..n]);
                self.early_len += @intCast(n);
                rest = rest[n..];
                if (rest.len == 0) return;
            }
            self.flushEarly();
            self.document(rest);
        }

        fn flushEarly(self: *Self) void {
            if (self.early_len == 0) return;
            const n = self.early_len;
            self.early_len = 0;
            self.document(self.early[0..n]);
        }

        pub fn dispatch(self: *Self) void {
            if (!self.started and std.mem.eql(u8, self.early[0..self.early_len], "[DONE]")) {
                self.early_len = 0;
                return;
            }
            self.flushEarly();
            self.endDocument();
        }

        fn document(self: *Self, bytes: []const u8) void {
            if (bytes.len == 0) return;
            self.started = true;
            if (!self.reading) return;
            const result = switch (self.parser) {
                inline else => |*p| p.feed(bytes),
            };
            result catch {
                self.reading = false;
            };
        }

        /// The document under way ended.
        pub fn endDocument(self: *Self) void {
            if (!self.started) return;
            self.documents += 1;
            // `end` is called even for a document refused midway: it sets the parser up again.
            const result = switch (self.parser) {
                inline else => |*p| p.end(),
            };
            if (result) |_| {
                if (!self.reading) self.unread += 1;
            } else |_| {
                self.unread += 1;
            }
            self.reading = true;
            self.started = false;
        }

        /// The body ended.
        pub fn finish(self: *Self) void {
            switch (self.framing) {
                .json => self.endDocument(),
                // An event with no empty line after it was cut: it is not a document.
                .events => {
                    if (self.started or self.early_len > 0) {
                        self.early_len = 0;
                        self.started = true;
                        self.reading = false;
                        self.endDocument();
                    }
                },
                .messages => {},
            }
            switch (self.parser) {
                .anthropic_reply => |*p| p.finish(),
                .responses_reply => |*p| p.finish(),
                .chat_reply => |*p| p.finish(),
                .gemini_reply => |*p| p.finish(),
                else => {},
            }
        }
    };
}

const testing = std.testing;

test "the format follows the path" {
    try testing.expectEqual(Format.anthropic_messages, route("/v1/messages").?.format);
    try testing.expectEqual(Format.openai_responses, route("/v1/responses").?.format);
    try testing.expectEqual(Format.openai_responses, route("/backend-api/codex/responses").?.format);
    try testing.expectEqual(Format.openai_chat, route("/v1/chat/completions").?.format);
    const g = route("/v1beta/models/gemini-3-pro:streamGenerateContent").?;
    try testing.expectEqual(Format.gemini, g.format);
    try testing.expectEqualStrings("gemini-3-pro", g.model.?);
    try testing.expectEqual(@as(?Route, null), route("/v1/messages/count_tokens"));
    try testing.expectEqual(@as(?Route, null), route("/v1//messages"));
    try testing.expectEqual(@as(?Route, null), route("/v1/models"));
}

/// The documents of a sample stream, as the events a host sends.
fn asEvents(gpa: std.mem.Allocator, docs: []const []const u8, done: bool, out: *std.ArrayList(u8)) !void {
    out.clearRetainingCapacity();
    for (docs) |doc| {
        try out.appendSlice(gpa, "event: message\ndata: ");
        try out.appendSlice(gpa, doc);
        try out.appendSlice(gpa, "\n\n");
    }
    if (done) try out.appendSlice(gpa, "data: [DONE]\n\n");
}

test "each format's sample stream, as events in pieces of any size, gives its facts" {
    const gpa = testing.allocator;
    const cases = [_]struct { Format, []const []const u8, bool, []const u8 }{
        .{ .anthropic_messages, &anthropic.sample_stream, false, anthropic.sample_stream_facts },
        .{ .openai_responses, &responses.sample_stream, false, responses.sample_stream_facts },
        .{ .openai_chat, &chat.sample_stream, true, chat.sample_stream_facts },
        .{ .gemini, &gemini.sample_stream, false, gemini.sample_stream_facts },
    };
    var prng = std.Random.DefaultPrng.init(121);
    const rnd = prng.random();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (cases) |case| {
        try asEvents(gpa, case[1], case[2], &stream);
        for (0..60) |round| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            var lines: facts.Lines = .{ .out = &out, .gpa = gpa };
            defer lines.deinit();
            var body: Body(facts.Lines) = undefined;
            body.init(case[0], .reply, .events, &lines);
            var at: usize = 0;
            while (at < stream.items.len) {
                const n = if (round == 0) stream.items.len else @min(stream.items.len - at, 1 + rnd.uintLessThan(usize, 11));
                body.plain(stream.items[at..][0..n]);
                at += n;
            }
            body.finish();
            try testing.expectEqualStrings(case[3], out.items);
            try testing.expectEqual(@as(u64, 0), body.unread);
            try testing.expectEqual(@as(u64, case[1].len), body.documents);
        }
    }
}

test "an event that is not JSON is counted, and the events after it are read" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var lines: facts.Lines = .{ .out = &out, .gpa = gpa };
    defer lines.deinit();
    var body: Body(facts.Lines) = undefined;
    body.init(.anthropic_messages, .reply, .events, &lines);
    body.plain("data: {\"type\":\"message_start\",\"message\":{\"model\":\"m1\"}}\n\n");
    body.plain("data: {not json}\n\n");
    body.plain("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n");
    body.plain("data: {\"type\":\"cut short");
    body.finish();
    try testing.expectEqualStrings("model_answered=m1\nstop=end_turn\n", out.items);
    try testing.expectEqual(@as(u64, 4), body.documents);
    try testing.expectEqual(@as(u64, 2), body.unread);
}

test "a request and a reply read whole" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var lines: facts.Lines = .{ .out = &out, .gpa = gpa };
    defer lines.deinit();
    var body: Body(facts.Lines) = undefined;
    body.init(.openai_chat, .request, .json, &lines);
    body.plain(chat.sample_request);
    body.finish();
    try testing.expectEqualStrings(chat.sample_request_facts, out.items);
    out.clearRetainingCapacity();
    body.init(.gemini, .reply, .json, &lines);
    body.plain(gemini.sample_reply);
    body.finish();
    try testing.expectEqualStrings(gemini.sample_reply_facts, out.items);
}
