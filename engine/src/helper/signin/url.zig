//! The two addresses of a sign-in link, read strictly (`sign-in-from-a-computer`).
//!
//! A computer's program asks for a link to be opened in the browser on the Mac. The link is
//! hostile input: the helper reads it before anything is bound or opened.
//!
//! - The link itself is `https`, and its host is written as a public one: a name with a dot whose
//!   last label starts with a letter and is not `local`, `localhost`, `internal`, `lan` or the
//!   like, or an address written in full that is not loopback, private, link-local,
//!   carrier-grade NAT, unique-local, multicast or reserved, and not an IPv4 address inside an
//!   IPv6 one. There is no user and password in front of the host, no byte below 0x21 or above
//!   0x7e, no backslash, no fragment (a page reads its own fragment, so it would carry bytes to
//!   the page that the ask does not show), and at most `link_len_max` bytes. This is a check of
//!   the link's syntax and of the addresses it writes. It does not resolve the name: the browser
//!   on the Mac does that on its own, so a public-looking name that the Mac's resolver or its
//!   network answers with a private address is not caught here. The ask shows the host before
//!   anything is opened, and that is where it is decided.
//! - Its `redirect_uri` parameter, percent-decoded, is `http` to `localhost`, `127.0.0.1` or
//!   `[::1]` with an explicit port of 1024 or more, a path, no user, no query and no fragment.
//!   The address tells which of the Mac's loopback addresses the listener holds (`BothFamilies`).
//! - Its `state` parameter, when it has one, is what a callback must carry to be forwarded
//!   (`Match`). A `state` that is empty is refused: it would match any callback.
//!
//! The approval shows the host and how many bytes the query holds once decoded: `Link.host()`
//! and `Link.query_len`. Nothing here allocates; every buffer has a fixed size.

const std = @import("std");

/// The longest link: what a program may ask the browser to open.
pub const link_len_max = 8192;
/// The longest decoded `redirect_uri`.
pub const redirect_len_max = 1024;
/// The longest path of the callback.
pub const path_len_max = 256;
/// The longest decoded `state`.
pub const state_len_max = 1024;
/// The longest host name (RFC 1035).
pub const host_len_max = 253;

pub const Error = error{
    Empty,
    TooLong,
    /// A byte below 0x21 or above 0x7e, or a backslash.
    BadByte,
    NotHttps,
    /// A user, or a user and a password, in front of the host.
    Userinfo,
    BadHost,
    /// A host that is the Mac itself or a network behind it, by name or by address.
    NotPublic,
    BadPort,
    Fragment,
    BadPercent,
    /// A parameter given twice: which of the two a program reads is not what a browser opens.
    DuplicateParam,
    NoRedirect,
    RedirectTooLong,
    RedirectNotHttp,
    RedirectNotLoopback,
    RedirectNoPort,
    RedirectPortLow,
    RedirectBadPath,
    StateTooLong,
    /// A `state` with nothing in it.
    InvalidState,
};

/// Which of the Mac's loopback addresses the listener holds for a redirect.
pub const Family = enum {
    /// `localhost`: `127.0.0.1` and `::1`, both or none.
    both_localhost,
    ipv4_only,
    ipv6_only,
};

/// What the ask and the listener need of a link. It owns its bytes.
pub const Link = struct {
    host_buf: [host_len_max]u8 = undefined,
    host_len: u8 = 0,
    /// Bytes of the query after percent-decoding.
    query_len: u32 = 0,
    family: Family = .both_localhost,
    port: u16 = 0,
    path_buf: [path_len_max]u8 = undefined,
    path_len: u16 = 0,
    state_buf: [state_len_max]u8 = undefined,
    /// 0 when the link has no `state`: a callback is then matched by its path alone, and the ask
    /// says so.
    state_len: u16 = 0,

    pub fn host(self: *const Link) []const u8 {
        return self.host_buf[0..self.host_len];
    }

    pub fn path(self: *const Link) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn state(self: *const Link) []const u8 {
        return self.state_buf[0..self.state_len];
    }

    pub fn hasState(self: *const Link) bool {
        return self.state_len > 0;
    }
};

