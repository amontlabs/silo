//! Swaps a secret's placeholder for its real value in a request's head (`secret-placeholder`,
//! `secret-and-prompt-cache`).
//!
//! The swap happens only for the computer the placeholder belongs to, only towards a host
//! allowed for the secret, and only in a place the secret declares: a named header, a scheme in
//! `Authorization`, the password of Basic authentication, a query parameter, a cookie, or a path
//! segment. A placeholder anywhere else in the head is left as it is and noted, with where it was
//! and why it was not swapped. The body is never read here and never changed, so its length
//! stays the one the program wrote.
//!
//! What changes is a list of edits, each one span of the head and the bytes that replace it.
//! Every byte outside the edits leaves as it came.

const std = @import("std");
const http1 = @import("http1.zig");

pub const Place = union(enum) {
    /// A named header: the placeholder is swapped wherever it stands in the header's value.
    header: []const u8,
    /// `Authorization: <scheme> <placeholder>`.
    authorization: []const u8,
    /// The password of `Authorization: Basic`, inside its base64.
    basic_password,
    /// The value of a query parameter.
    query: []const u8,
    /// The value of a cookie.
    cookie: []const u8,
    /// A segment of the path that holds the placeholder.
    path_segment,
};

pub const Secret = struct {
    name: []const u8,
    /// The computer the placeholder was given to.
    computer: []const u8,
    placeholder: []const u8,
    /// The real value. Empty for another computer's secret: its helper holds the value, not this
    /// one, which knows the placeholder only to note it.
    value: []const u8,
    hosts: []const []const u8,
    places: []const Place,
};

pub const Context = struct {
    computer: []const u8,
    /// The host of the connection, from the TLS handshake.
    host: []const u8,
};

pub const Where = enum { path, query, header };

pub const Why = enum {
    /// It stands where the secret does not declare a place.
    not_a_declared_place,
    /// The connection's host is not one allowed for the secret.
    host_not_allowed,
    /// The placeholder belongs to another computer.
    other_computer,
};

pub const Swapped = struct {
    secret: u32,
    place: Place,
};

pub const Seen = struct {
    secret: u32,
    where: Where,
    /// The header's name, when `where` is `header`.
    header: ?http1.Span,
    why: Why,
};

pub const Edit = struct {
    /// The span of the head that is replaced.
    start: u32,
    end: u32,
    with: []const u8,
    secret: u32,
    place: Place,
};

pub const edits_max = 32;
pub const seen_max = 32;

pub const Result = struct {
    edits: [edits_max]Edit = undefined,
    n_edits: usize = 0,
    seen: [seen_max]Seen = undefined,
    n_seen: usize = 0,
    /// Placeholders seen past `seen_max`, counted and not listed.
    seen_more: u32 = 0,
    /// The head to send, in the caller's `out`.
    head: []const u8 = &.{},

    pub fn swaps(r: *const Result) []const Edit {
        return r.edits[0..r.n_edits];
    }
    pub fn notes(r: *const Result) []const Seen {
        return r.seen[0..r.n_seen];
    }
};

pub const Error = error{
    /// More swaps in one head than `edits_max`.
    TooManySwaps,
    /// `out` or `scratch` is too small for the head with its values.
    NoSpace,
};

pub const ConfigError = error{
    EmptyPlaceholder,
    /// Two placeholders are equal, or one holds another: a request could not say which is meant.
    PlaceholdersOverlap,
    /// A placeholder holds a value, or a value a placeholder.
    PlaceholderHoldsValue,
    /// A value with a byte no header can carry, such as a line break.
    ValueNotSendable,
    /// A value for a cookie with a byte a cookie cannot carry.
    ValueNotACookie,
};

