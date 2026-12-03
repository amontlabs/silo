//! The link is hostile input: what it may be, and what it may never be.

const std = @import("std");
const url = @import("url.zig");
const testing = std.testing;

const base = "https://auth.example.com/authorize?response_type=code&client_id=abc&redirect_uri=http%3A%2F%2Flocalhost%3A50946%2Fcallback&state=xyz123";

/// A link whose `redirect_uri` is `redirect` as written (not encoded again).
fn withRedirect(buf: []u8, redirect: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "https://auth.example.com/authorize?client_id=a&redirect_uri={s}&state=s1", .{redirect}) catch "";
}

fn expectRedirect(expected: url.Error, redirect: []const u8) !void {
    var buf: [2048]u8 = undefined;
    try testing.expectError(expected, url.parse(withRedirect(&buf, redirect)));
}

test "a link of a real program is read" {
    const link = try url.parse(base);
    try testing.expectEqualStrings("auth.example.com", link.host());
    try testing.expectEqual(url.Family.both_localhost, link.family);
    try testing.expectEqual(@as(u16, 50946), link.port);
    try testing.expectEqualStrings("/callback", link.path());
    try testing.expectEqualStrings("xyz123", link.state());
    try testing.expect(link.hasState());
    // The query as the browser sends it, decoded: every `%XX` is one byte.
    const at = std.mem.indexOfScalar(u8, base, '?') orelse return error.TestUnexpectedResult;
    var decoded: [512]u8 = undefined;
    try testing.expectEqual((try url.decode(&decoded, base[at + 1 ..])).len, link.query_len);
}

test "the ask learns the host and how many bytes the query holds, decoded" {
    const outer = try url.checkOuter("https://example.com:8443/p?a=%41%42&b=c");
    try testing.expectEqualStrings("example.com", outer.host());
    try testing.expectEqual(@as(u32, 8), outer.query_len);
    const none = try url.checkOuter("https://example.com/");
    try testing.expectEqual(@as(u32, 0), none.query_len);
    // A long query shows its length.
    var buf: [1200]u8 = undefined;
    @memcpy(buf[0..21], "https://example.com/?");
    @memset(buf[21..1100], 'a');
    try testing.expectEqual(@as(u32, 1079), (try url.checkOuter(buf[0..1100])).query_len);
}

test "the three loopback names of a redirect, and the family each binds" {
    var buf: [2048]u8 = undefined;
    const names = [_]struct { []const u8, url.Family }{
        .{ "http%3A%2F%2Flocalhost%3A5000%2Fcb", .both_localhost },
        .{ "http%3A%2F%2FLocalHost%3A5000%2Fcb", .both_localhost },
        .{ "HTTP%3A%2F%2Flocalhost%3A5000%2Fcb", .both_localhost },
        .{ "http%3A%2F%2F127.0.0.1%3A5000%2Fcb", .ipv4_only },
        .{ "http%3A%2F%2F%5B%3A%3A1%5D%3A5000%2Fcb", .ipv6_only },
    };
    for (names) |case| {
        const link = try url.parse(withRedirect(&buf, case[0]));
        try testing.expectEqual(case[1], link.family);
        try testing.expectEqual(@as(u16, 5000), link.port);
        try testing.expectEqualStrings("/cb", link.path());
    }
    // The redirect may also be written plain, as some programs do.
    const plain = try url.parse(withRedirect(&buf, "http://127.0.0.1:37285/callback/abc-123"));
    try testing.expectEqual(url.Family.ipv4_only, plain.family);
    try testing.expectEqualStrings("/callback/abc-123", plain.path());
    // A parameter's name may be written encoded.
    const keyed = try url.parse("https://auth.example.com/a?redirect%5Furi=http%3A%2F%2Flocalhost%3A2000%2Fx");
    try testing.expectEqual(@as(u16, 2000), keyed.port);
}

test "a redirect with no path is the root" {
    var buf: [2048]u8 = undefined;
    const link = try url.parse(withRedirect(&buf, "http%3A%2F%2Flocalhost%3A5000"));
    try testing.expectEqualStrings("/", link.path());
}