/// What of a link the ask shows, and nothing the callback needs.
pub const Outer = struct {
    host_buf: [host_len_max]u8 = undefined,
    host_len: u8 = 0,
    query_len: u32 = 0,
    /// The offset of the query in the link, after its `?`; the link's length when it has none.
    query_at: u32 = 0,

    pub fn host(self: *const Outer) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

/// Reads a link whose sign-in a listener will wait for: the outer address and its redirect.
pub fn parse(text: []const u8) Error!Link {
    const outer = try checkOuter(text);
    var link: Link = .{};
    @memcpy(link.host_buf[0..outer.host_len], outer.host_buf[0..outer.host_len]);
    link.host_len = outer.host_len;
    link.query_len = outer.query_len;

    const query = text[outer.query_at..];
    var redirect_buf: [redirect_len_max]u8 = undefined;
    var redirect_len: usize = 0;
    var redirects: usize = 0;
    var states: usize = 0;
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const raw_key = if (eq) |at| pair[0..at] else pair;
        const raw_value = if (eq) |at| pair[at + 1 ..] else pair[pair.len..];
        var key_buf: [16]u8 = undefined;
        // A key longer than any this reads is another key.
        const key = decode(&key_buf, raw_key) catch |err| switch (err) {
            error.TooLong => continue,
            error.BadPercent => return error.BadPercent,
        };
        if (std.mem.eql(u8, key, "redirect_uri")) {
            redirects += 1;
            if (redirects > 1) return error.DuplicateParam;
            const value = decode(&redirect_buf, raw_value) catch |err| switch (err) {
                error.TooLong => return error.RedirectTooLong,
                error.BadPercent => return error.BadPercent,
            };
            redirect_len = value.len;
        } else if (std.mem.eql(u8, key, "state")) {
            states += 1;
            if (states > 1) return error.DuplicateParam;
            const value = decode(&link.state_buf, raw_value) catch |err| switch (err) {
                error.TooLong => return error.StateTooLong,
                error.BadPercent => return error.BadPercent,
            };
            if (value.len == 0) return error.InvalidState;
            link.state_len = @intCast(value.len);
        }
    }
    if (redirects == 0) return error.NoRedirect;
    try readRedirect(redirect_buf[0..redirect_len], &link);
    return link;
}

/// Checks a link that is to be opened in the browser, and reads what the ask shows of it.
pub fn checkOuter(text: []const u8) Error!Outer {
    if (text.len == 0) return error.Empty;
    if (text.len > link_len_max) return error.TooLong;
    for (text) |byte| {
        if (byte <= 0x20 or byte >= 0x7f or byte == '\\') return error.BadByte;
    }
    const scheme = "https://";
    if (text.len < scheme.len or !std.ascii.eqlIgnoreCase(text[0..scheme.len], scheme)) return error.NotHttps;
    const rest = text[scheme.len..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.Userinfo;
    const hostport = try splitHostPort(authority);
    var outer: Outer = .{};
    try checkPublicHost(hostport.host);
    if (hostport.host.len > host_len_max) return error.BadHost;
    @memcpy(outer.host_buf[0..hostport.host.len], hostport.host);
    outer.host_len = @intCast(hostport.host.len);
    if (hostport.port) |digits| {
        const port = try parsePort(digits);
        if (port == 0) return error.BadPort;
    }

    const after = rest[authority_end..];
    if (std.mem.indexOfScalar(u8, after, '#') != null) return error.Fragment;
    const q = std.mem.indexOfScalar(u8, after, '?');
    if (q) |at| {
        const query = after[at + 1 ..];
        outer.query_at = @intCast(scheme.len + authority_end + at + 1);
        outer.query_len = @intCast(try decodedLen(query));
    } else {
        outer.query_at = @intCast(text.len);
    }
    // The path is read too, so that a bad percent sign there fails the link and not the page.
    const path_end = q orelse after.len;
    _ = try decodedLen(after[0..path_end]);
    return outer;
}

const HostPort = struct { host: []const u8, port: ?[]const u8 };

fn splitHostPort(authority: []const u8) Error!HostPort {
    if (authority.len == 0) return error.BadHost;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.BadHost;
        const after = authority[close + 1 ..];
        if (after.len == 0) return .{ .host = authority[0 .. close + 1], .port = null };
        if (after[0] != ':') return error.BadHost;
        return .{ .host = authority[0 .. close + 1], .port = after[1..] };
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |at| {
        return .{ .host = authority[0..at], .port = authority[at + 1 ..] };
    }
    return .{ .host = authority, .port = null };
}

/// Digits only, no leading zero, 1 to 65535 or the 0 the caller refuses.
fn parsePort(digits: []const u8) Error!u16 {
    if (digits.len == 0 or digits.len > 5) return error.BadPort;
    if (digits.len > 1 and digits[0] == '0') return error.BadPort;
    var value: u32 = 0;
    for (digits) |d| {
        if (d < '0' or d > '9') return error.BadPort;
        value = value * 10 + (d - '0');
    }
    if (value > 65535) return error.BadPort;
    return @intCast(value);
}

fn checkPublicHost(host: []const u8) Error!void {
    if (host.len == 0) return error.BadHost;
    if (host[0] == '[') {
        if (host.len < 3 or host[host.len - 1] != ']') return error.BadHost;
        const groups = parseIpv6(host[1 .. host.len - 1]) orelse return error.BadHost;
        if (!ipv6IsPublic(groups)) return error.NotPublic;
        return;
    }
    // A name's last label starts with a letter, so that no browser reads the host as a number
    // (`2130706433`, `0x7f.1`, `017700000001`, `127.1`); a strict dotted quad is read as one.
    const last_dot = std.mem.lastIndexOfScalar(u8, host, '.');
    const last = if (last_dot) |at| host[at + 1 ..] else host;
    if (last.len == 0) return error.BadHost;
    if (std.ascii.isDigit(last[0])) {
        const quad = parseIpv4(host) orelse return error.BadHost;
        if (!ipv4IsPublic(quad)) return error.NotPublic;
        return;
    }
    if (last_dot == null) return error.NotPublic;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.BadHost;
        if (label[0] == '-' or label[label.len - 1] == '-') return error.BadHost;
        for (label) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.BadHost;
        }
    }
    // Names that are the Mac's or a network's own by custom, whatever the Internet says of them.
    const private_tails = [_][]const u8{ "localhost", "local", "localdomain", "internal", "lan", "home", "corp", "intranet", "arpa" };
    for (private_tails) |tail| {
        if (std.ascii.eqlIgnoreCase(last, tail)) return error.NotPublic;
    }
}

