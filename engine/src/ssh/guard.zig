//! What `silo proxy` checks before it hands a connection over. The computer is hostile to the
//! extent its `sshd` is the agent's, and an ssh command line can turn on, for one connection,
//! what the managed entry turns off. So the check reads the settings ssh will use (`ssh -G`,
//! with the arguments of the ssh that started `silo proxy`) and refuses, whatever the file said:
//!
//! - `ForwardAgent`, `ForwardX11` and `ForwardX11Trusted` anything but `no`: the computer would
//!   use the Mac's keys or its screen;
//! - any `RemoteForward`, the reverse dynamic kind (`-R 1080`) included: every process in the
//!   computer would use the Mac's network, with nothing in the record (S4);
//! - `Tunnel` anything but `no`: a network device in the Mac (`-w`);
//! - `ControlMaster` anything but `no`, or a `ControlPath` other than `none`: a later `ssh -O
//!   forward` through the shared connection starts no `silo proxy` and passes no check (S3);
//! - a `SendEnv` or `SetEnv` of anything beyond `LANG` and `LC_*`, which the policy lists as
//!   allowed: values of the Mac would be sent to a computer whose `sshd` accepts them (S5).
//!
//! A local forward (`-L`) and a dynamic one (`-D`) listen on the Mac and carry nothing of it into
//! the computer, so they pass: an editor and T3 Code need them. The output is read in whole, and
//! a setting that is missing, in the form it should have, is a refusal: the check never allows
//! what it could not read.

const std = @import("std");

/// What the user allows beyond the locale.
pub const Policy = struct {
    /// Names or patterns of variables that may be sent besides `LANG` and `LC_*`, as ssh writes
    /// them in `SendEnv`. None unless the user said so.
    extra_env: []const []const u8 = &.{},
};

/// Why a connection was refused.
pub const Reason = enum {
    forward_agent,
    forward_x11,
    forward_x11_trusted,
    remote_forward,
    tunnel,
    control_master,
    control_path,
    send_env,
    set_env,
    /// A setting the check needs is not in what ssh printed.
    missing_setting,
};

pub const Refusal = struct {
    reason: Reason,
    /// The setting's name, as ssh prints it, and what it was set to. Slices of the output read.
    key: []const u8,
    value: []const u8,
};

/// What the connection will do, when it is allowed.
pub const Facts = struct {
    /// Whether ssh asked for the socket to be passed back, not relayed (`ProxyUseFdpass`).
    fdpass: bool,
    /// The forwards of the Mac's own ports that the connection asks for.
    local_forwards: u16,
    dynamic_forwards: u16,
};

pub const Verdict = union(enum) {
    allowed: Facts,
    refused: Refusal,
};

