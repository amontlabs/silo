//! The words the managed SSH entries are written from: a computer's alias, the user, and the
//! paths of its files. An agent in a computer controls some of them (a name it was given, a
//! user it made), and ssh reads its settings file as a language, so a word that holds a space, a
//! newline, a quote or a wildcard could end its line and begin another, or make one entry match
//! every host. Each word is checked here against a small set of characters before it is
//! written, and every other character is refused: nothing is escaped.

const std = @import("std");

/// The longest alias, user and path, in bytes.
pub const alias_max = 32;
pub const user_max = 32;
pub const path_max = 512;

fn isAlnum(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch);
}

/// A computer's name as the core takes it (`validComputerName`): 1 to 32 bytes of lowercase
/// letters, digits and `-`, beginning with a letter. It is never `localhost`, which an ssh
/// settings file names for the Mac itself. Narrower than what ssh takes after `Host`, so that it
/// holds no wildcard (`*`, `?`), negation (`!`), space, quote or dot, is never read as an option
/// (`-oProxyCommand=...`), and cannot take the place of a host the user has a name for.
pub fn validAlias(s: []const u8) bool {
    if (s.len == 0 or s.len > alias_max) return false;
    if (!std.ascii.isLower(s[0])) return false;
    for (s) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
    }
    return !std.mem.eql(u8, s, "localhost");
}

/// A user name on the computer: it begins with a letter or `_`, and holds letters, digits, `_`,
/// `.` and `-`.
pub fn validUser(s: []const u8) bool {
    if (s.len == 0 or s.len > user_max) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s) |ch| {
        if (!(isAlnum(ch) or ch == '_' or ch == '.' or ch == '-')) return false;
    }
    return true;
}

/// A path ssh reads between double quotes: absolute, made of letters, digits, `/`, `.`, `_`,
/// `-`, `+`, `@`, `,` and single spaces, with no empty, `.` or `..` part. It never holds `%`, `~`
/// or `$`, which ssh expands, a quote, a backslash or a character that ends a line.
pub fn validPath(s: []const u8) bool {
    if (s.len < 2 or s.len > path_max or s[0] != '/') return false;
    if (s[s.len - 1] == ' ' or s[s.len - 1] == '/') return false;
    var it = std.mem.splitScalar(u8, s[1..], '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (part[0] == ' ' or part[part.len - 1] == ' ') return false;
        var spaced = false;
        for (part) |ch| {
            if (ch == ' ') {
                if (spaced) return false;
                spaced = true;
                continue;
            }
            spaced = false;
            if (!(isAlnum(ch) or ch == '.' or ch == '_' or ch == '-' or ch == '+' or ch == '@' or ch == ',')) return false;
        }
    }
    return true;
}

/// A file name of the managed entries, in a directory of its own.
pub fn validFileName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |ch| {
        if (!(isAlnum(ch) or ch == '.' or ch == '_' or ch == '-')) return false;
    }
    return true;
}

const testing = std.testing;

const too_long = alias_max + 1;

test "an alias is a computer's name, lowercase, and never an option, a pattern or localhost" {
    for ([_][]const u8{ "main", "try-bun", "a", "c1", "a-b2", "x-" }) |ok| try testing.expect(validAlias(ok));
    const bad = [_][]const u8{
        "",
        "Main",
        "MAIN",
        "Main_2",
        "main_2",
        "localhost",
        "1abc",
        "-oProxyCommand=x",
        "-x",
        "*",
        "ma*n",
        "ma?n",
        "!main",
        "a b",
        "a\tb",
        "a\nHost *",
        "a\rb",
        "a\"b",
        "a'b",
        "a\\b",
        "a%hb",
        "a#b",
        "a=b",
        "a,b",
        "a:b",
        "a/b",
        "a.b",
        "c1.keep",
        "é",
        "a\x00b",
        ".hidden",
        &@as([too_long]u8, @splat('a')),
    };
    for (bad) |s| try testing.expect(!validAlias(s));
}

test "a user is a login name" {
    for ([_][]const u8{ "polarzero", "silo", "_x", "a.b-c_d", "U1" }) |ok| try testing.expect(validUser(ok));
    for ([_][]const u8{ "", "-x", "1a", "a b", "a\nb", "a@b", "a%u", "a*", "a'b", &@as([33]u8, @splat('a')) }) |s| try testing.expect(!validUser(s));
}

test "a path is absolute and holds no expansion, quote, line end or wildcard" {
    const ok = [_][]const u8{
        "/usr/local/bin/silo",
        "/Users/me/Library/Application Support/Silo/computers/1/ssh/id_ed25519",
        "/a",
        "/a.b/c-d/e_f/g+h/i@j/k,l",
    };
    for (ok) |s| try testing.expect(validPath(s));
    const bad = [_][]const u8{
        "",
        "/",
        "relative/path",
        "~/x",
        "/a/../b",
        "/a/./b",
        "/a//b",
        "/a/",
        "/a/b ",
        "/a/ b",
        "/a  b",
        "/a\"b",
        "/a'b",
        "/a\\b",
        "/a%db",
        "/a$HOME",
        "/a`id`",
        "/a;b",
        "/a|b",
        "/a&b",
        "/a(b)",
        "/a*b",
        "/a?b",
        "/a[b]",
        "/a#b",
        "/a!b",
        "/a=b",
        "/a:b",
        "/a~b",
        "/a\nb",
        "/a\rb",
        "/a\tb",
        "/a\x00b",
        "/a\x7fb",
        "/é",
        &(.{'/'} ++ @as([path_max]u8, @splat('a'))),
    };
    for (bad) |s| try testing.expect(!validPath(s));
}

test "a file name has no separator" {
    try testing.expect(validFileName("silo.conf"));
    for ([_][]const u8{ "", ".", "..", "a/b", "a b", "a\n", "a*" }) |s| try testing.expect(!validFileName(s));
}
