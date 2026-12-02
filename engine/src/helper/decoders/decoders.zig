//! The format decoders of model calls (`adapters-follow-formats`, `model-calls-in-the-record`,
//! `tools-the-provider-runs`): they turn the bytes of a request to a model host, and of its
//! reply, into facts and the program's account (`facts.zig`).
//!
//! The format follows the path, since one host serves several: `/v1/messages` is Anthropic's
//! Messages, a path ending in `/responses` OpenAI's Responses, one ending in `/chat/completions`
//! OpenAI's Chat Completions, and one ending in `:generateContent` or `:streamGenerateContent`
//! Google's. A body is one JSON document, a stream of server-sent events with one document each,
//! or WebSocket messages with one document each.
//!
//! The two sides end differently:
//!
//! - a request that cannot be read cleanly fails closed: `Body.request` returns a typed error,
//!   and the boundary refuses to send what it could not read rather than pass bytes it did not
//!   inspect. A request also says how many tools it turns on that may run past the computer's
//!   boundary, for a limited or closed computer to refuse before it is sent;
//! - a reply is what the provider sent: a document of it that is not JSON is counted as not
//!   read, the next one is read, and the record says how many were not.
//!
//! Nothing here allocates, and nothing held grows with what is read: every buffer has a fixed
//! size, a string of any length passes in pieces, and a JSON document nests at most
//! `json.depth_max` deep. A UTF-16 half alone is read as U+FFFD and counted, never taken whole.

const std = @import("std");
pub const json = @import("json.zig");
pub const walk = @import("walk.zig");
pub const sse = @import("sse.zig");
pub const facts = @import("facts.zig");
pub const tools = @import("tools.zig");
pub const anthropic = @import("anthropic.zig");
pub const responses = @import("responses.zig");
pub const chat = @import("chat.zig");
pub const gemini = @import("gemini.zig");
pub const unescape = @import("unescape.zig");

pub const Format = facts.Format;
pub const Side = facts.Side;
pub const Fact = facts.Fact;
pub const Account = facts.Account;

pub const Route = struct {
    format: Format,
    /// The model the path names, for the format that names it there.
    model: ?[]const u8 = null,
};

