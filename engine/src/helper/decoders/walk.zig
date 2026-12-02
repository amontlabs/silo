//! Walks a JSON document as it arrives and tells a handler where each value lies.
//!
//! A value's place is its path: the keys from the document's root down to it, with the levels
//! of arrays left out, so `{"content":[{"type":"text"}]}` gives the string `text` the path
//! `content`, `type`. A format gives its keys as an enum, and any other key is `unknown`. The
//! handler can ask which element of an array it is in, for the text of the key a value sits
//! under, and for the bytes of an object or an array as they are written, to pass on a tool
//! call's input without building it.
//!
//! Nothing is allocated, and the depth is the tokenizer's.

const std = @import("std");
const json = @import("json.zig");

pub const key_max = 48;

pub const Container = enum {
    object,
    array,

    pub fn isObject(c: Container) bool {
        return switch (c) {
            .object => true,
            .array => false,
        };
    }
};

pub const Value = union(enum) {
    begin: Container,
    end: Container,
    string: json.Piece,
    number: []const u8,
    bool: bool,
    null,

    /// Whether this is where a value that is not `null` starts: a container's beginning, a
    /// string's last piece, a number, a boolean. Told once for each value.
    pub fn carries(v: Value) bool {
        return switch (v) {
            .begin, .number, .bool => true,
            .string => |piece| piece.last,
            .end, .null => false,
        };
    }
};