test "the ports of a redirect: 1024 to 65535 only, written plain" {
    try expectRedirect(error.RedirectPortLow, "http%3A%2F%2Flocalhost%3A1023%2Fcb");
    try expectRedirect(error.RedirectPortLow, "http%3A%2F%2Flocalhost%3A80%2Fcb");
    try expectRedirect(error.RedirectPortLow, "http%3A%2F%2Flocalhost%3A1%2Fcb");
    try expectRedirect(error.RedirectPortLow, "http%3A%2F%2Flocalhost%3A0%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%3A65536%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%3A99999999%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%3A%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%3Aabc%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%3A-5000%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%3A05000%2Fcb");
    try expectRedirect(error.RedirectNoPort, "http%3A%2F%2Flocalhost%3A5000cb");
    var buf: [2048]u8 = undefined;
    try testing.expectEqual(@as(u16, 1024), (try url.parse(withRedirect(&buf, "http%3A%2F%2Flocalhost%3A1024%2Fcb"))).port);
    try testing.expectEqual(@as(u16, 65535), (try url.parse(withRedirect(&buf, "http%3A%2F%2F127.0.0.1%3A65535%2Fcb"))).port);
}

test "a redirect that is not the Mac's loopback is refused" {
    const not_loopback = [_][]const u8{
        "http%3A%2F%2Fexample.com%3A5000%2Fcb",
        "http%3A%2F%2Flocalhost.%3A5000%2Fcb",
        "http%3A%2F%2Flocalhost.evil.com%3A5000%2Fcb",
        "http%3A%2F%2F127.0.0.2%3A5000%2Fcb",
        "http%3A%2F%2F127.1%3A5000%2Fcb",
        "http%3A%2F%2F2130706433%3A5000%2Fcb",
        "http%3A%2F%2F0.0.0.0%3A5000%2Fcb",
        "http%3A%2F%2F%5B%3A%3A%5D%3A5000%2Fcb",
        "http%3A%2F%2F%5B%3A%3Affff%3A127.0.0.1%5D%3A5000%2Fcb",
        "http%3A%2F%2F%5B0%3A0%3A0%3A0%3A0%3A0%3A0%3A1%5D%3A5000%2Fcb",
        "http%3A%2F%2F192.168.1.1%3A5000%2Fcb",
        "http%3A%2F%2F10.0.0.1%3A5000%2Fcb",
        "http%3A%2F%2F%3A5000%2Fcb",
        "http%3A%2F%2F%2Fcb",
    };
    for (not_loopback) |redirect| try expectRedirect(error.RedirectNotLoopback, redirect);
    try expectRedirect(error.RedirectNotHttp, "https%3A%2F%2Flocalhost%3A5000%2Fcb");
    try expectRedirect(error.RedirectNotHttp, "ftp%3A%2F%2Flocalhost%3A5000%2Fcb");
    try expectRedirect(error.RedirectNotHttp, "%2F%2Flocalhost%3A5000%2Fcb");
    try expectRedirect(error.RedirectNotHttp, "localhost%3A5000%2Fcb");
    try expectRedirect(error.RedirectNotHttp, "");
    // Another provider's page, as Claude Code's pasted code uses: no port of a computer waits.
    try expectRedirect(error.RedirectNotHttp, "https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback");
}

test "a redirect with a user, a fragment, a query or an odd path is refused" {
    try expectRedirect(error.Userinfo, "http%3A%2F%2Fuser%40localhost%3A5000%2Fcb");
    try expectRedirect(error.Userinfo, "http%3A%2F%2Flocalhost%3A5000%40evil.com%2Fcb");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%2Fcb%23frag");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%2Fcb%3Fx%3D1");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%3Fx%3D1");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%23x");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%2Fa%5Cb");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%2Fa%25b");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%2Fa%20b");
    try expectRedirect(error.RedirectBadPath, "http%3A%2F%2Flocalhost%3A5000%2F%C3%A9");
    // Controls, decoded, never reach a path or a host.
    try expectRedirect(error.BadPercent, "http%3A%2F%2Flocalhost%3A5000%2Fcb%0D%0AX-A%3A%20b");
    try expectRedirect(error.BadPercent, "http%3A%2F%2Flocalhost%3A5000%2Fcb%00");
    try expectRedirect(error.BadPercent, "http%3A%2F%2Flocalhost%3A5000%2Fcb%7F");
    try expectRedirect(error.BadPercent, "http%3A%2F%2Flocalhost%3A5000%2Fcb%zz");
    try expectRedirect(error.BadPercent, "http%3A%2F%2Flocalhost%3A5000%2Fcb%4");
    try expectRedirect(error.BadPercent, "http%3A%2F%2Flocalhost%3A5000%2Fcb%");
}

