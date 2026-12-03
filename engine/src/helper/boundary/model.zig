//! The boundary's side of reading model calls (`adapters-follow-formats`,
//! `tools-the-provider-runs`, `foreign-credential-on-a-secret-host`).
//!
//! The format decoders live in `src/helper/decoders/`, not here: the boundary reaches them only
//! through `Decoders`, a table of functions the helper hands it. The boundary says which path a
//! request names, hands each side's decoded bytes to a `Reader`, and decides with what the
//! reader returns: in a limited computer, a request a decoder could not read, or one that turns
//! on a tool the provider runs, is refused before any byte of it is sent.
//!
//! With no `Decoders` handed over, no request to a model host is read, and a limited computer
//! refuses every request to a model host whose format it cannot read: it cannot tell whether
//! such a request turns on a tool the provider runs.

const std = @import("std");

/// The side of a model call.
pub const Side = enum { request, reply };

/// How a body holds its JSON documents.
pub const Framing = enum {
    /// The body is one JSON document.
    json,
    /// The body is a stream of server-sent events, each with one JSON document.
    events,
    /// Each WebSocket message is one JSON document: the boundary ends each with `endDocument`.
    messages,
};

/// The format a decoder reads a path in. `format` is the decoders' own number for it; `name`
/// is what the record says.
pub const Route = struct {
    format: u8,
    name: []const u8,
    /// The model the path names, for the formats that name it there.
    model: ?[]const u8 = null,
};

/// Why a request could not be read: each is a reason to refuse sending it.
pub const Unreadable = error{Unreadable};

/// What was read of a request that was read cleanly.
pub const RequestRead = struct {
    documents: u64,
    /// UTF-16 halves found alone, each read as U+FFFD.
    lone_halves: u32,
    /// Whether the request turns on a tool that may run past the computer's boundary: a tool the
    /// provider runs, or one whose kind the decoder does not know.
    tools_past_boundary: bool,
};

/// What was read of a reply. A reply is never refused for what could not be read of it.
pub const ReplyRead = struct {
    documents: u64,
    unread: u64,
    lone_halves: u32,
};

/// The longest line a reader hands its sink. A reader writes a short notice in place of a line
/// that would be longer, and the record holds every line whole.
pub const line_max = 2048;

/// Where a reader writes the facts it reads: one line of text each, at most `line_max` bytes of
/// valid UTF-8, written to the record.
pub const Sink = struct {
    ctx: *anyopaque,
    line: *const fn (ctx: *anyopaque, side: Side, text: []const u8) void,
};

/// One side of one model call, read as its decoded bytes arrive.
pub const Reader = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        plain: *const fn (ptr: *anyopaque, bytes: []const u8) void,
        endDocument: *const fn (ptr: *anyopaque) void,
        finishRequest: *const fn (ptr: *anyopaque) Unreadable!RequestRead,
        finishReply: *const fn (ptr: *anyopaque) ReplyRead,
        /// Frees the reader. It is not used after.
        release: *const fn (ptr: *anyopaque) void,
    };

    pub fn plain(r: Reader, bytes: []const u8) void {
        r.vtable.plain(r.ptr, bytes);
    }
    pub fn endDocument(r: Reader) void {
        r.vtable.endDocument(r.ptr);
    }
    pub fn finishRequest(r: Reader) Unreadable!RequestRead {
        return r.vtable.finishRequest(r.ptr);
    }
    pub fn finishReply(r: Reader) ReplyRead {
        return r.vtable.finishReply(r.ptr);
    }
    pub fn release(r: Reader) void {
        r.vtable.release(r.ptr);
    }
};

/// What the helper hands the boundary of its decoders.
pub const Decoders = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The format of a request, by its path without the query. Null when no decoder reads it.
        route: *const fn (ptr: *anyopaque, path: []const u8) ?Route,
        /// A reader of one side of a call. Null when none could be made: the boundary then
        /// treats the side as unread.
        open: *const fn (ptr: *anyopaque, route: Route, side: Side, framing: Framing, sink: Sink) ?Reader,
        /// The account a credential the program sent belongs to, when the decoders can read
        /// one from it, such as the account of a subscription sign-in's token: rotating tokens
        /// of one account give the same answer. Null when no account can be read.
        accountOf: *const fn (ptr: *anyopaque, host: []const u8, credential: []const u8) ?[]const u8,
    };

    pub fn route(d: Decoders, path: []const u8) ?Route {
        return d.vtable.route(d.ptr, path);
    }
    pub fn open(d: Decoders, r: Route, side: Side, framing: Framing, sink: Sink) ?Reader {
        return d.vtable.open(d.ptr, r, side, framing, sink);
    }
    pub fn accountOf(d: Decoders, host: []const u8, credential: []const u8) ?[]const u8 {
        return d.vtable.accountOf(d.ptr, host, credential);
    }
};

/// A reader that may be absent: what the relay holds for each side.
pub const MaybeReader = struct {
    reader: ?Reader = null,

    pub fn plain(m: *MaybeReader, bytes: []const u8) void {
        if (m.reader) |r| r.plain(bytes);
    }
    pub fn endDocument(m: *MaybeReader) void {
        if (m.reader) |r| r.endDocument();
    }
    /// Frees the reader, if any. Safe to call twice.
    pub fn release(m: *MaybeReader) void {
        if (m.reader) |r| r.release();
        m.reader = null;
    }
};