/// `Key` is an enum whose first field is `unknown`, and whose other fields are named as the
/// format's keys are written. `Handler` has `value(*Walker, Value)`, `raw([]const u8)` and
/// `twice(Key)`.
pub fn Walker(comptime Key: type, comptime Handler: type) type {
    comptime {
        std.debug.assert(std.mem.eql(u8, @typeInfo(Key).@"enum".field_names[0], "unknown"));
        std.debug.assert(@typeInfo(Key).@"enum".field_names.len <= 128);
    }
    return struct {
        tok: json.Tokenizer = .{},
        /// UTF-16 halves found alone in the documents before the one under way.
        lone_halves: u32 = 0,
        handler: *Handler,
        frames: [json.depth_max]Frame = undefined,
        depth: usize = 0,
        keys: [json.depth_max + 1]Key = undefined,
        n_keys: usize = 0,
        /// The key being read, and the last key read whole.
        key_buf: [key_max]u8 = undefined,
        key_len: usize = 0,
        key_long: bool = false,
        last_key: [key_max]u8 = undefined,
        last_key_len: usize = 0,
        last_key_long: bool = false,
        cur_key: Key = .unknown,
        in_string: bool = false,
        /// The bytes being fed, for `captureRaw`.
        bytes: []const u8 = &.{},
        capture_depth: usize = 0,
        capture_from: usize = 0,

        const Self = @This();

        const Frame = struct {
            is_object: bool,
            /// Whether the container sits under a key, which its end takes off the path.
            pushed: bool,
            /// How many keys lead to the container itself.
            base: u16,
            /// For an array, how many of its elements have started.
            index: u32 = 0,
            /// The known keys already seen in this object.
            seen: u128 = 0,
        };

        pub fn init(handler: *Handler) Self {
            return .{ .handler = handler };
        }

        /// Starts again for another document. Only what a new document reads is set: the frames
        /// and the path are written before they are read.
        pub fn reset(w: *Self) void {
            w.lone_halves +|= w.tok.lone_halves;
            w.tok = .{};
            w.depth = 0;
            w.n_keys = 0;
            w.key_len = 0;
            w.key_long = false;
            w.last_key_len = 0;
            w.last_key_long = false;
            w.cur_key = .unknown;
            w.in_string = false;
            w.bytes = &.{};
            w.capture_depth = 0;
            w.capture_from = 0;
        }

        /// UTF-16 halves found alone in every document so far.
        pub fn loneHalves(w: *const Self) u32 {
            return w.lone_halves +| w.tok.lone_halves;
        }

        pub fn feed(w: *Self, bytes: []const u8) json.Error!void {
            w.bytes = bytes;
            w.capture_from = 0;
            defer w.bytes = &.{};
            w.tok.feed(bytes, w) catch |err| {
                // Of a value being taken as written, what came before the byte that broke the
                // document is still handed on: the same bytes however the document was cut.
                if (w.capture_depth != 0 and w.tok.stopped >= w.capture_from) w.handler.raw(bytes[w.capture_from..w.tok.stopped]);
                w.capture_depth = 0;
                return err;
            };
            if (w.capture_depth != 0) w.handler.raw(bytes[w.capture_from..]);
        }

        pub fn finish(w: *Self) json.Error!void {
            try w.tok.finish(w);
        }

        /// The keys that lead to the value being told.
        pub fn path(w: *const Self) []const Key {
            return w.keys[0..w.n_keys];
        }

        /// The text of the last key read, as the document writes it with its escapes resolved.
        /// Null when it was longer than `key_max`.
        pub fn keyText(w: *const Self) ?[]const u8 {
            if (w.last_key_long) return null;
            return w.last_key[0..w.last_key_len];
        }

        /// Which element is being read, of the array that `n` keys lead to. Null outside it.
        pub fn indexAt(w: *const Self, n: usize) ?u32 {
            var i = w.depth;
            while (i > 0) {
                i -= 1;
                const f = w.frames[i];
                if (!f.is_object and f.base == n and f.index > 0) return f.index - 1;
            }
            return null;
        }

        /// Called while a `begin` is told: the container's bytes, from its opening byte to its
        /// closing one, go to `handler.raw` as they come.
        pub fn captureRaw(w: *Self) void {
            if (w.capture_depth != 0) return;
            w.capture_depth = w.depth;
            w.capture_from = w.tok.at;
        }

        /// A value starts: it takes its place in the path.
        fn valueStart(w: *Self) bool {
            if (w.depth == 0) return false;
            const top = &w.frames[w.depth - 1];
            if (top.is_object) {
                w.keys[w.n_keys] = w.cur_key;
                w.n_keys += 1;
                return true;
            }
            top.index += 1;
            return false;
        }

        fn scalar(w: *Self, v: Value) void {
            const pushed = w.valueStart();
            w.handler.value(w, v);
            if (pushed) w.n_keys -= 1;
        }

        fn begin(w: *Self, c: Container) void {
            const pushed = w.valueStart();
            w.frames[w.depth] = .{ .is_object = c.isObject(), .pushed = pushed, .base = @intCast(w.n_keys) };
            w.depth += 1;
            w.handler.value(w, .{ .begin = c });
        }

        fn end(w: *Self, c: Container) void {
            if (w.capture_depth == w.depth) {
                w.handler.raw(w.bytes[w.capture_from..w.tok.at]);
                w.capture_depth = 0;
            }
            w.handler.value(w, .{ .end = c });
            w.depth -= 1;
            if (w.frames[w.depth].pushed) w.n_keys -= 1;
        }

        fn keyEnded(w: *Self) void {
            @memcpy(w.last_key[0..w.key_len], w.key_buf[0..w.key_len]);
            w.last_key_len = w.key_len;
            w.last_key_long = w.key_long;
            w.cur_key = if (w.key_long) .unknown else std.meta.stringToEnum(Key, w.key_buf[0..w.key_len]) orelse .unknown;
            w.key_len = 0;
            w.key_long = false;
            switch (w.cur_key) {
                .unknown => {},
                else => {
                    const top = &w.frames[w.depth - 1];
                    const bit = @as(u128, 1) << @intCast(@backingInt(w.cur_key));
                    if (top.seen & bit != 0) w.handler.twice(w.cur_key);
                    top.seen |= bit;
                },
            }
        }

        pub fn event(w: *Self, ev: json.Event) void {
            switch (ev) {
                .key => |p| {
                    if (p.bytes.len > key_max - w.key_len) {
                        w.key_long = true;
                    } else if (!w.key_long) {
                        @memcpy(w.key_buf[w.key_len..][0..p.bytes.len], p.bytes);
                        w.key_len += p.bytes.len;
                    }
                    if (p.last) w.keyEnded();
                },
                .string => |p| {
                    if (!w.in_string) {
                        w.in_string = true;
                        // The key, if any, stays on the path until the string's last piece.
                        _ = w.valueStart();
                    }
                    w.handler.value(w, .{ .string = p });
                    if (p.last) {
                        w.in_string = false;
                        if (w.depth > 0 and w.frames[w.depth - 1].is_object) w.n_keys -= 1;
                    }
                },
                .number => |n| w.scalar(.{ .number = n }),
                .true => w.scalar(.{ .bool = true }),
                .false => w.scalar(.{ .bool = false }),
                .null => w.scalar(.null),
                .object_begin => w.begin(.object),
                .array_begin => w.begin(.array),
                .object_end => w.end(.object),
                .array_end => w.end(.array),
            }
        }
    };
}

/// Whether `path` is exactly `want`.
pub fn is(comptime Key: type, path: []const Key, comptime want: []const Key) bool {
    return std.mem.eql(Key, path, want);
}

