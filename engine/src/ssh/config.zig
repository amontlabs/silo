//! The file of managed SSH entries: one `Host` block for each computer, written whole by one
//! rename each time the list of computers changes and at each start (`agent-programs-reach-every-
//! computer`). The block is the part of the defence that holds in the Mac's own ssh: it turns
//! off every way in and every link back that an option can turn off, and it takes its first
//! value over the user's general settings, which come after it. What an option on the command
//! line can still turn on is `guard.zig`'s to refuse.
//!
//! A block is not written with `ClearAllForwardings yes`: a local forward (`-L`), which an editor
//! or T3 Code needs, carries nothing of the Mac into the computer, and no option clears only
//! the forwards that do. `silo proxy` refuses those instead.

const std = @import("std");
const io = @import("io");
const names = @import("names.zig");

const sys = io.sys;
const Writer = std.Io.Writer;

/// What one computer's block is written from. Each text is checked by `render`.
pub const Entry = struct {
    /// What `ssh` is given to reach the computer: `main`.
    alias: []const u8,
    /// The user in the computer.
    user: []const u8,
    /// The private key of this computer's key pair.
    identity_file: []const u8,
    /// The computer's own `known_hosts` file.
    known_hosts_file: []const u8,
    /// The computer's id, which `silo proxy` is given.
    computer: u64,
};

/// The most blocks one file holds.
pub const entries_max = 256;
/// The largest file `render` writes.
pub const text_max = 256 * 1024;

pub const RenderError = error{
    TooManyEntries,
    /// The alias, the user or a path is not a word `names.zig` takes: the entry named is the
    /// place of the first bad one.
    BadAlias,
    BadUser,
    BadPath,
    /// Two blocks with one alias: the second would never apply, and the first is not the one the
    /// owner meant.
    DuplicateAlias,
    BadComputer,
    /// The file does not fit the buffer.
    TooLarge,
};

const header =
    \\# Written by Silo. Silo rewrites this file whenever a computer is made, changed or removed:
    \\# a change made here is lost. Your own settings go in your SSH config, after the include.
    \\
;

/// The options each block sets. Each is one an agent in the computer, or a command line, could
/// otherwise use to reach back into the Mac or to sign in by another way than the key.
const fixed_options = [_][]const u8{
    "IdentitiesOnly yes",
    "StrictHostKeyChecking yes",
    "PreferredAuthentications publickey",
    "PasswordAuthentication no",
    "KbdInteractiveAuthentication no",
    "ForwardAgent no",
    "ForwardX11 no",
    "ForwardX11Trusted no",
    "ControlMaster no",
    "ControlPath none",
    "ControlPersist no",
    "IdentityAgent none",
    "AddKeysToAgent no",
    "UpdateHostKeys no",
    "KnownHostsCommand none",
    "GSSAPIDelegateCredentials no",
    "Tunnel no",
};

/// Writes the blocks of `entries` into `out`, and returns what was written. `silo` is the path of
/// the `silo` program the entries run as their proxy.
pub fn render(out: []u8, silo: []const u8, entries: []const Entry) RenderError![]const u8 {
    if (!names.validPath(silo)) return error.BadPath;
    if (entries.len > entries_max) return error.TooManyEntries;
    for (entries, 0..) |e, i| {
        if (!names.validAlias(e.alias)) return error.BadAlias;
        if (!names.validUser(e.user)) return error.BadUser;
        if (!names.validPath(e.identity_file) or !names.validPath(e.known_hosts_file)) return error.BadPath;
        if (e.computer == 0) return error.BadComputer;
        for (entries[0..i]) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier.alias, e.alias)) return error.DuplicateAlias;
        }
    }
    var w: Writer = .fixed(out);
    write(&w, silo, entries) catch |err| switch (err) {
        error.WriteFailed => return error.TooLarge,
    };
    return w.buffered();
}

fn write(w: *Writer, silo: []const u8, entries: []const Entry) Writer.Error!void {
    try w.writeAll(header);
    for (entries) |e| {
        try w.print("\nHost {s}\n", .{e.alias});
        try w.print("  User {s}\n", .{e.user});
        try w.print("  HostKeyAlias silo-{d}\n", .{e.computer});
        try w.print("  IdentityFile \"{s}\"\n", .{e.identity_file});
        try w.print("  UserKnownHostsFile \"{s}\"\n", .{e.known_hosts_file});
        for (fixed_options) |line| try w.print("  {s}\n", .{line});
        try w.print("  ProxyCommand \"{s}\" proxy {d}\n", .{ silo, e.computer });
        try w.writeAll("  ProxyUseFdpass yes\n");
    }
}

pub const WriteError = RenderError || error{ NameTooLong, WriteFailed };

/// Writes the managed entries as the file `name` in `dir`, in place of any file there: a new
/// file beside it, private to the user, flushed, renamed over it, and the directory flushed, so
/// that ssh reads the old file or the new one and never a part. `dir` is made, private to the
/// user, when it is not there; its parent must be.
pub fn writeManaged(dir: [:0]const u8, name: []const u8, buf: []u8, silo: []const u8, entries: []const Entry) WriteError!void {
    if (!names.validFileName(name)) return error.BadPath;
    const text = try render(buf, silo, entries);
    try sys.mkdirPrivate(dir);
    try sys.writeFileAtomic(dir, name, text);
}

const testing = std.testing;
const testdir = @import("testdir.zig");

const sample_silo = "/usr/local/bin/silo";
fn sample(alias: []const u8, id: u64) Entry {
    return .{
        .alias = alias,
        .user = "polarzero",
        .identity_file = "/Users/me/Library/Application Support/Silo/computers/1/ssh/id_ed25519",
        .known_hosts_file = "/Users/me/Library/Application Support/Silo/computers/1/ssh/known_hosts",
        .computer = id,
    };
}

