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
//! - a `SendEnv` or `SetEnv` of anything beyond `LANG`, `LC_*` and `GIT_PROTOCOL` (git sends it
//!   so that a server speaks protocol 2), which the policy lists as allowed: values of the Mac
//!   would be sent to a computer whose `sshd` accepts them (S5);
//! - the escape command line (`~C`), through which a forward is added in a running session, unless
//!   it is off or the escape character is none;
//! - a way to sign in other than the key (a password, a keyboard prompt the computer writes), a
//!   host key check weaker than `yes`, an agent, delegated credentials, and a proxy command that
//!   is not `silo proxy` of the computer asked for (S2): the entry sets them, and an option on
//!   the command line could turn them back on;
//!
//! A local forward (`-L`) and a dynamic one (`-D`) listen on the Mac and carry nothing of it into
//! the computer, so they pass: an editor and T3 Code need them. The output is read in whole, and
//! a setting that is missing, in the form it should have, is a refusal: the check never allows
//! what it could not read.

const std = @import("std");

/// What the user allows beyond the locale, and which computer the connection is for.
pub const Policy = struct {
    /// Names or patterns of variables that may be sent besides `LANG`, `LC_*` and git's
    /// `GIT_PROTOCOL`, as ssh writes them in `SendEnv`. None unless the user said so.
    extra_env: []const []const u8 = &.{},
    /// The computer `silo proxy` was given: the connection must run the proxy of that computer.
    /// Null for an ssh that only jumped through one, which runs no proxy of Silo's.
    computer: ?u64 = null,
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
    /// `~C` opens a command line in the session, through which a forward is added later.
    escape_commandline,
    password_login,
    keyboard_login,
    login_methods,
    host_key_checking,
    delegated_credentials,
    identity_agent,
    /// The connection does not run `silo proxy` of the computer it was started for.
    other_computer,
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

/// Whether a `SendEnv` pattern or a `SetEnv` name is one that is always sent: the locale (`LANG`,
/// `LC_*`, or one `LC_` variable written out), and `GIT_PROTOCOL`, which git (2.26 and later)
/// sends so that a server speaks protocol version 2. Its value is a version tag.
pub fn isDefaultEnv(name: []const u8) bool {
    if (std.mem.eql(u8, name, "LANG") or std.mem.eql(u8, name, "LC_*") or std.mem.eql(u8, name, "GIT_PROTOCOL")) return true;
    if (!std.mem.startsWith(u8, name, "LC_") or name.len == 3) return false;
    for (name[3..]) |ch| {
        if (!(std.ascii.isUpper(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    }
    return true;
}

/// The most bytes of a pattern the user may allow.
pub const pattern_max = 64;

/// A pattern of `--allow-env`: letters, digits, `_` and the wildcards `*` and `?`, with at least
/// one character that is none of the wildcards, so that it never allows every variable.
pub fn validEnvPattern(s: []const u8) bool {
    if (s.len == 0 or s.len > pattern_max) return false;
    var solid = false;
    for (s) |ch| {
        if (ch == '*' or ch == '?') continue;
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
        solid = true;
    }
    return solid;
}

fn allowedEnv(name: []const u8, policy: Policy) bool {
    if (isDefaultEnv(name)) return true;
    for (policy.extra_env) |e| {
        if (std.mem.eql(u8, e, name)) return true;
    }
    return false;
}

/// The words of a value, split at spaces and tabs that are not inside double quotes. A word keeps
/// its quotes.
const Words = struct {
    rest: []const u8,

    fn next(self: *Words) ?[]const u8 {
        const trimmed = std.mem.trimStart(u8, self.rest, " \t");
        if (trimmed.len == 0) return null;
        var quoted = false;
        var end: usize = 0;
        while (end < trimmed.len) : (end += 1) {
            const ch = trimmed[end];
            if (ch == '"') quoted = !quoted;
            if (!quoted and (ch == ' ' or ch == '\t')) break;
        }
        self.rest = trimmed[end..];
        return trimmed[0..end];
    }
};

fn words(value: []const u8) Words {
    return .{ .rest = value };
}

/// The name of a `SetEnv` word, `NAME=value`, which may be written in quotes whole
/// (`"NAME=a b"`) or around its value (`NAME="a b"`).
fn setName(word: []const u8) ?[]const u8 {
    const w = std.mem.trimStart(u8, word, "\"'");
    const eq = std.mem.indexOfScalar(u8, w, '=') orelse return null;
    return w[0..eq];
}

/// Whether the proxy command `value` runs `proxy <computer>`: a word `proxy` and the id after it.
fn runsProxyOf(value: []const u8, computer: u64) bool {
    var id_buf: [24]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "{d}", .{computer}) catch return false;
    var it = words(value);
    while (it.next()) |word| {
        if (!std.mem.eql(u8, word, "proxy")) continue;
        const given = it.next() orelse return false;
        return std.mem.eql(u8, given, id);
    }
    return false;
}

/// Reads what `ssh -G` printed and says whether the connection may go on.
pub fn judge(output: []const u8, policy: Policy) Verdict {
    var seen_host = false;
    var seen_agent = false;
    var seen_x11 = false;
    var seen_trusted = false;
    var seen_tunnel = false;
    var seen_master = false;
    var seen_proxy = false;
    var seen_password = false;
    var seen_keyboard = false;
    var seen_methods = false;
    var seen_strict = false;
    var seen_gssapi = false;
    var seen_identity_agent = false;
    var fdpass = false;
    var local: u16 = 0;
    var dynamic: u16 = 0;
    var escape_cmd: ?Refusal = null;
    var escape_cmd_off = false;
    var escape_char_seen = false;
    var escape_char_none = false;
    var escape_char_line: []const u8 = "";
    var proxy_command: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const split = std.mem.indexOfAny(u8, line, " \t");
        const key = if (split) |sp| line[0..sp] else line;
        const value = if (split) |sp| std.mem.trim(u8, line[sp..], " \t") else "";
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
        } else if (same(key, "enableescapecommandline")) {
            if (same(value, "no") or same(value, "false")) escape_cmd_off = true else escape_cmd = .{ .reason = .escape_commandline, .key = key, .value = value };
        } else if (same(key, "escapechar")) {
            escape_char_seen = true;
            escape_char_line = value;
            if (same(value, "none")) escape_char_none = true;
        } else if (same(key, "passwordauthentication")) {
            seen_password = true;
            if (!(same(value, "no") or same(value, "false"))) return refuse(.password_login, key, value);
        } else if (same(key, "kbdinteractiveauthentication")) {
            seen_keyboard = true;
            if (!(same(value, "no") or same(value, "false"))) return refuse(.keyboard_login, key, value);
        } else if (same(key, "preferredauthentications")) {
            seen_methods = true;
            if (!same(value, "publickey")) return refuse(.login_methods, key, value);
        } else if (same(key, "stricthostkeychecking")) {
            seen_strict = true;
            if (!(same(value, "yes") or same(value, "true"))) return refuse(.host_key_checking, key, value);
        } else if (same(key, "gssapidelegatecredentials")) {
            seen_gssapi = true;
            if (!(same(value, "no") or same(value, "false"))) return refuse(.delegated_credentials, key, value);
        } else if (same(key, "identityagent")) {
            seen_identity_agent = true;
            if (!same(value, "none")) return refuse(.identity_agent, key, value);
        } else if (same(key, "proxycommand")) {
            proxy_command = value;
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
    if (!seen_password) return refuse(.missing_setting, "passwordauthentication", "");
    if (!seen_keyboard) return refuse(.missing_setting, "kbdinteractiveauthentication", "");
    if (!seen_methods) return refuse(.missing_setting, "preferredauthentications", "");
    if (!seen_strict) return refuse(.missing_setting, "stricthostkeychecking", "");
    if (!seen_gssapi) return refuse(.missing_setting, "gssapidelegatecredentials", "");
    if (!seen_identity_agent) return refuse(.missing_setting, "identityagent", "");
    // The escape command line is off, or no escape character opens it. An ssh that prints no
    // such setting has none to turn off: it has the command line, unless the character is none.
    if (!escape_char_none and !escape_cmd_off) {
        if (escape_cmd) |r| return .{ .refused = r };
        if (!escape_char_seen) return refuse(.missing_setting, "enableescapecommandline", "");
        return refuse(.escape_commandline, "enableescapecommandline", escape_char_line);
    }
    if (policy.computer) |computer| {
        const command = proxy_command orelse return refuse(.other_computer, "proxycommand", "");
        if (!runsProxyOf(command, computer)) return refuse(.other_computer, "proxycommand", command);
    }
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
        .send_env => try w.print("the connection sends the variable {s} to the computer ({s}). Only LANG, LC_* and GIT_PROTOCOL are sent, and what you allow with --allow-env. Remove it from SendEnv.", .{ r.value, r.key }),
        .set_env => try w.print("the connection sets the variable {s} in the computer ({s}). Only LANG, LC_* and GIT_PROTOCOL are set, and what you allow with --allow-env. Remove it from SetEnv.", .{ r.value, r.key }),
        .escape_commandline => try w.print("the connection allows the escape command line ({s} {s}), through which a forward can be added later. Run it with EnableEscapeCommandline no.", .{ r.key, r.value }),
        .password_login, .keyboard_login, .login_methods => try w.print("the connection may sign in with a password or a keyboard prompt the computer writes ({s} {s}). Only the key is used: run it without that option.", .{ r.key, r.value }),
        .host_key_checking => try w.print("the connection does not hold the computer to the host key Silo wrote ({s} {s}). Run it with StrictHostKeyChecking yes.", .{ r.key, r.value }),
        .delegated_credentials, .identity_agent => try w.print("the connection reaches for credentials of the Mac ({s} {s}). Run it with GSSAPIDelegateCredentials no and IdentityAgent none.", .{ r.key, r.value }),
        .other_computer => try w.print("the connection runs the proxy of another computer ({s} {s}).", .{ r.key, r.value }),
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
    \\passwordauthentication no
    \\kbdinteractiveauthentication no
    \\preferredauthentications publickey
    \\stricthostkeychecking true
    \\gssapidelegatecredentials no
    \\identityagent none
    \\enableescapecommandline no
    \\escapechar ~
    \\proxycommand "/usr/local/bin/silo" proxy 1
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
    switch (judge("HostName main\r\n  ForwardAgent   no \nFORWARDX11 no\nforwardx11trusted\tno\nTunnel no\nControlMaster no\nProxyUseFdpass yes\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPreferredAuthentications PUBLICKEY\nStrictHostKeyChecking yes\nGSSAPIDelegateCredentials no\nIdentityAgent none\nEnableEscapeCommandline no\n", .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    try expectRefused(.forward_agent, "hostname main\nForwardAgent YES\n");
}

// What ssh itself prints, run against files that hold what the managed entry holds, and the
// options each tool passes. These are the cases of the task: they hold only if `ssh -G` prints
// the forms `judge` reads.

const testconf = @import("testconf.zig");
const testdir = @import("testdir.zig");
const sys = @import("io").sys;

/// The output of the last live run, which what it returns points into.
var live_out: [32768]u8 = undefined;

/// What `ssh -G` prints for `main`, with `args`, against the user's settings that include the
/// managed entries file, and then hold `after`.
fn liveOutput(td: *testdir.TestDir, after: []const u8, args: []const []const u8) ![]const u8 {
    var path_buf: sys.PathBuf = undefined;
    const cfg = try testconf.write(td, &path_buf, 1, after);
    var argv: [64][]const u8 = undefined;
    argv[0] = "-F";
    argv[1] = cfg;
    for (args, 0..) |a, i| argv[2 + i] = a;
    argv[2 + args.len] = "main";
    return effective.run(testing.allocator, &live_out, "/usr/bin/ssh", argv[0 .. 3 + args.len]);
}

/// The policy `silo proxy` runs with for computer 1.
const policy_one: Policy = .{ .computer = 1 };

fn judgeLive(td: *testdir.TestDir, after: []const u8, args: []const []const u8) !Verdict {
    return judge(try liveOutput(td, after, args), policy_one);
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
    switch (judge(try liveOutput(&td, "Host *\n  SendEnv AWS_*\n", &.{}), .{ .extra_env = &.{"AWS_*"}, .computer = 1 })) {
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
    .{ .args = &.{ "-o", "ServerAliveInterval=15" }, .refused = false },
    .{ .args = &.{ "-o", "SendEnv=GIT_PROTOCOL" }, .refused = false },
    .{ .args = &.{ "-o", "EnableEscapeCommandline=no" }, .refused = false },
    .{ .args = &.{ "-o", "PubkeyAuthentication=yes" }, .refused = false },
    .{ .args = &.{ "-o", "EnableEscapeCommandline=yes" }, .refused = true },
    .{ .args = &.{ "-o", "KbdInteractiveAuthentication=yes" }, .refused = true },
    .{ .args = &.{ "-o", "PasswordAuthentication=yes" }, .refused = true },
    .{ .args = &.{ "-o", "PreferredAuthentications=password" }, .refused = true },
    .{ .args = &.{ "-o", "StrictHostKeyChecking=no" }, .refused = true },
    .{ .args = &.{ "-o", "IdentityAgent=/tmp/agent.sock" }, .refused = true },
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

test "git's SendEnv of GIT_PROTOCOL is allowed beside the locale, and no other variable is" {
    switch (judge(with("sendenv GIT_PROTOCOL\nsetenv GIT_PROTOCOL=version=2\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    try expectRefused(.send_env, with("sendenv GIT_*\n"));
    try expectRefused(.send_env, with("sendenv GIT_PROTOCOL2\n"));
    try expectRefused(.send_env, with("sendenv GIT_SSH_COMMAND\n"));
    try expectRefused(.set_env, with("setenv GIT_DIR=/x\n"));
}

test "live: git over ssh passes with its SendEnv, and a variable the user allowed passes" {
    try expectLive(null, "", &.{ "-o", "SendEnv=GIT_PROTOCOL", "-o", "SendEnv=LANG" });
    var td = try testdir.make();
    defer td.remove();
    switch (judge(try liveOutput(&td, "", &.{ "-o", "SendEnv=AWS_REGION" }), .{ .extra_env = &.{"AWS_REGION"}, .computer = 1 })) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(try liveOutput(&td, "", &.{ "-o", "SendEnv=AWS_SECRET" }), .{ .extra_env = &.{"AWS_REGION"}, .computer = 1 })) {
        .refused => |r| try testing.expectEqual(Reason.send_env, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
}

test "the escape command line must be off, or the escape character none" {
    try expectRefused(.escape_commandline, swap("enableescapecommandline no", "enableescapecommandline yes"));
    // Neither is printed: an ssh that has no such option allows the command line.
    try expectRefused(.missing_setting, swap("enableescapecommandline no\nescapechar ~\n", ""));
    try expectRefused(.escape_commandline, swap("enableescapecommandline no\nescapechar ~\n", "escapechar ~\n"));
    switch (judge(swap("enableescapecommandline no\nescapechar ~\n", "enableescapecommandline yes\nescapechar none\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    switch (judge(swap("enableescapecommandline no\nescapechar ~\n", "escapechar none\n"), .{})) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

test "live: -o EnableEscapeCommandline=yes is refused; no, or EscapeChar none, is allowed" {
    try expectLive(.escape_commandline, "", &.{ "-o", "EnableEscapeCommandline=yes" });
    try expectLive(null, "", &.{ "-o", "EnableEscapeCommandline=no" });
    try expectLive(null, "", &.{ "-o", "EscapeChar=none" });
    try expectLive(null, "", &.{ "-o", "EnableEscapeCommandline=yes", "-e", "none" });
    try expectLive(.escape_commandline, "", &.{ "-e", "%", "-o", "EnableEscapeCommandline=yes" });
}

test "the sign-in settings, the host key check, the agent and the proxy must be the entry's" {
    try expectRefused(.password_login, swap("passwordauthentication no", "passwordauthentication yes"));
    try expectRefused(.keyboard_login, swap("kbdinteractiveauthentication no", "kbdinteractiveauthentication yes"));
    try expectRefused(.login_methods, swap("preferredauthentications publickey", "preferredauthentications keyboard-interactive"));
    try expectRefused(.login_methods, swap("preferredauthentications publickey", "preferredauthentications publickey,password"));
    try expectRefused(.login_methods, swap("preferredauthentications publickey", "preferredauthentications password,publickey"));
    try expectRefused(.host_key_checking, swap("stricthostkeychecking true", "stricthostkeychecking ask"));
    try expectRefused(.host_key_checking, swap("stricthostkeychecking true", "stricthostkeychecking false"));
    try expectRefused(.host_key_checking, swap("stricthostkeychecking true", "stricthostkeychecking accept-new"));
    try expectRefused(.delegated_credentials, swap("gssapidelegatecredentials no", "gssapidelegatecredentials yes"));
    try expectRefused(.identity_agent, swap("identityagent none", "identityagent SSH_AUTH_SOCK"));
    try expectRefused(.identity_agent, swap("identityagent none", "identityagent /tmp/agent.sock"));
    // Each is needed: one left out is refused.
    inline for (.{ "passwordauthentication no\n", "kbdinteractiveauthentication no\n", "preferredauthentications publickey\n", "stricthostkeychecking true\n", "gssapidelegatecredentials no\n", "identityagent none\n" }) |line| {
        switch (judge(swap(line, ""), .{ .computer = 1 })) {
            .refused => |r| try testing.expectEqual(Reason.missing_setting, r.reason),
            .allowed => return error.TestUnexpectedResult,
        }
    }
}

test "the proxy command must run the proxy of the computer asked for" {
    const one: Policy = .{ .computer = 1 };
    switch (judge(plain, one)) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
    inline for (.{
        "proxycommand \"/usr/local/bin/silo\" proxy 2",
        "proxycommand \"/usr/local/bin/silo\" proxy 12",
        "proxycommand \"/usr/local/bin/silo\" proxy 10",
        "proxycommand nc %h %p",
        "proxycommand \"/usr/local/bin/silo\" proxy",
        "proxycommand \"/usr/local/bin/silo\" proxy x 1",
        "proxycommand \"/usr/local/bin/silo\" proxyy 1",
    }) |line| {
        switch (judge(swap("proxycommand \"/usr/local/bin/silo\" proxy 1", line), one)) {
            .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
            .allowed => return error.TestUnexpectedResult,
        }
    }
    // No proxy command at all: not an entry of Silo's.
    switch (judge(swap("proxycommand \"/usr/local/bin/silo\" proxy 1\n", ""), one)) {
        .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
    // After the id come the flags of the entry.
    switch (judge(swap("proxy 1", "proxy 1 --data \"/Users/me/Library/Application Support/Silo\" --allow-env AWS_REGION"), one)) {
        .allowed => {},
        .refused => return error.TestUnexpectedResult,
    }
}

test "live: sign-in options of the command line, and another computer's entry, are refused" {
    try expectLive(.keyboard_login, "", &.{ "-o", "KbdInteractiveAuthentication=yes" });
    try expectLive(.password_login, "", &.{ "-o", "PasswordAuthentication=yes" });
    try expectLive(.login_methods, "", &.{ "-o", "PreferredAuthentications=keyboard-interactive" });
    try expectLive(.host_key_checking, "", &.{ "-o", "StrictHostKeyChecking=no" });
    try expectLive(.identity_agent, "", &.{ "-o", "IdentityAgent=/tmp/agent.sock" });
    try expectLive(.delegated_credentials, "", &.{ "-o", "GSSAPIDelegateCredentials=yes" });
    // The entry is computer 1's: a proxy that was given computer 2 is refused.
    var td = try testdir.make();
    defer td.remove();
    switch (judge(try liveOutput(&td, "", &.{}), .{ .computer = 2 })) {
        .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
    // A command line that swaps the proxy for another is refused for the same reason.
    switch (try judgeLive(&td, "", &.{ "-o", "ProxyCommand=nc %h %p" })) {
        .refused => |r| try testing.expectEqual(Reason.other_computer, r.reason),
        .allowed => return error.TestUnexpectedResult,
    }
}

test "a quoted SetEnv value is read whole, and its name is what stands before the equals sign" {
    inline for (.{
        "setenv LANG=\"a b\"\n",
        "setenv \"LANG=a b\"\n",
        "setenv LC_ALL=\"x  y\" GIT_PROTOCOL=version=2\n",
        "setenv LANG=\"a=b c\"\n",
    }) |line| {
        switch (judge(with(line), .{})) {
            .allowed => {},
            .refused => return error.TestUnexpectedResult,
        }
    }
    // What a quoted value holds is no name: a variable named in it is not set by it, and the one
    // that follows the quotes is still read.
    inline for (.{
        .{ "setenv AWS_X=\"LANG=a b\"\n", "AWS_X" },
        .{ "setenv LANG=\"a b\" AWS_X=1\n", "AWS_X" },
        .{ "setenv \"AWS_X=LANG\"\n", "AWS_X" },
        .{ "setenv LANG=\"a AWS_X=1\" TOKEN=2\n", "TOKEN" },
    }) |case| {
        switch (judge(with(case[0]), .{})) {
            .refused => |r| {
                try testing.expectEqual(Reason.set_env, r.reason);
                try testing.expectEqualStrings(case[1], r.value);
            },
            .allowed => return error.TestUnexpectedResult,
        }
    }
}

test "an env pattern of the user is letters, digits, underscores and wildcards, and never only wildcards" {
    for ([_][]const u8{ "AWS_REGION", "GH_*", "X?", "a1_B2", "*X" }) |ok| try testing.expect(validEnvPattern(ok));
    for ([_][]const u8{ "", "*", "**", "?*", "A B", "-A", "A\nB", "a'b", "A=b", "A,B", "!A", "é" }) |bad| try testing.expect(!validEnvPattern(bad));
    try testing.expect(!validEnvPattern(&@as([pattern_max + 1]u8, @splat('A'))));
}