test "a path of 256 bytes is the longest, and a redirect of 1024 decoded bytes" {
    const head = "http://localhost:5000/";
    var redirect: [1200]u8 = undefined;
    @memcpy(redirect[0..head.len], head);
    @memset(redirect[head.len..], 'p');
    var buf: [2400]u8 = undefined;
    // `/` and 255 more.
    const link = try url.parse(withRedirect(&buf, redirect[0 .. head.len + 255]));
    try testing.expectEqual(@as(usize, 256), link.path().len);
    try expectRedirectLong(error.RedirectBadPath, redirect[0 .. head.len + 256]);
    // The whole redirect, decoded, is at most 1024.
    try expectRedirectLong(error.RedirectBadPath, redirect[0..1024]);
    try expectRedirectLong(error.RedirectTooLong, redirect[0..1025]);
}

fn expectRedirectLong(expected: url.Error, redirect: []const u8) !void {
    var buf: [2400]u8 = undefined;
    try testing.expectError(expected, url.parse(withRedirect(&buf, redirect)));
}

test "a link with no redirect, or two, or two states, is refused" {
    try testing.expectError(error.NoRedirect, url.parse("https://auth.example.com/authorize?state=s"));
    try testing.expectError(error.NoRedirect, url.parse("https://auth.example.com/authorize"));
    try testing.expectError(error.NoRedirect, url.parse("https://auth.example.com/authorize?redirect_uri_other=http%3A%2F%2Flocalhost%3A5000%2F"));
    try testing.expectError(error.DuplicateParam, url.parse("https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&redirect_uri=http%3A%2F%2Flocalhost%3A5001%2Fb"));
    try testing.expectError(error.DuplicateParam, url.parse("https://a.example.com/?redirect%5Furi=http%3A%2F%2Flocalhost%3A5000%2Fa&redirect_uri=http%3A%2F%2Flocalhost%3A5001%2Fb"));
    try testing.expectError(error.DuplicateParam, url.parse("https://a.example.com/?state=a&redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&state=b"));
}

/// Fails unless `parse` refuses the link with the error of this name.
fn expectName(name: []const u8, text: []const u8) !void {
    if (url.parse(text)) |_| return error.TestUnexpectedResult else |err| try testing.expectEqualStrings(name, @errorName(err));
}

test "dot segments in the redirect's path are refused, so no browser reads another path" {
    const bad = [_][]const u8{
        "http://localhost:5000/cb/../other",
        "http://localhost:5000/./callback",
        "http://localhost:5000/cb/.",
        "http://localhost:5000/cb/..",
        "http://localhost:5000/..",
        "http://localhost:5000/.",
        "http://localhost:5000/a/./b",
        "http://localhost:5000/a/%2e%2e/b",
        "http://localhost:5000/a/%2E/b",
        "http://localhost:5000/%2e%2E",
    };
    for (bad) |redirect| {
        var enc: [512]u8 = undefined;
        var n: usize = 0;
        // The redirect as one query value: its own `%` is encoded again.
        for (redirect) |byte| {
            if (byte == '%') {
                @memcpy(enc[n..][0..3], "%25");
                n += 3;
            } else {
                enc[n] = byte;
                n += 1;
            }
        }
        var buf: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "https://a.example.com/?redirect_uri={s}&state=s", .{enc[0..n]}) catch "";
        try expectName("RedirectBadPath", text);
    }
    // Names that only look like it.
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "/.well-known/cb", "/a.b/c", "/...", "/cb./x", "/cb/.hidden", "/a..b" }) |path| {
        const text = std.fmt.bufPrint(&buf, "https://a.example.com/?redirect_uri=http://localhost:5000{s}", .{path}) catch "";
        try testing.expectEqualStrings(path, (try url.parse(text)).path());
    }
}