fn same(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Whether a `SendEnv` pattern or a `SetEnv` name is one of the locale: `LANG`, `LC_*`, or one
/// `LC_` variable written out.
pub fn isLocale(name: []const u8) bool {
    if (std.mem.eql(u8, name, "LANG") or std.mem.eql(u8, name, "LC_*")) return true;
    if (!std.mem.startsWith(u8, name, "LC_") or name.len == 3) return false;
    for (name[3..]) |ch| {
        if (!(std.ascii.isUpper(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    }
    return true;
}

fn allowedEnv(name: []const u8, policy: Policy) bool {
    if (isLocale(name)) return true;
    for (policy.extra_env) |e| {
        if (std.mem.eql(u8, e, name)) return true;
    }
    return false;
}

/// The words of a value, split at spaces and tabs.
fn words(value: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, value, " \t");
}

/// The name of a `SetEnv` word, `NAME=value`, which may be written in quotes.
fn setName(word: []const u8) ?[]const u8 {
    const w = std.mem.trimStart(u8, word, "\"'");
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return null;
    return w[0..eq];
}

/// Reads what `ssh -G` printed and says whether the connection may go on.
pub fn judge(output: []const u8, policy: Policy) Verdict {
    var seen_agent = false;
    var seen_x11 = false;
    var seen_trusted = false;
    var seen_tunnel = false;
    var seen_master = false;
    var seen_proxy = false;
    var seen_host = false;
    var fdpass = false;
    var local: u16 = 0;
    var dynamic: u16 = 0;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const split = std.mem.indexOfAny(u8, line, " \t");
        const key = if (split) |s| line[0..s] else line;
        const value = if (split) |s| std.mem.trim(u8, line[s..], " \t") else "";
        if (same(key, "hostname")) {
            seen_host = true;
        } else if (same(key, "forwardagent")) {
            seen_agent = true;
            if (!same(value, "no")) return refuse(.forward_agent, key, value);
        } else if (same(key, "forwardx11")) {
            seen_x11 = true;
            if (!same(value, "no")) return refuse(.forward_x11, key, value);
        } else if (same(key, "forwardx11trusted")) {
            seen_trusted = true;
            if (!same(value, "no")) return refuse(.forward_x11_trusted, key, value);
        } else if (same(key, "tunnel")) {
            seen_tunnel = true;
            if (!(same(value, "no") or same(value, "false"))) return refuse(.tunnel, key, value);
        } else if (same(key, "controlmaster")) {
            seen_master = true;
            if (!(same(value, "no") or same(value, "false"))) return refuse(.control_master, key, value);
        } else if (same(key, "controlpath")) {
            if (!same(value, "none")) return refuse(.control_path, key, value);
        } else if (same(key, "remoteforward")) {
            return refuse(.remote_forward, key, value);
        } else if (same(key, "localforward")) {
            local +|= 1;
        } else if (same(key, "dynamicforward")) {
            dynamic +|= 1;
        } else if (same(key, "proxyusefdpass")) {
            seen_proxy = true;
            if (same(value, "yes") or same(value, "true")) {
                fdpass = true;
            } else if (!(same(value, "no") or same(value, "false"))) {
                return refuse(.missing_setting, key, value);
            }
        } else if (same(key, "sendenv")) {
            var it = words(value);
            if (value.len == 0) return refuse(.send_env, key, value);
            while (it.next()) |name| {
                if (!allowedEnv(name, policy)) return refuse(.send_env, key, name);
            }
        } else if (same(key, "setenv")) {
            var it = words(value);
            if (value.len == 0) return refuse(.set_env, key, value);
            while (it.next()) |word| {
                const name = setName(word) orelse return refuse(.set_env, key, word);
                if (!allowedEnv(name, policy)) return refuse(.set_env, key, name);
            }
        }
    }
    if (!seen_host) return refuse(.missing_setting, "hostname", "");
    if (!seen_agent) return refuse(.missing_setting, "forwardagent", "");
    if (!seen_x11) return refuse(.missing_setting, "forwardx11", "");
    if (!seen_trusted) return refuse(.missing_setting, "forwardx11trusted", "");
    if (!seen_tunnel) return refuse(.missing_setting, "tunnel", "");
    if (!seen_master) return refuse(.missing_setting, "controlmaster", "");
    if (!seen_proxy) return refuse(.missing_setting, "proxyusefdpass", "");
    return .{ .allowed = .{ .fdpass = fdpass, .local_forwards = local, .dynamic_forwards = dynamic } };
}

fn refuse(reason: Reason, key: []const u8, value: []const u8) Verdict {
    return .{ .refused = .{ .reason = reason, .key = key, .value = value } };
}

/// A sentence for a refusal, as the user reads it on the terminal of the ssh that asked.
pub fn describe(w: *std.Io.Writer, r: Refusal) std.Io.Writer.Error!void {
    switch (r.reason) {
        .forward_agent => try w.print("the connection forwards your SSH agent ({s} {s}). Run it without -A and with ForwardAgent no.", .{ r.key, r.value }),
        .forward_x11, .forward_x11_trusted => try w.print("the connection forwards X11 ({s} {s}). Run it without -X and -Y.", .{ r.key, r.value }),
        .remote_forward => try w.print("the connection asks for a remote forward ({s} {s}), which would let the computer use your Mac's network. Run it without -R.", .{ r.key, r.value }),
        .tunnel => try w.print("the connection asks for a tunnel device ({s} {s}). Run it without -w.", .{ r.key, r.value }),
        .control_master, .control_path => try w.print("the connection is shared with others ({s} {s}). Run it with ControlMaster no and ControlPath none, without -M and -S.", .{ r.key, r.value }),
        .send_env => try w.print("the connection sends the variable {s} to the computer ({s}). Only LANG and LC_* are sent. Remove it from SendEnv.", .{ r.value, r.key }),
        .set_env => try w.print("the connection sets the variable {s} in the computer ({s}). Only LANG and LC_* are set. Remove it from SetEnv.", .{ r.value, r.key }),
        .missing_setting => try w.print("ssh did not print its setting {s} as expected, so the connection is not allowed.", .{r.key}),
    }
}

const testing = std.testing;
const effective = @import("effective.zig");

/// The settings ssh prints for a plain entry, as a block of the output.
const plain =
    \\user me
    \\hostname main
    \\controlmaster false
    \\forwardx11 no
    \\forwardx11trusted no
    \\forwardagent no
    \\tunnel false
    \\proxyusefdpass yes
    \\sendenv LANG
    \\sendenv LC_*
    \\controlpersist no
    \\
;

var scratch: [2048]u8 = undefined;

/// `plain` with `extra` after it.
fn with(extra: []const u8) []const u8 {
    @memcpy(scratch[0..plain.len], plain);
    @memcpy(scratch[plain.len..][0..extra.len], extra);
    return scratch[0 .. plain.len + extra.len];
}

/// `plain` with `from` written `to`.
fn swap(from: []const u8, to: []const u8) []const u8 {
    const size = std.mem.replacementSize(u8, plain, from, to);
    _ = std.mem.replace(u8, plain, from, to, scratch[0..size]);
    return scratch[0..size];
}

fn expectRefused(want: Reason, output: []const u8) !void {
    switch (judge(output, .{})) {
        .allowed => return error.TestUnexpectedResult,
        .refused => |r| try testing.expectEqual(want, r.reason),
    }
}

test "a plain connection and a local forward are allowed" {
    switch (judge(plain, .{})) {
        .allowed => |f| {
            try testing.expect(f.fdpass);
            try testing.expectEqual(@as(u16, 0), f.local_forwards);
        },
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(with("localforward 25555 [127.0.0.1]:22722\ndynamicforward 25557\nclearallforwardings no\n"), .{})) {
        .allowed => |f| {
            try testing.expectEqual(@as(u16, 1), f.local_forwards);
            try testing.expectEqual(@as(u16, 1), f.dynamic_forwards);
        },
        .refused => return error.TestUnexpectedResult,
    }
    // `controlpath none` and `proxyusefdpass no` are the forms of a connection that passes nothing.
    switch (judge(with("controlpath none\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(swap("proxyusefdpass yes", "proxyusefdpass no"), .{})) {
        .allowed => |f| try testing.expect(!f.fdpass),
        .refused => return error.TestUnexpectedResult,
    }
}

test "what an option on the command line turns on is refused" {
    try expectRefused(.forward_agent, swap("forwardagent no", "forwardagent yes"));
    try expectRefused(.forward_agent, swap("forwardagent no", "forwardagent /tmp/sock"));
    try expectRefused(.forward_agent, swap("forwardagent no", "forwardagent $SSH_AUTH_SOCK"));
    try expectRefused(.forward_x11, swap("forwardx11 no", "forwardx11 yes"));
    try expectRefused(.forward_x11_trusted, swap("forwardx11trusted no", "forwardx11trusted yes"));
    try expectRefused(.tunnel, swap("tunnel false", "tunnel point-to-point"));
    try expectRefused(.tunnel, swap("tunnel false", "tunnel ethernet"));
    try expectRefused(.control_master, swap("controlmaster false", "controlmaster true"));
    try expectRefused(.control_master, swap("controlmaster false", "controlmaster auto"));
    try expectRefused(.control_master, swap("controlmaster false", "controlmaster ask"));
    try expectRefused(.control_path, with("controlpath /Users/me/.ssh/m\n"));
    try expectRefused(.control_path, with("controlpath ~/.ssh/cm-%C\n"));
    // Every remote forward, the dynamic kind (`-R 1080`) included.
    try expectRefused(.remote_forward, with("remoteforward 1080 [socks]:0\n"));
    try expectRefused(.remote_forward, with("remoteforward 9999 [localhost]:22\n"));
    try expectRefused(.remote_forward, with("remoteforward /tmp/a /tmp/b\n"));
    try expectRefused(.remote_forward, with("localforward 1 [h]:2\nremoteforward 3 [h]:4\n"));
}

test "a variable beyond the locale is refused and named" {
    try expectRefused(.send_env, with("sendenv AWS_*\n"));
    try expectRefused(.send_env, with("sendenv *\n"));
    try expectRefused(.send_env, with("sendenv -LANG\n"));
    try expectRefused(.send_env, with("sendenv LANGUAGE\n"));
    try expectRefused(.send_env, with("sendenv LC_*x\n"));
    try expectRefused(.send_env, with("sendenv LC_\n"));
    try expectRefused(.send_env, with("sendenv LC_a\n"));
    try expectRefused(.send_env, with("sendenv LANG AWS_SECRET_ACCESS_KEY\n"));
    try expectRefused(.send_env, with("sendenv\n"));
    try expectRefused(.set_env, with("setenv A=b\n"));
    try expectRefused(.set_env, with("setenv LANG=C AWS_X=1\n"));
    try expectRefused(.set_env, with("setenv \"AWS_X=a b\"\n"));
    try expectRefused(.set_env, with("setenv NOEQUALS\n"));
    switch (judge(with("sendenv AWS_*\n"), .{})) {
        .refused => |r| {
            try testing.expectEqualStrings("AWS_*", r.value);
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try describe(&w, r);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "AWS_*") != null);
        },
        .allowed => return error.TestUnexpectedResult,
    }
    // The locale is sent, set and written out.
    switch (judge(with("sendenv LC_ALL\nsetenv LANG=en_US.UTF-8\nsetenv LC_TIME=fr_FR\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    // What the user allowed is allowed, and only that.
    const policy: Policy = .{ .extra_env = &.{"AWS_REGION"} };
    switch (judge(with("sendenv AWS_REGION\nsetenv AWS_REGION=eu\n"), policy)) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(with("sendenv AWS_*\n"), policy)) {
        .refused => {},
        .allowed => return error.TestUnexpectedResult,
    }
}

test "a setting that is missing, or in a form not known, is never allowed" {
    try expectRefused(.missing_setting, "");
    try expectRefused(.missing_setting, "\n\n");
    try expectRefused(.missing_setting, "user me\n");
    inline for (.{ "hostname", "forwardagent", "forwardx11", "forwardx11trusted", "tunnel", "controlmaster", "proxyusefdpass" }) |key| {
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var lines = std.mem.splitScalar(u8, plain, '\n');
        while (lines.next()) |l| {
            if (!std.mem.startsWith(u8, l, key ++ " ")) try w.print("{s}\n", .{l});
        }
        try expectRefused(.missing_setting, w.buffered());
    }
    try expectRefused(.missing_setting, swap("proxyusefdpass yes", "proxyusefdpass maybe"));
    // A setting is read whatever its case and the spaces around it.
    switch (judge("HostName main\r\n  ForwardAgent   no \nFORWARDX11 no\nforwardx11trusted\tno\nTunnel no\nControlMaster no\nProxyUseFdpass yes\n", .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    try expectRefused(.forward_agent, "hostname main\nForwardAgent YES\n");
}

// What ssh itself prints, run against files that hold what the managed entry holds, and the
// options each tool passes. These are the cases of the task: they hold only if `ssh -G` prints
// the forms `judge` reads.

const config = @import("config.zig");

/// The entry of the computer `main`, as the managed file writes it.
const sample_entry: config.Entry = .{
    .alias = "main",
    .user = "silo",
    .identity_file = "/Users/me/Library/Application Support/Silo/computers/1/ssh/id_ed25519",
    .known_hosts_file = "/Users/me/Library/Application Support/Silo/computers/1/ssh/known_hosts",
    .computer = 1,
};

const testdir = @import("testdir.zig");
const sys = @import("io").sys;

/// The output of the last live run, which what it returns points into.
var live_out: [32768]u8 = undefined;

/// What `ssh -G` prints for `main`, with `args`, against the user's settings that include the
/// managed entries file, and then hold `after`.
fn liveOutput(td: *testdir.TestDir, after: []const u8, args: []const []const u8) ![]const u8 {
    var managed_buf: sys.PathBuf = undefined;
    const managed = try sys.pathZ(&managed_buf, "{s}/managed.conf", .{td.path()});
    var text: [8192]u8 = undefined;
    {
        const fd = try sys.open(managed, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, try config.render(&text, "/usr/local/bin/silo", &.{sample_entry}));
    }
    var path_buf: sys.PathBuf = undefined;
    const cfg = try sys.pathZ(&path_buf, "{s}/config", .{td.path()});
    {
        const fd = try sys.open(cfg, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "Include \"");
        try sys.writeAll(fd, managed);
        try sys.writeAll(fd, "\"\n");
        try sys.writeAll(fd, after);
    }
    var argv: [64][]const u8 = undefined;
    argv[0] = "-F";
    argv[1] = cfg;
    for (args, 0..) |a, i| argv[2 + i] = a;
    argv[2 + args.len] = "main";
    return effective.run(testing.allocator, &live_out, "/usr/bin/ssh", argv[0 .. 3 + args.len]);
}

fn judgeLive(td: *testdir.TestDir, after: []const u8, args: []const []const u8) !Verdict {
    return judge(try liveOutput(td, after, args), .{});
}

fn expectLive(want: ?Reason, after: []const u8, args: []const []const u8) !void {
    var td = try testdir.make();
    defer td.remove();
    const v = try judgeLive(&td, after, args);
    if (want) |reason| switch (v) {
        .refused => |r| try testing.expectEqual(reason, r.reason),
        .allowed => return error.TestUnexpectedResult,
    } else switch (v) {
        .allowed => {},
        .refused => |r| {
            std.debug.print("refused {t} {s} {s}\n", .{ r.reason, r.key, r.value });
            return error.TestUnexpectedResult;
        },
    }
}

test "live: T3 Code's arguments, a local forward and a plain session pass" {
    // The arguments T3 Code gives, with its local forward.
    try expectLive(null, "", &.{ "-o", "ExitOnForwardFailure=yes", "-o", "ControlMaster=no", "-n", "-N", "-L", "25555:127.0.0.1:22722" });
    try expectLive(null, "", &.{});
    try expectLive(null, "", &.{ "-D", "25557", "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15" });
    try expectLive(null, "", &.{ "-o", "ClearAllForwardings=no", "-L", "1:h:2" });
    // The settings of the system, `SendEnv LANG LC_*`, pass.
    try expectLive(null, "Host *\n  SendEnv LC_ALL\n", &.{});
}

test "live: the agent, X11, remote forwards, tunnels and shared connections are refused" {
    try expectLive(.forward_agent, "", &.{"-A"});
    try expectLive(.forward_agent, "", &.{ "-o", "ForwardAgent=yes" });
    try expectLive(.forward_x11, "", &.{"-X"});
    try expectLive(.forward_x11, "", &.{"-Y"});
    try expectLive(.forward_x11, "", &.{ "-o", "ForwardX11=yes" });
    try expectLive(.forward_x11_trusted, "", &.{ "-o", "ForwardX11Trusted=yes" });
    try expectLive(.remote_forward, "", &.{ "-R", "9999:localhost:22" });
    try expectLive(.remote_forward, "", &.{ "-R", "1080" });
    try expectLive(.remote_forward, "", &.{ "-R", "/tmp/a:/tmp/b" });
    try expectLive(.remote_forward, "", &.{ "-o", "ClearAllForwardings=no", "-R", "9999:localhost:22" });
    try expectLive(.tunnel, "", &.{ "-w", "1:1" });
    try expectLive(.control_master, "", &.{"-M"});
    try expectLive(.control_master, "", &.{ "-o", "ControlMaster=yes" });
    try expectLive(.control_master, "", &.{ "-o", "ControlMaster=auto" });
    try expectLive(.control_path, "", &.{ "-S", "/tmp/silo-m" });
    try expectLive(.control_path, "", &.{ "-o", "ControlPath=/tmp/silo-m" });
    // `-M -S`, the two together.
    try expectLive(.control_master, "", &.{ "-M", "-S", "/tmp/silo-m" });
}

test "live: variables of the Mac sent to the computer are refused and the pattern is named" {
    try expectLive(.send_env, "Host *\n  SendEnv AWS_*\n", &.{});
    try expectLive(.send_env, "", &.{ "-o", "SendEnv=GITHUB_TOKEN" });
    try expectLive(.set_env, "", &.{ "-o", "SetEnv=TOKEN=abc" });
    try expectLive(null, "", &.{ "-o", "SetEnv=LC_ALL=C" });
    var td = try testdir.make();
    defer td.remove();
    switch (try judgeLive(&td, "Host *\n  SendEnv AWS_*\n", &.{})) {
        .refused => |r| try testing.expectEqualStrings("AWS_*", r.value),
        .allowed => return error.TestUnexpectedResult,
    }
    // With the user's word for it, it passes.
    switch (judge(try liveOutput(&td, "Host *\n  SendEnv AWS_*\n", &.{}), .{ .extra_env = &.{"AWS_*"} })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

test "live: the entry turns off the ways to sign in that the computer could ask" {
    var td = try testdir.make();
    defer td.remove();
    const out = try liveOutput(&td, "", &.{});
    // What the entry holds is what ssh will use: no password, no keyboard prompt, only a key.
    for ([_][]const u8{
        "passwordauthentication no\n",
        "kbdinteractiveauthentication no\n",
        "preferredauthentications publickey\n",
        "identitiesonly yes\n",
        "stricthostkeychecking true\n",
        "identityagent none\n",
        "forwardagent no\n",
        "updatehostkeys false\n",
        "gssapidelegatecredentials no\n",
        "addkeystoagent false\n",
        "proxyusefdpass yes\n",
        "proxycommand \"/usr/local/bin/silo\" proxy 1\n",
        "hostkeyalias silo-1\n",
        "controlpersist no\n",
    }) |want| {
        var found = false;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| {
            if (std.mem.eql(u8, l, want[0 .. want.len - 1])) found = true;
        }
        if (!found) {
            std.debug.print("ssh -G does not print: {s}", .{want});
            return error.TestUnexpectedResult;
        }
    }
}

test "live: the user's own settings after the include never turn the entry's options on" {
    var td = try testdir.make();
    defer td.remove();
    const general =
        \\Host *
        \\  PasswordAuthentication yes
        \\  KbdInteractiveAuthentication yes
        \\  PreferredAuthentications password,keyboard-interactive
        \\  ForwardAgent yes
        \\  ForwardX11 yes
        \\  ForwardX11Trusted yes
        \\  ControlMaster auto
        \\  ControlPath ~/.ssh/cm-%C
        \\  IdentityAgent ~/agent.sock
        \\  Tunnel yes
        \\
    ;
    const out = try liveOutput(&td, general, &.{});
    for ([_][]const u8{
        "passwordauthentication no",
        "kbdinteractiveauthentication no",
        "preferredauthentications publickey",
        "forwardagent no",
        "forwardx11 no",
        "forwardx11trusted no",
        "controlmaster false",
        "tunnel false",
        "identityagent none",
    }) |want| {
        var found = false;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| {
            if (std.mem.eql(u8, l, want)) found = true;
        }
        if (!found) {
            std.debug.print("ssh -G does not print: {s}\n", .{want});
            return error.TestUnexpectedResult;
        }
    }
    switch (judge(out, .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

/// An option of the command line, whether the check must refuse it, and the reasons it may give.
const Atom = struct {
    args: []const []const u8,
    refused: bool,
};

const atoms = [_]Atom{
    .{ .args = &.{ "-L", "25555:127.0.0.1:22722" }, .refused = false },
    .{ .args = &.{ "-D", "25557" }, .refused = false },
    .{ .args = &.{"-N"}, .refused = false },
    .{ .args = &.{"-T"}, .refused = false },
    .{ .args = &.{"-v"}, .refused = false },
    .{ .args = &.{ "-o", "BatchMode=yes" }, .refused = false },
    .{ .args = &.{ "-o", "ExitOnForwardFailure=yes" }, .refused = false },
    .{ .args = &.{ "-o", "ClearAllForwardings=no" }, .refused = false },
    .{ .args = &.{ "-o", "SendEnv=LC_ALL" }, .refused = false },
    .{ .args = &.{ "-o", "SetEnv=LANG=C" }, .refused = false },
    .{ .args = &.{ "-o", "ServerAliveInterval=15" }, .refused = false },
    .{ .args = &.{"-A"}, .refused = true },
    .{ .args = &.{"-X"}, .refused = true },
    .{ .args = &.{"-Y"}, .refused = true },
    .{ .args = &.{ "-R", "1080" }, .refused = true },
    .{ .args = &.{ "-R", "9999:localhost:22" }, .refused = true },
    .{ .args = &.{ "-w", "1:1" }, .refused = true },
    .{ .args = &.{"-M"}, .refused = true },
    .{ .args = &.{ "-S", "/tmp/silo-m" }, .refused = true },
    .{ .args = &.{ "-o", "ControlMaster=auto" }, .refused = true },
    .{ .args = &.{ "-o", "ControlPath=/tmp/silo-m" }, .refused = true },
    .{ .args = &.{ "-o", "SendEnv=FOO" }, .refused = true },
    .{ .args = &.{ "-o", "SetEnv=FOO=1" }, .refused = true },
    .{ .args = &.{ "-o", "ForwardAgent=yes" }, .refused = true },
    .{ .args = &.{ "-o", "ForwardX11=yes" }, .refused = true },
};

test "model: whatever options are combined, the check refuses exactly when one of them forwards or shares" {
    var prng = std.Random.DefaultPrng.init(0x5110);
    const random = prng.random();
    var td = try testdir.make();
    defer td.remove();
    var refused_runs: usize = 0;
    var allowed_runs: usize = 0;
    for (0..160) |_| {
        var args: [32][]const u8 = undefined;
        var n: usize = 0;
        var model_refused = false;
        const picks = random.uintLessThan(usize, 7);
        for (0..picks) |_| {
            const atom = atoms[random.uintLessThan(usize, atoms.len)];
            for (atom.args) |a| {
                args[n] = a;
                n += 1;
            }
            if (atom.refused) model_refused = true;
        }
        const verdict = try judgeLive(&td, "Host *\n  SendEnv LANG LC_*\n", args[0..n]);
        switch (verdict) {
            .allowed => {
                allowed_runs += 1;
                if (model_refused) {
                    std.debug.print("allowed, but the model refuses: {any}\n", .{args[0..n]});
                    return error.TestUnexpectedResult;
                }
            },
            .refused => |r| {
                refused_runs += 1;
                if (!model_refused) {
                    std.debug.print("refused {t} {s} {s}, but the model allows: {any}\n", .{ r.reason, r.key, r.value, args[0..n] });
                    return error.TestUnexpectedResult;
                }
            },
        }
    }
    // Both sides of the model were exercised.
    try testing.expect(refused_runs > 20);
    try testing.expect(allowed_runs > 20);
}

test "model: no line of text that is not a plain setting is ever allowed, and a bad one among good ones refuses" {
    var prng = std.Random.DefaultPrng.init(0xfeed);
    const random = prng.random();
    const bad_lines = [_][]const u8{
        "forwardagent yes",
        "forwardx11 yes",
        "forwardx11trusted yes",
        "tunnel ethernet",
        "controlmaster auto",
        "controlpath /x",
        "remoteforward 1080 [socks]:0",
        "sendenv AWS_*",
        "setenv A=b",
    };
    const good_lines = [_][]const u8{
        "user me",
        "port 22",
        "localforward 1 [h]:2",
        "dynamicforward 3",
        "sendenv LANG",
        "setenv LC_ALL=C",
        "identityfile ~/.ssh/id_ed25519",
        "clearallforwardings no",
    };
    var buf: [4096]u8 = undefined;
    for (0..300) |_| {
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeAll(plain);
        const bad = random.boolean();
        const extra = random.uintLessThan(usize, 6);
        const bad_at = random.uintLessThan(usize, extra + 1);
        for (0..extra + 1) |i| {
            if (bad and i == bad_at) {
                try w.print("{s}\n", .{bad_lines[random.uintLessThan(usize, bad_lines.len)]});
            } else try w.print("{s}\n", .{good_lines[random.uintLessThan(usize, good_lines.len)]});
        }
        switch (judge(w.buffered(), .{})) {
            .allowed => try testing.expect(!bad),
            .refused => try testing.expect(bad),
        }
    }
}