/// Checks the secrets of one helper before any request is read.
pub fn validate(secrets: []const Secret) ConfigError!void {
    for (secrets, 0..) |a, i| {
        if (a.placeholder.len == 0) return error.EmptyPlaceholder;
        for (secrets[i + 1 ..]) |b| {
            if (std.mem.find(u8, a.placeholder, b.placeholder) != null or std.mem.find(u8, b.placeholder, a.placeholder) != null) return error.PlaceholdersOverlap;
        }
        for (secrets) |b| {
            if (b.value.len == 0) continue;
            if (std.mem.find(u8, a.placeholder, b.value) != null or std.mem.find(u8, b.value, a.placeholder) != null) return error.PlaceholderHoldsValue;
        }
        for (a.value) |c| {
            switch (c) {
                '\t', ' '...0x7e, 0x80...0xff => {},
                else => return error.ValueNotSendable,
            }
        }
        for (a.places) |place| {
            const is_cookie = switch (place) {
                .cookie => true,
                else => false,
            };
            if (is_cookie) {
                for (a.value) |c| {
                    switch (c) {
                        0x21, 0x23...0x2b, 0x2d...0x3a, 0x3c...0x5b, 0x5d...0x7e => {},
                        else => return error.ValueNotACookie,
                    }
                }
            }
        }
    }
}

fn hostAllowed(hosts: []const []const u8, host: []const u8) bool {
    for (hosts) |h| {
        if (http1.eqlIgnoreCase(h, host)) return true;
    }
    return false;
}

/// Writes into scratch and hands back what it wrote.
const Scratch = struct {
    buf: []u8,
    used: usize = 0,

    fn take(s: *Scratch, n: usize) Error![]u8 {
        if (n > s.buf.len - s.used) return error.NoSpace;
        const out = s.buf[s.used..][0..n];
        s.used += n;
        return out;
    }

    /// `value` with every byte that is not a letter, a digit, `-`, `.`, `_` or `~` written `%XX`.
    fn percent(s: *Scratch, value: []const u8) Error![]const u8 {
        var n: usize = 0;
        for (value) |c| n += if (isUnreserved(c)) 1 else 3;
        const out = try s.take(n);
        var i: usize = 0;
        for (value) |c| {
            if (isUnreserved(c)) {
                out[i] = c;
                i += 1;
            } else {
                const hex = "0123456789ABCDEF";
                out[i] = '%';
                out[i + 1] = hex[c >> 4];
                out[i + 2] = hex[c & 15];
                i += 3;
            }
        }
        return out;
    }
};

/// How much of a secret's value the computer already holds: the prefix the configuration names
/// (`known_prefix`), and at least what its placeholder, shaped like the value, shares with it.
/// A search for runs of the value leaves it out: a host that sends back what it is sent would
/// otherwise answer, 12 bytes at a time, whether a guess that starts with it is in the value.
pub fn knownPrefix(secret: Secret, configured: usize) usize {
    var shared: usize = 0;
    const n = @min(secret.placeholder.len, secret.value.len);
    while (shared < n and secret.placeholder[shared] == secret.value[shared]) shared += 1;
    return @min(@max(configured, shared), secret.value.len);
}

test "a placeholder shaped like its value gives away its public prefix, and no more" {
    const s: Secret = .{ .name = "a", .computer = "c1", .placeholder = "sk-ant-" ++ "api03-PLACEHOLDERxxxxxxxxxxxxxxxxxxxxxxxx", .value = "sk-ant-" ++ "api03-R3alV4lueR3alV4lueR3alV4lueR3alV4l", .hosts = &.{}, .places = &.{} };
    try std.testing.expectEqual(@as(usize, 13), knownPrefix(s, 0));
    try std.testing.expectEqual(@as(usize, 20), knownPrefix(s, 20));
    const opaque_ph: Secret = .{ .name = "b", .computer = "c1", .placeholder = "silo-secret-7", .value = "ghp" ++ "_0a1B2c3D4e5F6g7H8i9J0k", .hosts = &.{}, .places = &.{} };
    try std.testing.expectEqual(@as(usize, 0), knownPrefix(opaque_ph, 0));
}