/// Whether `path` starts with `want`.
pub fn startsWith(comptime Key: type, path: []const Key, comptime want: []const Key) bool {
    return std.mem.startsWith(Key, path, want);
}

const testing = std.testing;

const TestKey = enum { unknown, a, b, list, input };

const TestHandler = struct {
    out: std.ArrayList(u8) = .empty,
    raw_out: std.ArrayList(u8) = .empty,
    keys: std.ArrayList(u8) = .empty,
    twices: usize = 0,
    in_string: bool = false,
    failed: bool = false,

    const W = Walker(TestKey, TestHandler);

    fn deinit(h: *TestHandler) void {
        h.out.deinit(testing.allocator);
        h.raw_out.deinit(testing.allocator);
        h.keys.deinit(testing.allocator);
    }

    pub fn value(h: *TestHandler, w: *W, v: Value) void {
        h.write(w, v) catch |err| switch (err) {
            error.OutOfMemory => h.failed = true,
        };
        switch (v) {
            .begin => if (startsWith(TestKey, w.path(), &.{ .list, .input })) {
                if (w.path().len == 2) w.captureRaw();
            },
            else => {},
        }
    }

    fn write(h: *TestHandler, w: *W, v: Value) error{OutOfMemory}!void {
        const gpa = testing.allocator;
        // A string in several pieces is written once, with its path before its first piece.
        if (!h.in_string) {
            for (w.path()) |k| {
                try h.out.appendSlice(gpa, @tagName(k));
                try h.out.append(gpa, '.');
            }
            if (w.path().len > 0) {
                try h.keys.appendSlice(gpa, w.keyText() orelse "(long)");
                try h.keys.append(gpa, ' ');
            }
        }
        switch (v) {
            .begin => |c| try h.out.appendSlice(gpa, if (c.isObject()) "{" else "["),
            .end => |c| try h.out.appendSlice(gpa, if (c.isObject()) "}" else "]"),
            .string => |p| {
                try h.out.appendSlice(gpa, p.bytes);
                h.in_string = !p.last;
                if (!p.last) return;
            },
            .number => |n| try h.out.appendSlice(gpa, n),
            .bool => |b| try h.out.appendSlice(gpa, if (b) "true" else "false"),
            .null => try h.out.appendSlice(gpa, "null"),
        }
        if (w.indexAt(1)) |i| try h.out.print(gpa, "@{d}", .{i});
        try h.out.append(gpa, ' ');
    }
    pub fn raw(h: *TestHandler, bytes: []const u8) void {
        h.raw_out.appendSlice(testing.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => h.failed = true,
        };
    }
    pub fn twice(h: *TestHandler, _: TestKey) void {
        h.twices += 1;
    }
};

test "paths leave arrays out, elements are counted, and a value's bytes are taken as written" {
    const doc = "{\"a\":1,\"list\":[{\"b\":\"x\"},{\"b\":\"y\",\"input\":{\"k\": [1, \"two\"]}}],\"other\":{\"a\":null},\"a\":2}";
    var prng = std.Random.DefaultPrng.init(8);
    const rnd = prng.random();
    for (0..200) |round| {
        var h: TestHandler = .{};
        defer h.deinit();
        var w = TestHandler.W.init(&h);
        var at: usize = 0;
        while (at < doc.len) {
            const n = if (round == 0) doc.len else @min(doc.len - at, 1 + rnd.uintLessThan(usize, 6));
            try w.feed(doc[at..][0..n]);
            at += n;
        }
        try w.finish();
        try testing.expect(!h.failed);
        try testing.expectEqualStrings("{ a.1 list.[ list.{@0 list.b.x@0 list.}@0 list.{@1 list.b.y@1 list.input.{@1 list.input.unknown.[@1 " ++
            "list.input.unknown.1@1 list.input.unknown.two@1 list.input.unknown.]@1 list.input.}@1 list.}@1 list.]@1 unknown.{ unknown.a.null unknown.} a.2 } ", h.out.items);
        try testing.expectEqualStrings("{\"k\": [1, \"two\"]}", h.raw_out.items);
        try testing.expectEqual(@as(usize, 1), h.twices);
    }
}

test "a key's text is kept as written, escapes resolved, and a key too long to keep says so" {
    var h: TestHandler = .{};
    defer h.deinit();
    var w = TestHandler.W.init(&h);
    const long: [key_max + 1]u8 = @splat('z');
    try w.feed("{\"go\\u006fgleSearch\":1,\"" ++ long ++ "\":2}");
    try w.finish();
    try testing.expectEqualStrings("googleSearch (long) ", h.keys.items);
}