test "the state: decoded, optional, bounded" {
    const form = try url.parse("https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&state=a%20b+c%2Bd");
    try testing.expectEqualStrings("a b c+d", form.state());
    const none = try url.parse("https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa");
    try testing.expect(!none.hasState());
    // An empty state would match any callback: it is refused, bare or with an `=`.
    try expectName("InvalidState", "https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&state=");
    try expectName("InvalidState", "https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&state");
    try expectName("InvalidState", "https://a.example.com/?state=&redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa");
    // The state sits before or after the redirect.
    const before = try url.parse("https://a.example.com/?state=first&redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa");
    try testing.expectEqualStrings("first", before.state());
    var buf: [1400]u8 = undefined;
    var long: [1100]u8 = undefined;
    @memset(&long, 's');
    const edge = std.fmt.bufPrint(&buf, "https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&state={s}", .{long[0..1024]}) catch "";
    try testing.expectEqual(@as(u16, 1024), (try url.parse(edge)).state_len);
    const over = std.fmt.bufPrint(&buf, "https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&state={s}", .{long[0..1025]}) catch "";
    try testing.expectError(error.StateTooLong, url.parse(over));
    try testing.expectError(error.BadPercent, url.parse("https://a.example.com/?redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fa&state=%00"));
}

test "the link is https to a public host" {
    const refused = [_]struct { url.Error, []const u8 }{
        .{ error.Empty, "" },
        .{ error.NotHttps, "http://example.com/" },
        .{ error.NotHttps, "ftp://example.com/" },
        .{ error.NotHttps, "file:///etc/passwd" },
        .{ error.NotHttps, "javascript:alert(1)" },
        .{ error.NotHttps, "data:text/html;base64,AAAA" },
        .{ error.NotHttps, "https:/example.com/" },
        .{ error.NotHttps, "https:example.com/" },
        .{ error.NotHttps, "//example.com/" },
        .{ error.NotHttps, "example.com/" },
        .{ error.NotHttps, "https" },
        // The Mac, and the networks behind it.
        .{ error.NotPublic, "https://localhost/" },
        .{ error.NotPublic, "https://LOCALHOST:8443/" },
        .{ error.NotPublic, "https://foo.localhost/" },
        .{ error.NotPublic, "https://printer.local/" },
        .{ error.NotPublic, "https://router/" },
        .{ error.NotPublic, "https://nas.lan/" },
        .{ error.NotPublic, "https://host.internal/" },
        .{ error.NotPublic, "https://127.0.0.1/" },
        .{ error.NotPublic, "https://127.255.255.254:8443/" },
        .{ error.NotPublic, "https://0.0.0.0/" },
        .{ error.NotPublic, "https://10.1.2.3/" },
        .{ error.NotPublic, "https://172.16.0.1/" },
        .{ error.NotPublic, "https://172.31.255.255/" },
        .{ error.NotPublic, "https://192.168.1.1/apply.cgi?x=1" },
        .{ error.NotPublic, "https://169.254.169.254/latest/meta-data/" },
        .{ error.NotPublic, "https://100.64.0.1/" },
        .{ error.NotPublic, "https://100.127.255.255/" },
        .{ error.NotPublic, "https://192.0.0.8/" },
        .{ error.NotPublic, "https://198.18.0.1/" },
        .{ error.NotPublic, "https://224.0.0.1/" },
        .{ error.NotPublic, "https://240.0.0.1/" },
        .{ error.NotPublic, "https://255.255.255.255/" },
        .{ error.NotPublic, "https://[::1]/" },
        .{ error.NotPublic, "https://[::]/" },
        .{ error.NotPublic, "https://[fc00::1]/" },
        .{ error.NotPublic, "https://[fd12:3456::1]/" },
        .{ error.NotPublic, "https://[fe80::1]/" },
        .{ error.NotPublic, "https://[fec0::1]/" },
        .{ error.NotPublic, "https://[ff02::1]/" },
        .{ error.NotPublic, "https://[::ffff:7f00:1]/" },
        .{ error.NotPublic, "https://[::ffff:0:0]/" },
        .{ error.NotPublic, "https://[64:ff9b::7f00:1]/" },
        .{ error.NotPublic, "https://[2002:7f00:1::]/" },
        .{ error.NotPublic, "https://[2001:db8::1]/" },
        .{ error.NotPublic, "https://[2001::1]/" },
        // The Mac's own addresses written so that a browser reads them as numbers.
        .{ error.BadHost, "https://2130706433/" },
        .{ error.BadHost, "https://0x7f.0.0.1/" },
        .{ error.BadHost, "https://0x7f000001/" },
        .{ error.BadHost, "https://017700000001/" },
        .{ error.BadHost, "https://127.1/" },
        .{ error.BadHost, "https://127.0.1/" },
        .{ error.BadHost, "https://1.2.3.4.5/" },
        .{ error.BadHost, "https://01.2.3.4/" },
        .{ error.BadHost, "https://1.2.3.256/" },
        .{ error.BadHost, "https://example.123/" },
        .{ error.BadHost, "https://[::ffff:127.0.0.1]/" },
        .{ error.BadHost, "https://[fe80::1%25en0]/" },
        .{ error.BadHost, "https://[::1/" },
        .{ error.BadHost, "https://[]/" },
        .{ error.BadHost, "https://[1::2::3]/" },
        .{ error.BadHost, "https://[2606:4700:0:0:0:0:0:0:1]/" },
        .{ error.BadHost, "https://[g::1]/" },
        .{ error.BadHost, "https://[2606::1]x/" },
        // Hosts that are not names.
        .{ error.BadHost, "https:///path" },
        .{ error.BadHost, "https://?a=b" },
        .{ error.BadHost, "https://./" },
        .{ error.BadHost, "https://example.com./" },
        .{ error.BadHost, "https://a..example.com/" },
        .{ error.BadHost, "https://-a.example.com/" },
        .{ error.BadHost, "https://a-.example.com/" },
        .{ error.BadHost, "https://a_b.example.com/" },
        .{ error.BadHost, "https://exa%6Dple.com/" },
        .{ error.BadHost, "https://example.com%2f.evil.com/" },
        .{ error.BadHost, "https://exa*mple.com/" },
        // A user in front of the host.
        .{ error.Userinfo, "https://user@example.com/" },
        .{ error.Userinfo, "https://user:pass@example.com/" },
        .{ error.Userinfo, "https://example.com@evil.com/" },
        .{ error.Userinfo, "https://@example.com/" },
        .{ error.Userinfo, "https://127.0.0.1@example.com/" },
        // The port.
        .{ error.BadPort, "https://example.com:0/" },
        .{ error.BadPort, "https://example.com:65536/" },
        .{ error.BadPort, "https://example.com:/" },
        .{ error.BadPort, "https://example.com:abc/" },
        .{ error.BadPort, "https://example.com:00443/" },
        .{ error.BadPort, "https://example.com:443:80/" },
        .{ error.BadPort, "https://[2606:4700::1111]:/" },
        // Bytes a link has no use for.
        .{ error.BadByte, "https://example.com/a b" },
        .{ error.BadByte, "https://example.com/a\tb" },
        .{ error.BadByte, "https://example.com/a\nb" },
        .{ error.BadByte, "https://example.com/a\rb" },
        .{ error.BadByte, "https://example.com/a\x00b" },
        .{ error.BadByte, "https://example.com/a\x1bb" },
        .{ error.BadByte, "https://example.com/a\x7fb" },
        .{ error.BadByte, "https://example.com/é" },
        .{ error.BadByte, "https://exämple.com/" },
        .{ error.BadByte, "https://example.com\\@evil.com/" },
        .{ error.BadByte, "https://example.com/a\\b" },
        .{ error.BadByte, " https://example.com/" },
        .{ error.BadByte, "https://example.com/ " },
        // A page reads its own fragment: it is a channel the ask does not show.
        .{ error.Fragment, "https://example.com/#" },
        .{ error.Fragment, "https://example.com/p?a=b#secret" },
        .{ error.Fragment, "https://example.com#x" },
        // Percent signs that are not a byte, and the bytes a query could hide.
        .{ error.BadPercent, "https://example.com/?a=%zz" },
        .{ error.BadPercent, "https://example.com/?a=%1" },
        .{ error.BadPercent, "https://example.com/?a=%" },
        .{ error.BadPercent, "https://example.com/?a=%00" },
        .{ error.BadPercent, "https://example.com/?a=%0d%0aHost:x" },
        .{ error.BadPercent, "https://example.com/p%zz?a=b" },
    };
    for (refused) |case| try testing.expectError(case[0], url.checkOuter(case[1]));
    try testing.expectError(error.NoRedirect, url.parse("https://example.com/"));
}