fn isUnreserved(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

fn addEdit(result: *Result, edit: Edit) Error!void {
    // A span already taken by another edit is left to it.
    for (result.edits[0..result.n_edits]) |e| {
        if (edit.start < e.end and e.start < edit.end) return;
    }
    if (result.n_edits == edits_max) return error.TooManySwaps;
    result.edits[result.n_edits] = edit;
    result.n_edits += 1;
}

/// Finds the swaps of one head and writes the head to send into `out`. `scratch` holds the
/// values written in another form (percent-encoded, or inside base64), and must be wiped by the
/// caller once the head is sent.
pub fn swap(head: []const u8, request: *const http1.Request, ctx: Context, secrets: []const Secret, out: []u8, scratch_buf: []u8) Error!Result {
    var result: Result = .{};
    var scratch: Scratch = .{ .buf = scratch_buf };

    for (secrets, 0..) |secret, index| {
        const si: u32 = @intCast(index);
        if (secret.value.len == 0) continue;
        if (!std.mem.eql(u8, secret.computer, ctx.computer)) continue;
        if (!hostAllowed(secret.hosts, ctx.host)) continue;
        const ph = secret.placeholder;
        for (secret.places) |place| {
            switch (place) {
                .header => |name| {
                    for (request.headers()) |h| {
                        if (!http1.eqlIgnoreCase(h.name.of(head), name)) continue;
                        var from: usize = h.value.start;
                        while (std.mem.findPos(u8, head[0..h.value.end], from, ph)) |at| {
                            try addEdit(&result, .{ .start = @intCast(at), .end = @intCast(at + ph.len), .with = secret.value, .secret = si, .place = place });
                            from = at + ph.len;
                        }
                    }
                },
                .authorization => |scheme| {
                    for (request.headers()) |h| {
                        if (!http1.eqlIgnoreCase(h.name.of(head), "authorization")) continue;
                        const v = h.value.of(head);
                        const sp = std.mem.findScalar(u8, v, ' ') orelse continue;
                        if (!http1.eqlIgnoreCase(v[0..sp], scheme)) continue;
                        var cs = sp;
                        while (cs < v.len and v[cs] == ' ') cs += 1;
                        if (!std.mem.eql(u8, v[cs..], ph)) continue;
                        try addEdit(&result, .{ .start = @intCast(h.value.start + cs), .end = h.value.end, .with = secret.value, .secret = si, .place = place });
                    }
                },
                .basic_password => {
                    for (request.headers()) |h| {
                        if (!http1.eqlIgnoreCase(h.name.of(head), "authorization")) continue;
                        const v = h.value.of(head);
                        const sp = std.mem.findScalar(u8, v, ' ') orelse continue;
                        if (!http1.eqlIgnoreCase(v[0..sp], "basic")) continue;
                        var cs = sp;
                        while (cs < v.len and v[cs] == ' ') cs += 1;
                        const b64 = v[cs..];
                        const dec = std.base64.standard.Decoder;
                        const plain_len = dec.calcSizeForSlice(b64) catch continue;
                        const mark = scratch.used;
                        const plain = try scratch.take(plain_len);
                        dec.decode(plain, b64) catch {
                            scratch.used = mark;
                            continue;
                        };
                        const colon = std.mem.findScalar(u8, plain, ':') orelse {
                            scratch.used = mark;
                            continue;
                        };
                        if (!std.mem.eql(u8, plain[colon + 1 ..], ph)) {
                            scratch.used = mark;
                            continue;
                        }
                        // user ":" value, in base64 again.
                        const joined = try scratch.take(colon + 1 + secret.value.len);
                        @memcpy(joined[0 .. colon + 1], plain[0 .. colon + 1]);
                        @memcpy(joined[colon + 1 ..], secret.value);
                        const enc = std.base64.standard.Encoder;
                        const encoded = try scratch.take(enc.calcSize(joined.len));
                        _ = enc.encode(encoded, joined);
                        try addEdit(&result, .{ .start = @intCast(h.value.start + cs), .end = h.value.end, .with = encoded, .secret = si, .place = place });
                    }
                },
                .query => |name| {
                    const q = request.query orelse continue;
                    var at: usize = q.start;
                    while (at <= q.end) {
                        const amp = std.mem.findScalarPos(u8, head[0..q.end], at, '&') orelse q.end;
                        const pair = head[at..amp];
                        if (std.mem.findScalar(u8, pair, '=')) |eq| {
                            if (std.mem.eql(u8, pair[0..eq], name) and std.mem.eql(u8, pair[eq + 1 ..], ph)) {
                                try addEdit(&result, .{ .start = @intCast(at + eq + 1), .end = @intCast(amp), .with = try scratch.percent(secret.value), .secret = si, .place = place });
                            }
                        }
                        at = amp + 1;
                    }
                },
                .cookie => |name| {
                    for (request.headers()) |h| {
                        if (!http1.eqlIgnoreCase(h.name.of(head), "cookie")) continue;
                        var at: usize = h.value.start;
                        while (at < h.value.end) {
                            const semi = std.mem.findScalarPos(u8, head[0..h.value.end], at, ';') orelse h.value.end;
                            var ps = at;
                            while (ps < semi and head[ps] == ' ') ps += 1;
                            const pair = head[ps..semi];
                            if (std.mem.findScalar(u8, pair, '=')) |eq| {
                                if (std.mem.eql(u8, pair[0..eq], name) and std.mem.eql(u8, pair[eq + 1 ..], ph)) {
                                    try addEdit(&result, .{ .start = @intCast(ps + eq + 1), .end = @intCast(semi), .with = secret.value, .secret = si, .place = place });
                                }
                            }
                            at = semi + 1;
                        }
                    }
                },
                .path_segment => {
                    var from: usize = request.path.start;
                    while (std.mem.findPos(u8, head[0..request.path.end], from, ph)) |at| {
                        try addEdit(&result, .{ .start = @intCast(at), .end = @intCast(at + ph.len), .with = try scratch.percent(secret.value), .secret = si, .place = place });
                        from = at + ph.len;
                    }
                },
            }
        }
    }

    std.mem.sort(Edit, result.edits[0..result.n_edits], {}, struct {
        fn lessThan(_: void, a: Edit, b: Edit) bool {
            return a.start < b.start;
        }
    }.lessThan);

    // Every placeholder that stays in the head is noted.
    for (secrets, 0..) |secret, index| {
        var from: usize = 0;
        while (std.mem.findPos(u8, head, from, secret.placeholder)) |at| {
            from = at + secret.placeholder.len;
            const swapped = for (result.edits[0..result.n_edits]) |e| {
                if (at >= e.start and at < e.end) break true;
            } else false;
            if (swapped) continue;
            const why: Why = if (!std.mem.eql(u8, secret.computer, ctx.computer))
                .other_computer
            else if (!hostAllowed(secret.hosts, ctx.host))
                .host_not_allowed
            else
                .not_a_declared_place;
            var seen: Seen = .{ .secret = @intCast(index), .where = .header, .header = null, .why = why };
            if (at >= request.path.start and at < request.path.end) {
                seen.where = .path;
            } else if (at < request.target.end) {
                seen.where = .query;
            } else {
                for (request.headers()) |h| {
                    if (at >= h.value.start and at < h.value.end) seen.header = h.name;
                }
            }
            if (result.n_seen == seen_max) {
                result.seen_more += 1;
            } else {
                result.seen[result.n_seen] = seen;
                result.n_seen += 1;
            }
        }
    }

    // The head, with each edit's span replaced.
    var o: usize = 0;
    var at: usize = 0;
    for (result.edits[0..result.n_edits]) |e| {
        const keep = head[at..e.start];
        if (keep.len + e.with.len > out.len - o) return error.NoSpace;
        @memcpy(out[o..][0..keep.len], keep);
        o += keep.len;
        @memcpy(out[o..][0..e.with.len], e.with);
        o += e.with.len;
        at = e.end;
    }
    const rest = head[at..];
    if (rest.len > out.len - o) return error.NoSpace;
    @memcpy(out[o..][0..rest.len], rest);
    o += rest.len;
    result.head = out[0..o];
    return result;
}

const testing = std.testing;

const anthropic_hosts = [_][]const u8{"api.anthropic.com"};
const github_hosts = [_][]const u8{ "api.github.com", "github.com" };

const test_secrets = [_]Secret{
    .{ .name = "anthropic", .computer = "c1", .placeholder = "sk-ant-" ++ "api03-PLACEHOLDERc1aaaaaaaaaaaaaaaa", .value = "sk-ant-" ++ "api03-REALVALUEREALVALUEREALVALUE00", .hosts = &anthropic_hosts, .places = &.{.{ .header = "x-api-key" }} },
    .{ .name = "github", .computer = "c1", .placeholder = "ghp" ++ "_PLACEHOLDERc1bbbbbbbbbbbbbbbbbbbbbbbb", .value = "ghp" ++ "_REAL0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P", .hosts = &github_hosts, .places = &.{ .{ .authorization = "Bearer" }, .{ .authorization = "token" }, .basic_password } },
    .{ .name = "maps", .computer = "c1", .placeholder = "maps-PLACEHOLDER-c1-cccccccc", .value = "AIza/real+key=with&specials", .hosts = &.{"maps.example.com"}, .places = &.{ .{ .query = "key" }, .path_segment } },
    .{ .name = "session", .computer = "c1", .placeholder = "sess-PLACEHOLDER-c1-dddddddd", .value = "s3ss10n-r3al-valu3", .hosts = &.{"app.example.com"}, .places = &.{.{ .cookie = "sid" }} },
    .{ .name = "anthropic", .computer = "c2", .placeholder = "sk-ant-" ++ "api03-PLACEHOLDERc2eeeeeeeeeeeeeeee", .value = "", .hosts = &anthropic_hosts, .places = &.{.{ .header = "x-api-key" }} },
};

fn run(head: []const u8, host: []const u8, out: []u8, scratch: []u8) !Result {
    var req: http1.Request = undefined;
    try req.parse(head, host, 443);
    return swap(head, &req, .{ .computer = "c1", .host = host }, &test_secrets, out, scratch);
}

test "a named header: the value goes in, every other byte stays" {
    try validate(&test_secrets);
    var out: [1024]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    const head = "POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nX-Api-Key: " ++ test_secrets[0].placeholder ++ "\r\nanthropic-version: 2023-06-01\r\ncontent-length: 2\r\n\r\n";
    const r = try run(head, "api.anthropic.com", &out, &scratch);
    try testing.expectEqualStrings("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nX-Api-Key: " ++ test_secrets[0].value ++ "\r\nanthropic-version: 2023-06-01\r\ncontent-length: 2\r\n\r\n", r.head);
    try testing.expectEqual(@as(usize, 1), r.swaps().len);
    try testing.expectEqual(@as(usize, 0), r.notes().len);
}

test "a scheme in Authorization, and the password of Basic" {
    var out: [1024]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    const bearer = "GET /user HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: Bearer " ++ test_secrets[1].placeholder ++ "\r\n\r\n";
    var r = try run(bearer, "api.github.com", &out, &scratch);
    try testing.expectEqualStrings("GET /user HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: Bearer " ++ test_secrets[1].value ++ "\r\n\r\n", r.head);

    // git sends the token as the password of a user.
    var b64: [200]u8 = undefined;
    const creds = std.base64.standard.Encoder.encode(&b64, "x-access-token:" ++ test_secrets[1].placeholder);
    var head_buf: [400]u8 = undefined;
    const basic = try std.fmt.bufPrint(&head_buf, "GET /repo.git/info/refs HTTP/1.1\r\nHost: github.com\r\nauthorization: Basic {s}\r\nAccept: */*\r\n\r\n", .{creds});
    r = try run(basic, "github.com", &out, &scratch);
    var want_b64: [200]u8 = undefined;
    const want_creds = std.base64.standard.Encoder.encode(&want_b64, "x-access-token:" ++ test_secrets[1].value);
    var want_buf: [400]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "GET /repo.git/info/refs HTTP/1.1\r\nHost: github.com\r\nauthorization: Basic {s}\r\nAccept: */*\r\n\r\n", .{want_creds});
    try testing.expectEqualStrings(want, r.head);
    try testing.expectEqual(Place.basic_password, r.swaps()[0].place);

    // Another scheme than the ones declared is not a place.
    const other = "GET /user HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: Digest " ++ test_secrets[1].placeholder ++ "\r\n\r\n";
    r = try run(other, "api.github.com", &out, &scratch);
    try testing.expectEqualStrings(other, r.head);
    try testing.expectEqual(Why.not_a_declared_place, r.notes()[0].why);
}

