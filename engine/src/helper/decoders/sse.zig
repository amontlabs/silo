//! Reads a stream of server-sent events as it arrives, and hands on the data of each event.
//!
//! All four formats stream this way: a `data:` line holds one JSON document, and an empty line
//! ends the event. A line of any length passes through without being held: only a field's name,
//! a few bytes, is kept. Lines end in LF, CR or CRLF, a line starting with `:` is a comment, and
//! the data of several `data:` lines of one event is joined by a line feed, as the format says.

const std = @import("std");

const name_max = 8;

pub const Reader = struct {
    state: State = .bom,
    bom_seen: u2 = 0,
    name: [name_max]u8 = undefined,
    name_len: u8 = 0,
    name_long: bool = false,
    /// Whether the line being read is a `data` line, and whether the event has data yet.
    is_data: bool = false,
    has_data: bool = false,

    const State = enum {
        /// At the stream's start, where a byte order mark may stand.
        bom,
        /// At a line's start.
        line_start,
        /// In a field's name.
        name,
        /// After the colon: one space is not part of the value.
        after_colon,
        /// In a field's value.
        value,
        /// After a CR: a LF that follows belongs to the same line end.
        after_cr,
        /// In a comment.
        comment,
    };

    const bom = [3]u8{ 0xEF, 0xBB, 0xBF };

    /// Takes the next bytes of the stream. Calls `sink.data(bytes)` for each piece of an event's
    /// data and `sink.dispatch()` when an event that had data ends.
    pub fn feed(r: *Reader, bytes: []const u8, sink: anytype) void {
        var i: usize = 0;
        while (i < bytes.len) {
            const c = bytes[i];
            switch (r.state) {
                .bom => {
                    if (c == bom[r.bom_seen]) {
                        r.bom_seen += 1;
                        i += 1;
                        if (r.bom_seen == 3) r.state = .line_start;
                    } else {
                        // Not a mark: what was taken for one starts a field's name.
                        r.state = .line_start;
                        if (r.bom_seen > 0) {
                            for (bom[0..r.bom_seen]) |b| r.nameByte(b);
                            r.bom_seen = 0;
                            r.state = .name;
                        }
                    }
                },
                .after_cr => {
                    if (c == '\n') i += 1;
                    r.state = .line_start;
                },
                .line_start => {
                    switch (c) {
                        '\r', '\n' => {
                            i += 1;
                            // An empty line ends the event.
                            if (r.has_data) sink.dispatch();
                            r.has_data = false;
                            r.state = if (c == '\r') .after_cr else .line_start;
                        },
                        ':' => {
                            i += 1;
                            r.state = .comment;
                        },
                        else => {
                            r.name_len = 0;
                            r.name_long = false;
                            r.state = .name;
                        },
                    }
                },
                .name => {
                    i += 1;
                    switch (c) {
                        ':' => {
                            r.startValue(sink);
                            r.state = .after_colon;
                        },
                        '\r', '\n' => {
                            // A line with a name and no colon is a field with an empty value.
                            r.startValue(sink);
                            r.endLine(c);
                        },
                        else => r.nameByte(c),
                    }
                },
                .after_colon => {
                    r.state = .value;
                    if (c == ' ') i += 1;
                },
                .value => {
                    var j = i;
                    while (j < bytes.len and bytes[j] != '\r' and bytes[j] != '\n') j += 1;
                    if (r.is_data and j > i) sink.data(bytes[i..j]);
                    i = j;
                    if (j < bytes.len) {
                        i += 1;
                        r.endLine(bytes[j]);
                    }
                },
                .comment => {
                    var j = i;
                    while (j < bytes.len and bytes[j] != '\r' and bytes[j] != '\n') j += 1;
                    i = j;
                    if (j < bytes.len) {
                        i += 1;
                        r.state = if (bytes[j] == '\r') .after_cr else .line_start;
                    }
                },
            }
        }
    }

    fn nameByte(r: *Reader, c: u8) void {
        if (r.name_len == name_max) {
            r.name_long = true;
        } else {
            r.name[r.name_len] = c;
            r.name_len += 1;
        }
    }

    fn startValue(r: *Reader, sink: anytype) void {
        r.is_data = !r.name_long and std.mem.eql(u8, r.name[0..r.name_len], "data");
        if (r.is_data) {
            // A second data line of the same event continues the first on a new line.
            if (r.has_data) sink.data("\n");
            r.has_data = true;
        }
    }

    fn endLine(r: *Reader, c: u8) void {
        r.is_data = false;
        r.state = if (c == '\r') .after_cr else .line_start;
    }
};

const testing = std.testing;

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,

    pub fn data(c: *Collect, bytes: []const u8) void {
        c.out.appendSlice(testing.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
    pub fn dispatch(c: *Collect) void {
        c.out.append(testing.allocator, '|') catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
};

fn events(stream: []const u8, rnd: ?std.Random, out: *std.ArrayList(u8)) !void {
    var c: Collect = .{};
    defer c.out.deinit(testing.allocator);
    var r: Reader = .{};
    var at: usize = 0;
    while (at < stream.len) {
        const n = if (rnd) |x| @min(stream.len - at, 1 + x.uintLessThan(usize, 5)) else stream.len - at;
        r.feed(stream[at..][0..n], &c);
        at += n;
    }
    try testing.expect(!c.failed);
    out.clearRetainingCapacity();
    try out.appendSlice(testing.allocator, c.out.items);
}

test "events in every line ending, whole and in pieces" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "event: message_start\ndata: {\"a\":1}\n\ndata: {\"b\":2}\n\n", "{\"a\":1}|{\"b\":2}|" },
        .{ "data: one\r\n\r\ndata: two\r\n\r\n", "one|two|" },
        .{ "data: one\r\rdata: two\r\r", "one|two|" },
        .{ "\xEF\xBB\xBFdata: after a mark\n\n", "after a mark|" },
        .{ ": a comment\ndata:no space\n\n", "no space|" },
        .{ "data: first\ndata: second\n\n", "first\nsecond|" },
        .{ "data\n\n", "|" },
        .{ "id: 7\nretry: 100\nevent: ping\n\n", "" },
        .{ "data: [DONE]\n\n", "[DONE]|" },
        .{ "datax: not data\n\ndata:  two spaces\n\n", " two spaces|" },
        .{ "data: unfinished", "unfinished" },
        .{ "a-very-long-field-name-that-is-not-data: x\n\n", "" },
        // A mark cut short is a field's name, not a mark, and a mark later in the stream is no mark.
        .{ "\xEF\xBBdata: x\n\n", "" },
        .{ "data: a\n\n\xEF\xBB\xBFdata: b\n\n", "a|" },
    };
    var prng = std.Random.DefaultPrng.init(71);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (cases) |case| {
        try events(case[0], null, &out);
        try testing.expectEqualStrings(case[1], out.items);
        for (0..50) |_| {
            try events(case[0], prng.random(), &out);
            try testing.expectEqualStrings(case[1], out.items);
        }
    }
}