test "public hosts are opened" {
    const open = [_][]const u8{
        "https://example.com",
        "https://example.com/",
        "https://EXAMPLE.com/Path?Q=1",
        "HTTPS://example.com/",
        "https://a.b.c.example.co.uk:8443/x",
        "https://xn--nxasmq6b.example/",
        "https://8.8.8.8/",
        "https://1.1.1.1:8443/",
        "https://172.32.0.1/",
        "https://172.15.255.255/",
        "https://100.63.255.255/",
        "https://100.128.0.1/",
        "https://11.0.0.1/",
        "https://[2606:4700:4700::1111]/",
        "https://[2a00:1450:4001:81b::200e]:443/x?y=z",
        "https://[2001:4860:4860::8888]/",
        "https://accounts.google.com/o/oauth2/v2/auth",
        "https://example.com/?a",
        "https://example.com?a=b",
    };
    for (open) |text| _ = try url.checkOuter(text);
}

test "the size of a link: 8192 bytes, and not one more" {
    var buf: [url.link_len_max + 8]u8 = undefined;
    const head = "https://example.com/?a=";
    @memcpy(buf[0..head.len], head);
    @memset(buf[head.len..], 'a');
    _ = try url.checkOuter(buf[0..url.link_len_max]);
    try testing.expectError(error.TooLong, url.checkOuter(buf[0 .. url.link_len_max + 1]));
    try testing.expectError(error.TooLong, url.checkOuter(&buf));
}