test "a query parameter and a path segment take the value percent-encoded" {
    var out: [1024]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    const head = "GET /v1/" ++ test_secrets[2].placeholder ++ "/tiles?zoom=3&key=" ++ test_secrets[2].placeholder ++ "&other=" ++ test_secrets[2].placeholder ++ " HTTP/1.1\r\nHost: maps.example.com\r\n\r\n";
    const r = try run(head, "maps.example.com", &out, &scratch);
    const enc = "AIza%2Freal%2Bkey%3Dwith%26specials";
    try testing.expectEqualStrings("GET /v1/" ++ enc ++ "/tiles?zoom=3&key=" ++ enc ++ "&other=" ++ test_secrets[2].placeholder ++ " HTTP/1.1\r\nHost: maps.example.com\r\n\r\n", r.head);
    try testing.expectEqual(@as(usize, 2), r.swaps().len);
    // The parameter that is not declared keeps the placeholder, and it is noted.
    try testing.expectEqual(@as(usize, 1), r.notes().len);
    try testing.expectEqual(Where.query, r.notes()[0].where);
}

test "a cookie" {
    var out: [1024]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    const head = "GET / HTTP/1.1\r\nHost: app.example.com\r\nCookie: theme=dark; sid=" ++ test_secrets[3].placeholder ++ "; other=" ++ test_secrets[3].placeholder ++ "\r\n\r\n";
    const r = try run(head, "app.example.com", &out, &scratch);
    try testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: app.example.com\r\nCookie: theme=dark; sid=" ++ test_secrets[3].value ++ "; other=" ++ test_secrets[3].placeholder ++ "\r\n\r\n", r.head);
    try testing.expectEqual(@as(usize, 1), r.notes().len);
}