/// The format of a request, by its path without the query. Null when no decoder reads it.
///
/// A path that ends as a format's own does, whatever comes before it: a gateway puts its own
/// prefix in front (`/api/anthropic/v1/messages`). A path that only holds one of them is read by
/// no decoder (`/v1/messages/batches`, `/v1/messages/count_tokens`, `:batchGenerateContent`,
/// `/v1beta/cachedContents`, `/v1/assistants`, `/v1/threads/.../runs`): a call to a model host
/// that routes to null is a call the decoders cannot inspect, and the boundary refuses it in
/// `limited` mode rather than send what it did not read.
pub fn route(path: []const u8) ?Route {
    if (std.mem.endsWith(u8, path, "/v1/messages")) return .{ .format = .anthropic_messages };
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

/// Why a request could not be read. Each is a reason to refuse sending it.
pub const Unreadable = error{
    /// A document was not JSON.
    NotJson,
    /// A document nested deeper than `json.depth_max`.
    TooDeep,
    /// A document held a number longer than `json.number_max` bytes.
    NumberTooLong,
    /// The body ended inside a document.
    CutShort,
    /// The body held no document.
    NoDocument,
};

/// What was read of a request that was read cleanly.
pub const RequestRead = struct {
    documents: u64,
    /// UTF-16 halves found alone, each read as U+FFFD: a request no reader takes as it is
    /// written, which the record notes.
    lone_halves: u32,
    /// The tools the request turns on, by who runs them.
    tools: tools.Count,

    /// Whether the request turns on a tool that may run past the computer's boundary.
    pub fn toolsPastBoundary(r: RequestRead) bool {
        return r.tools.pastBoundary();
    }
};

/// What was read of a reply. A reply is never refused for what could not be read of it.
pub const ReplyRead = struct {
    documents: u64,
    /// Documents that were not JSON, were nested or long past the tokenizer's limits, or were cut.
    unread: u64,
    lone_halves: u32,
};

/// The first failure of a document, by kind.
const Failure = enum {
    not_json,
    too_deep,
    number_too_long,
    cut_short,

    fn of(err: json.Error) Failure {
        return switch (err) {
            error.Syntax => .not_json,
            error.TooDeep => .too_deep,
            error.NumberTooLong => .number_too_long,
        };
    }

    fn unreadable(f: Failure) Unreadable {
        return switch (f) {
            .not_json => error.NotJson,
            .too_deep => error.TooDeep,
            .number_too_long => error.NumberTooLong,
            .cut_short => error.CutShort,
        };
    }
};

/// Reads the body of one side of a model call, decoded, as it arrives. `Sink` has
/// `fact(facts.Fact)` and `account(facts.Account)`.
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
        /// Documents that were not JSON, were nested or long past the tokenizer's limits, or
        /// were cut.
        unread: u64 = 0,
        /// The first failure of a document, if any.
        failure: ?Failure = null,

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
        pub fn init(self: *Self, format: Format, side: Side, framing: Framing, sink: *Sink) void {
            self.* = .{ .parser = undefined, .framing = framing };
            switch (format) {
                .anthropic_messages => switch (side) {
                    .request => {
                        self.parser = .{ .anthropic_request = undefined };
                        self.parser.anthropic_request.init(sink);
                    },
                    .reply => {
                        self.parser = .{ .anthropic_reply = undefined };
                        self.parser.anthropic_reply.init(sink);
                    },
                },
                .openai_responses => switch (side) {
                    .request => {
                        self.parser = .{ .responses_request = undefined };
                        self.parser.responses_request.init(sink);
                    },
                    .reply => {
                        self.parser = .{ .responses_reply = undefined };
                        self.parser.responses_reply.init(sink);
                    },
                },
                .openai_chat => switch (side) {
                    .request => {
                        self.parser = .{ .chat_request = undefined };
                        self.parser.chat_request.init(sink);
                    },
                    .reply => {
                        self.parser = .{ .chat_reply = undefined };
                        self.parser.chat_reply.init(sink);
                    },
                },
                .gemini => switch (side) {
                    .request => {
                        self.parser = .{ .gemini_request = undefined };
                        self.parser.gemini_request.init(sink);
                    },
                    .reply => {
                        self.parser = .{ .gemini_reply = undefined };
                        self.parser.gemini_reply.init(sink);
                    },
                },
            }
        }

        /// UTF-16 halves found alone in what was read, each read as U+FFFD.
        pub fn loneHalves(self: *const Self) u32 {
            return switch (self.parser) {
                inline else => |*p| p.w.loneHalves(),
            };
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

        fn fail(self: *Self, f: Failure) void {
            if (self.failure == null) self.failure = f;
        }

        fn document(self: *Self, bytes: []const u8) void {
            if (bytes.len == 0) return;
            self.started = true;
            if (!self.reading) return;
            const result = switch (self.parser) {
                inline else => |*p| p.feed(bytes),
            };
            result catch |err| {
                self.reading = false;
                self.fail(Failure.of(err));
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
            } else |err| {
                self.unread += 1;
                // A document every byte of which was read, and that did not end: cut short.
                self.fail(if (self.reading) switch (err) {
                    error.Syntax => .cut_short,
                    error.TooDeep, error.NumberTooLong => Failure.of(err),
                } else Failure.of(err));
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
                        self.fail(.cut_short);
                        self.endDocument();
                    }
                },
                // A message whose end the caller never said was cut: its bytes are no message.
                .messages => {
                    if (self.started) {
                        self.reading = false;
                        self.fail(.cut_short);
                        self.endDocument();
                    }
                },
            }
            switch (self.parser) {
                .anthropic_reply => |*p| p.finish(),
                .responses_reply => |*p| p.finish(),
                .chat_reply => |*p| p.finish(),
                .gemini_reply => |*p| p.finish(),
                .anthropic_request, .responses_request, .chat_request, .gemini_request => {},
            }
        }

        /// What was read of a request, once `finish` was called, or why it could not be read.
        /// A request that could not be read is not sent (`model-calls-in-the-record`).
        pub fn request(self: *const Self) Unreadable!RequestRead {
            if (self.failure) |f| return f.unreadable();
            // A document refused with no failure noted is still refused.
            if (self.unread > 0) return error.NotJson;
            if (self.documents == 0) return error.NoDocument;
            const declared: tools.Count = switch (self.parser) {
                .anthropic_request => |*p| p.declared,
                .responses_request => |*p| p.declared,
                .chat_request => |*p| p.declared,
                .gemini_request => |*p| p.declared,
                // A reader of a reply reads no request: whatever it read is not one.
                .anthropic_reply, .responses_reply, .chat_reply, .gemini_reply => return error.NoDocument,
            };
            return .{ .documents = self.documents, .lone_halves = self.loneHalves(), .tools = declared };
        }

        /// What was read of a reply, once `finish` was called.
        pub fn reply(self: *const Self) ReplyRead {
            return .{ .documents = self.documents, .unread = self.unread, .lone_halves = self.loneHalves() };
        }
    };
}

test {
    _ = json;
    _ = walk;
    _ = sse;
    _ = facts;
    _ = tools;
    _ = anthropic;
    _ = responses;
    _ = chat;
    _ = gemini;
    _ = unescape;
    _ = @import("shown.zig");
    _ = @import("trace.zig");
    _ = @import("decoders_test.zig");
    _ = @import("fuzz_test.zig");
}