fn parseIpv4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (count == 4) return null;
        if (part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        var value: u32 = 0;
        for (part) |d| {
            if (d < '0' or d > '9') return null;
            value = value * 10 + (d - '0');
        }
        if (value > 255) return null;
        out[count] = @intCast(value);
        count += 1;
    }
    if (count != 4) return null;
    return out;
}

/// Whether an address written out is none of the Mac, a network behind it, or a range set aside.
fn ipv4IsPublic(a: [4]u8) bool {
    if (a[0] == 0 or a[0] == 10 or a[0] == 127) return false;
    if (a[0] == 100 and a[1] >= 64 and a[1] <= 127) return false;
    if (a[0] == 169 and a[1] == 254) return false;
    if (a[0] == 172 and a[1] >= 16 and a[1] <= 31) return false;
    if (a[0] == 192 and a[1] == 0 and a[2] == 0) return false;
    if (a[0] == 192 and a[1] == 0 and a[2] == 2) return false;
    if (a[0] == 192 and a[1] == 168) return false;
    if (a[0] == 198 and (a[1] == 18 or a[1] == 19)) return false;
    if (a[0] == 198 and a[1] == 51 and a[2] == 100) return false;
    if (a[0] == 203 and a[1] == 0 and a[2] == 113) return false;
    if (a[0] >= 224) return false;
    return true;
}

/// Eight 16-bit groups of an IPv6 address written in hexadecimal, with at most one `::`. An
/// address with a dotted tail or a zone is not read.
fn parseIpv6(text: []const u8) ?[8]u16 {
    if (text.len < 2 or text.len > 39) return null;
    var head: [8]u16 = undefined;
    var tail: [8]u16 = undefined;
    var head_len: usize = 0;
    var tail_len: usize = 0;
    const gap = std.mem.indexOf(u8, text, "::");
    if (gap) |at| {
        if (std.mem.indexOf(u8, text[at + 1 ..], "::") != null) return null;
        head_len = readGroups(text[0..at], &head) orelse return null;
        tail_len = readGroups(text[at + 2 ..], &tail) orelse return null;
        if (head_len + tail_len > 7) return null;
    } else {
        head_len = readGroups(text, &head) orelse return null;
        if (head_len != 8) return null;
    }
    var groups: [8]u16 = @splat(0);
    @memcpy(groups[0..head_len], head[0..head_len]);
    @memcpy(groups[8 - tail_len ..], tail[0..tail_len]);
    return groups;
}