test "another host, another computer, another place: forwarded as it is and noted" {
    var out: [1024]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    // The Anthropic placeholder towards GitHub.
    const wrong_host = "GET / HTTP/1.1\r\nHost: api.github.com\r\nx-api-key: " ++ test_secrets[0].placeholder ++ "\r\n\r\n";
    var r = try run(wrong_host, "api.github.com", &out, &scratch);
    try testing.expectEqualStrings(wrong_host, r.head);
    try testing.expectEqual(@as(usize, 0), r.swaps().len);
    try testing.expectEqual(Why.host_not_allowed, r.notes()[0].why);
    try testing.expectEqualStrings("x-api-key", r.notes()[0].header.?.of(wrong_host));

    // Another computer's placeholder, in its declared place and towards its host.
    const wrong_computer = "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: " ++ test_secrets[4].placeholder ++ "\r\n\r\n";
    r = try run(wrong_computer, "api.anthropic.com", &out, &scratch);
    try testing.expectEqualStrings(wrong_computer, r.head);
    try testing.expectEqual(Why.other_computer, r.notes()[0].why);

    // The right host, in a header the secret does not declare.
    const wrong_place = "GET / HTTP/1.1\r\nHost: api.anthropic.com\r\nx-debug: " ++ test_secrets[0].placeholder ++ "\r\n\r\n";
    r = try run(wrong_place, "api.anthropic.com", &out, &scratch);
    try testing.expectEqualStrings(wrong_place, r.head);
    try testing.expectEqual(Why.not_a_declared_place, r.notes()[0].why);
}