test "the query's decoded length counts bytes" {
    try testing.expectEqual(@as(u32, 5), (try url.checkOuter("https://example.com/?a=%C3%A9b")).query_len);
    try testing.expectEqual(@as(u32, 3), (try url.checkOuter("https://example.com/?a+b")).query_len);
    try testing.expectEqual(@as(u32, 1), (try url.checkOuter("https://example.com/?%41")).query_len);
    // A `?` inside the query is a byte of it.
    try testing.expectEqual(@as(u32, 5), (try url.checkOuter("https://example.com/?a=b?c")).query_len);
}

test "mutated links never pass as what they are not" {
    var prng = std.Random.DefaultPrng.init(0x5110);
    const random = prng.random();
    var passed: usize = 0;
    var round: usize = 0;
    while (round < 20000) : (round += 1) {
        var text: [base.len + 8]u8 = undefined;
        var len = base.len;
        @memcpy(text[0..len], base);
        const edits = random.intRangeAtMost(usize, 1, 4);
        for (0..edits) |_| {
            switch (random.intRangeAtMost(u8, 0, 2)) {
                0 => text[random.uintLessThan(usize, len)] = random.int(u8),
                1 => if (len > 1) {
                    const at = random.uintLessThan(usize, len);
                    std.mem.copyForwards(u8, text[at .. len - 1], text[at + 1 .. len]);
                    len -= 1;
                },
                else => if (len < text.len) {
                    const at = random.uintLessThan(usize, len);
                    std.mem.copyBackwards(u8, text[at + 1 .. len + 1], text[at..len]);
                    text[at] = random.int(u8);
                    len += 1;
                },
            }
        }
        const link = url.parse(text[0..len]) catch continue;
        passed += 1;
        // Whatever passes is what the rules say.
        try testing.expect(link.port >= 1024);
        try testing.expect(link.path()[0] == '/');
        try testing.expect(link.host_len > 0);
        for (text[0..len]) |byte| try testing.expect(byte > 0x20 and byte < 0x7f);
        try testing.expect(std.ascii.eqlIgnoreCase(text[0..8], "https://"));
        const authority_end = std.mem.indexOfAny(u8, text[8..len], "/?#") orelse len - 8;
        try testing.expect(std.mem.indexOfScalar(u8, text[8 .. 8 + authority_end], '@') == null);
        _ = try url.checkOuter(text[0..len]);
    }
    // The mutations leave many links whole, so the checks above ran.
    try testing.expect(passed > 100);
}

test "no byte string crashes the reader" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var text: [300]u8 = undefined;
    var round: usize = 0;
    while (round < 20000) : (round += 1) {
        const len = random.uintLessThan(usize, text.len);
        random.bytes(text[0..len]);
        if (random.boolean() and len > 9) @memcpy(text[0..8], "https://");
        _ = url.parse(text[0..len]) catch {};
        _ = url.checkOuter(text[0..len]) catch {};
    }
}