fn readGroups(text: []const u8, out: *[8]u16) ?usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ':');
    while (parts.next()) |part| {
        if (count == 8 or part.len == 0 or part.len > 4) return null;
        var value: u16 = 0;
        for (part) |byte| {
            const digit = std.fmt.charToDigit(byte, 16) catch return null;
            value = value * 16 + digit;
        }
        out[count] = value;
        count += 1;
    }
    return count;
}

/// Global unicast (2000::/3) outside what embeds an IPv4 address or is set aside: Teredo and
/// documentation (2001::/32), 6to4 (2002::/16), the documentation prefix 3fff::/20.
fn ipv6IsPublic(g: [8]u16) bool {
    if (g[0] & 0xe000 != 0x2000) return false;
    if (g[0] == 0x2001 and g[1] == 0) return false;
    if (g[0] == 0x2001 and g[1] == 0x0db8) return false;
    if (g[0] == 0x2002) return false;
    if (g[0] == 0x3fff and g[1] & 0xf000 == 0) return false;
    return true;
}

pub const DecodeError = error{ TooLong, BadPercent };

/// The bytes of a query's name or value, `%XX` undone and `+` read as a space, as a form is.
/// Every decoded byte is one the link could have held written plain: none below 0x20 or 0x7f,
/// which a hostile `%0d%0a` or `%00` would be.
pub fn decode(dst: []u8, src: []const u8) DecodeError![]u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        var byte = src[i];
        if (byte == '%') {
            if (src.len - i < 3) return error.BadPercent;
            const hi = std.fmt.charToDigit(src[i + 1], 16) catch return error.BadPercent;
            const lo = std.fmt.charToDigit(src[i + 2], 16) catch return error.BadPercent;
            byte = hi * 16 + lo;
            i += 3;
        } else {
            if (byte == '+') byte = ' ';
            i += 1;
        }
        if (byte < 0x20 or byte == 0x7f) return error.BadPercent;
        if (n == dst.len) return error.TooLong;
        dst[n] = byte;
        n += 1;
    }
    return dst[0..n];
}

fn decodedLen(src: []const u8) Error!usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) : (n += 1) {
        if (src[i] == '%') {
            if (src.len - i < 3) return error.BadPercent;
            const hi = std.fmt.charToDigit(src[i + 1], 16) catch return error.BadPercent;
            const lo = std.fmt.charToDigit(src[i + 2], 16) catch return error.BadPercent;
            const byte = hi * 16 + lo;
            if (byte < 0x20 or byte == 0x7f) return error.BadPercent;
            i += 3;
        } else {
            i += 1;
        }
    }
    return n;
}

/// Reads the decoded `redirect_uri` into `link`.
fn readRedirect(uri: []const u8, link: *Link) Error!void {
    const scheme = "http://";
    if (uri.len < scheme.len or !std.ascii.eqlIgnoreCase(uri[0..scheme.len], scheme)) return error.RedirectNotHttp;
    const rest = uri[scheme.len..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.Userinfo;
    const hostport = splitHostPort(authority) catch return error.RedirectNotLoopback;
    if (std.ascii.eqlIgnoreCase(hostport.host, "localhost")) {
        link.family = .both_localhost;
    } else if (std.mem.eql(u8, hostport.host, "127.0.0.1")) {
        link.family = .ipv4_only;
    } else if (std.mem.eql(u8, hostport.host, "[::1]")) {
        link.family = .ipv6_only;
    } else {
        return error.RedirectNotLoopback;
    }
    const digits = hostport.port orelse return error.RedirectNoPort;
    const port = parsePort(digits) catch return error.RedirectNoPort;
    if (port < 1024) return error.RedirectPortLow;
    link.port = port;

    const after = rest[authority_end..];
    if (after.len > 0 and after[0] != '/') return error.RedirectBadPath;
    const path = if (after.len == 0) "/" else after;
    if (path.len > path_len_max) return error.RedirectBadPath;
    for (path) |byte| {
        if (!pathByteAllowed(byte)) return error.RedirectBadPath;
    }
    // A browser reads `.` and `..` away before it sends the path, and the listener compares the
    // path as it arrives: a path that holds one would never arrive as written.
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.RedirectBadPath;
    }
    @memcpy(link.path_buf[0..path.len], path);
    link.path_len = @intCast(path.len);
}

/// A byte of a path as the callback request will write it: no `%`, `?`, `#` or `\`.
fn pathByteAllowed(byte: u8) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;
    return std.mem.indexOfScalar(u8, "-._~!$&'()*+,;=:@/", byte) != null;
}

test {
    _ = @import("url_test.zig");
}