test "a block holds every option of the defence, the proxy and its descriptor passing" {
    var buf: [4096]u8 = undefined;
    const text = try render(&buf, sample_silo, &.{sample("main", 1)});
    for (fixed_options) |line| {
        var want: [96]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, text, try std.fmt.bufPrint(&want, "  {s}\n", .{line})) != null);
    }
    for ([_][]const u8{
        "\nHost main\n",
        "  User polarzero\n",
        "  HostKeyAlias silo-1\n",
        "  ProxyCommand \"/usr/local/bin/silo\" proxy 1\n",
        "  ProxyUseFdpass yes\n",
        "  IdentityFile \"/Users/me/Library/Application Support/Silo/computers/1/ssh/id_ed25519\"\n",
    }) |line| try testing.expect(std.mem.indexOf(u8, text, line) != null);
    // `-L` must keep working: nothing clears every forward.
    try testing.expect(std.mem.indexOf(u8, text, "ClearAllForwardings") == null);
    // Every line is a comment, blank, `Host`, or indented two spaces.
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        try testing.expect(l.len == 0 or l[0] == '#' or l[0] == ' ' or std.mem.startsWith(u8, l, "Host "));
    }
}

test "several blocks are written in order, and an empty list writes only the header" {
    var buf: [8192]u8 = undefined;
    const text = try render(&buf, sample_silo, &.{ sample("main", 1), sample("try-bun", 2) });
    const a = std.mem.indexOf(u8, text, "Host main\n").?;
    const b = std.mem.indexOf(u8, text, "Host try-bun\n").?;
    try testing.expect(a < b);
    try testing.expect(std.mem.indexOf(u8, text, "proxy 2\n") != null);
    const none = try render(&buf, sample_silo, &.{});
    try testing.expect(std.mem.indexOf(u8, none, "Host") == null);
    try testing.expect(std.mem.startsWith(u8, none, "# Written by Silo"));
}

test "a hostile name never reaches the file" {
    var buf: [4096]u8 = undefined;
    const hostile = [_][]const u8{
        "main\nProxyCommand evil",
        "main\rHost *",
        "main extra",
        "main\tx",
        "*",
        "ma?n",
        "!main",
        "main\"",
        "-oProxyCommand=x",
        "a%hb",
        "",
    };
    for (hostile) |alias| {
        try testing.expectError(error.BadAlias, render(&buf, sample_silo, &.{sample(alias, 1)}));
    }
    var e = sample("main", 1);
    e.user = "root\nHost *";
    try testing.expectError(error.BadUser, render(&buf, sample_silo, &.{e}));
    e = sample("main", 1);
    e.identity_file = "/x\"\n  ProxyCommand evil";
    try testing.expectError(error.BadPath, render(&buf, sample_silo, &.{e}));
    e = sample("main", 1);
    e.known_hosts_file = "/a/%h/known";
    try testing.expectError(error.BadPath, render(&buf, sample_silo, &.{e}));
    try testing.expectError(error.BadPath, render(&buf, "/bin/silo $(id)", &.{sample("main", 1)}));
    try testing.expectError(error.BadPath, render(&buf, "silo", &.{sample("main", 1)}));
    try testing.expectError(error.BadComputer, render(&buf, sample_silo, &.{sample("main", 0)}));
    try testing.expectError(error.DuplicateAlias, render(&buf, sample_silo, &.{ sample("main", 1), sample("MAIN", 2) }));
}

test "a list of entries too long, or a buffer too small, is refused" {
    var buf: [4096]u8 = undefined;
    try testing.expectError(error.TooLarge, render(buf[0..64], sample_silo, &.{sample("main", 1)}));
    var many: [entries_max + 1]Entry = undefined;
    for (&many) |*m| m.* = sample("main", 1);
    try testing.expectError(error.TooManyEntries, render(&buf, sample_silo, &many));
}

test "the entries file is written whole, private, and replaced by a rename" {
    var td = try testdir.make();
    defer td.remove();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/ssh", .{td.path()});
    var buf: [4096]u8 = undefined;
    try writeManaged(dir, "silo.conf", &buf, sample_silo, &.{sample("main", 1)});
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/silo.conf", .{dir});
    const info = try sys.stat(file);
    try testing.expectEqual(@as(u32, 0o600), info.mode & 0o777);
    const dinfo = try sys.stat(dir);
    try testing.expectEqual(@as(u32, 0o700), dinfo.mode & 0o777);
    const first = try sys.readFileAlloc(testing.allocator, file, 1 << 16);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "Host main\n") != null);

    // A second write replaces it whole, and leaves no other file in the directory.
    try writeManaged(dir, "silo.conf", &buf, sample_silo, &.{sample("try-bun", 2)});
    const second = try sys.readFileAlloc(testing.allocator, file, 1 << 16);
    defer testing.allocator.free(second);
    try testing.expect(std.mem.indexOf(u8, second, "Host main\n") == null);
    try testing.expect(std.mem.indexOf(u8, second, "Host try-bun\n") != null);
    const left = try sys.listDir(testing.allocator, dir);
    defer sys.freeNames(testing.allocator, left);
    try testing.expectEqual(@as(usize, 1), left.len);

    // A refused entry leaves the file as it was.
    try testing.expectError(error.BadAlias, writeManaged(dir, "silo.conf", &buf, sample_silo, &.{sample("a b", 3)}));
    const third = try sys.readFileAlloc(testing.allocator, file, 1 << 16);
    defer testing.allocator.free(third);
    try testing.expectEqualStrings(second, third);
    try testing.expectError(error.BadPath, writeManaged(dir, "../x", &buf, sample_silo, &.{}));
    try sys.unlink(file);
    try sys.rmdir(dir);
}