test "secrets that could not be told apart or sent are refused" {
    const hosts = [_][]const u8{"h.example"};
    const places = [_]Place{.{ .header = "x" }};
    try testing.expectError(error.PlaceholdersOverlap, validate(&.{
        .{ .name = "a", .computer = "c1", .placeholder = "placeholder-one", .value = "v1v1v1v1v1", .hosts = &hosts, .places = &places },
        .{ .name = "b", .computer = "c1", .placeholder = "placeholder-one-longer", .value = "v2v2v2v2v2", .hosts = &hosts, .places = &places },
    }));
    try testing.expectError(error.PlaceholderHoldsValue, validate(&.{
        .{ .name = "a", .computer = "c1", .placeholder = "placeholder-with-realvalue", .value = "realvalue", .hosts = &hosts, .places = &places },
    }));
    try testing.expectError(error.ValueNotSendable, validate(&.{
        .{ .name = "a", .computer = "c1", .placeholder = "placeholder-one", .value = "line\r\nbreak: injected", .hosts = &hosts, .places = &places },
    }));
    try testing.expectError(error.ValueNotACookie, validate(&.{
        .{ .name = "a", .computer = "c1", .placeholder = "placeholder-one", .value = "has;semicolon", .hosts = &hosts, .places = &.{.{ .cookie = "sid" }} },
    }));
}
