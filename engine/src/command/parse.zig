//! Reads the command line against the table (`table.zig`): the flags every command takes, a
//! group and an action, then the action's arguments in their places and its flags. Every value
//! is checked here, against what the table says it takes, before anything reaches the engine.
//!
//! A flag is written `--name value` or `--name=value`. Groups, actions, flags and words of a
//! choice are written with `_` as the protocol names them, and `-` is read as `_`: `ssh-info` is
//! `ssh_info`, `--value-stdin` is `--value_stdin`. After `--`, every word is an argument.
//!
//! A secret's value is never read from the command line, where other programs and the shell's
//! history can read it: a flag that would carry one is refused, its text and the word after it
//! are never repeated, and no word given to `secrets add` is repeated in an error.

const std = @import("std");
const engine = @import("engine");
const table = @import("table.zig");
const time = @import("time.zig");
const ssh = @import("ssh");

const api = engine.api;
const Action = table.Action;
const Param = table.Param;
const Spec = table.Spec;

/// The most parameters an action has.
pub const params_max = blk: {
    var n: usize = 0;
    for (table.specs) |s| n = @max(n, s.params.len);
    break :blk n;
};

/// The most values a list takes.
pub const most_max = blk: {
    var n: usize = 0;
    for (table.specs) |s| for (s.params) |p| {
        n = @max(n, p.most);
    };
    break :blk n;
};

/// A value given, as its parameter takes it.
pub const Given = union(enum) {
    text: []const u8,
    number: u64,
    time: i64,
    /// The place of the word among the choice's words.
    word: u8,
    on,
};

/// The values given to one parameter, in their order.
pub const Slot = struct {
    values: [most_max]Given = undefined,
    len: u8 = 0,

    fn given(self: *const Slot) []const Given {
        return self.values[0..self.len];
    }
};

/// What the command line asks for, when it reads.
pub const Parsed = struct {
    action: Action,
    /// The values of each parameter of the action, in the table's order.
    slots: [params_max]Slot,

    /// The place of the parameter `name` of `action`; a name the table does not give the
    /// action does not compile.
    fn indexOf(comptime action: Action, comptime name: []const u8) usize {
        const at = comptime blk: {
            for (table.specOf(action).params, 0..) |p, i| {
                if (std.mem.eql(u8, p.name, name)) break :blk i;
            }
            @compileError(@tagName(action) ++ " has no parameter " ++ name);
        };
        return at;
    }

    fn paramOf(comptime action: Action, comptime name: []const u8) Param {
        return comptime table.specOf(action).params[indexOf(action, name)];
    }

    fn slot(self: *const Parsed, comptime action: Action, comptime name: []const u8) *const Slot {
        std.debug.assert(self.action == action);
        return &self.slots[indexOf(action, name)];
    }

    /// Whether the parameter was given.
    pub fn has(self: *const Parsed, comptime action: Action, comptime name: []const u8) bool {
        return self.slot(action, name).len > 0;
    }

    /// The number of an id, a number or a file descriptor that is always given, or stands for
    /// its default when left out.
    pub fn number(self: *const Parsed, comptime action: Action, comptime name: []const u8) u64 {
        const p = comptime paramOf(action, name);
        comptime requireReader(p, .number, .given);
        const s = self.slot(action, name);
        const default = comptime if (p.default) |d| (wholeNumber(d) orelse @compileError("the default of " ++ name ++ " is no number")) else null;
        if (default) |d| {
            if (s.len == 0) return d;
        }
        return s.values[0].number;
    }

    /// The number of an id, a number or a file descriptor, or null when it was not given.
    pub fn optNumber(self: *const Parsed, comptime action: Action, comptime name: []const u8) ?u64 {
        comptime requireReader(paramOf(action, name), .number, .optional);
        const s = self.slot(action, name);
        return if (s.len == 0) null else s.values[0].number;
    }

    /// Text or a path that is always given, or stands for its default when left out.
    pub fn text(self: *const Parsed, comptime action: Action, comptime name: []const u8) []const u8 {
        const p = comptime paramOf(action, name);
        comptime requireReader(p, .text, .given);
        const s = self.slot(action, name);
        if (comptime p.default) |d| {
            if (s.len == 0) return d;
        }
        return s.values[0].text;
    }

    pub fn optText(self: *const Parsed, comptime action: Action, comptime name: []const u8) ?[]const u8 {
        comptime requireReader(paramOf(action, name), .text, .optional);
        const s = self.slot(action, name);
        return if (s.len == 0) null else s.values[0].text;
    }

    /// Every text given to a list, in order.
    pub fn texts(self: *const Parsed, comptime action: Action, comptime name: []const u8, out: *[most_max][]const u8) []const []const u8 {
        comptime requireReader(paramOf(action, name), .text, .list);
        const s = self.slot(action, name);
        for (s.given(), 0..) |g, i| out[i] = g.text;
        return out[0..s.len];
    }

    pub fn optTime(self: *const Parsed, comptime action: Action, comptime name: []const u8) ?i64 {
        comptime requireReader(paramOf(action, name), .time, .optional);
        const s = self.slot(action, name);
        return if (s.len == 0) null else s.values[0].time;
    }

    /// Whether a flag that takes nothing was given.
    pub fn isOn(self: *const Parsed, comptime action: Action, comptime name: []const u8) bool {
        comptime requireReader(paramOf(action, name), .on, .optional);
        return self.slot(action, name).len > 0;
    }

    /// The word given to a choice of the words of `E`, always given or standing for its default
    /// when left out.
    pub fn choice(self: *const Parsed, comptime action: Action, comptime name: []const u8, comptime E: type) E {
        const p = comptime paramOf(action, name);
        comptime requireReader(p, .word, .given);
        comptime requireWords(p, E);
        const s = self.slot(action, name);
        if (comptime p.default) |d| {
            const default = comptime blk: {
                @setEvalBranchQuota(100_000);
                break :blk std.meta.stringToEnum(E, d) orelse @compileError("the default of " ++ name ++ " is none of its words");
            };
            if (s.len == 0) return default;
        }
        return std.enums.values(E)[s.values[0].word];
    }

    /// Every word given to a list of the words of `E`, in order.
    pub fn choices(self: *const Parsed, comptime action: Action, comptime name: []const u8, comptime E: type, out: *[most_max]E) []const E {
        comptime requireReader(paramOf(action, name), .word, .list);
        comptime requireWords(paramOf(action, name), E);
        const s = self.slot(action, name);
        for (s.given(), 0..) |g, i| out[i] = std.enums.values(E)[g.word];
        return out[0..s.len];
    }
};

/// What a reader reads: a number, a text, a time, a word of a choice, or a flag that is on.
const Reads = enum { number, text, time, word, on };

/// How a reader takes a parameter: one that is always given, or has a default; one that may be
/// left out, with no default, and reads as null; or a list.
const Presence = enum { given, optional, list };

/// Checks, when the command compiles, that the parameter `p` is read by a reader of what it
/// takes, and of how it is given.
fn requireReader(comptime p: Param, comptime reads: Reads, comptime presence: Presence) void {
    const takes: Reads = switch (p.value) {
        .id, .number, .fd => .number,
        .text, .path => .text,
        .time => .time,
        .choice => .word,
        .on => .on,
    };
    if (takes != reads) @compileError(p.name ++ " is not read this way");
    switch (presence) {
        .given => if (p.most != 1 or !(p.required or p.default != null)) @compileError(p.name ++ " may be left out: read it with its optional reader"),
        .optional => if (p.most != 1 or p.required or p.default != null) @compileError(p.name ++ " is always given: read it with its reader of a given value"),
        .list => if (p.most < 2) @compileError(p.name ++ " is no list"),
    }
}

fn requireWords(comptime p: Param, comptime E: type) void {
    const ws = switch (p.value) {
        .choice => |w| w,
        .id, .text, .number, .time, .path, .fd, .on => @compileError(p.name ++ " is not a choice"),
    };
    const names = std.meta.fieldNames(E);
    if (ws.len != names.len) @compileError(p.name ++ " is not a choice of " ++ @typeName(E));
    for (ws, names) |a, b| {
        if (!std.mem.eql(u8, a, b)) @compileError(p.name ++ " is not a choice of " ++ @typeName(E));
    }
}

/// How far the command line was read: the group and the action named, if any.
pub const Scope = struct {
    group: ?api.Group = null,
    action: ?Action = null,
};

/// What is wrong with a command line. A text it holds is a word of the command line.
pub const Problem = union(enum) {
    no_group,
    unknown_group: []const u8,
    no_action,
    unknown_action: []const u8,
    /// A flag no action takes, or that this action does not take; or an action's flag before
    /// the action.
    unknown_flag: []const u8,
    /// A flag that would carry a secret's value on the command line.
    secret_value_flag,
    /// A flag of every command given a value it does not take, or none when it needs one.
    global_value: []const u8,
    missing: *const Param,
    extra_argument: []const u8,
    no_value: *const Param,
    takes_no_value: *const Param,
    bad_value: struct { param: *const Param, given: []const u8 },
    /// A text the command line gives in its place that the engine's validation refuses whatever
    /// its state: no wrong command line, but a refusal by the engine's name, found before
    /// anything is sent.
    refused_value: struct { param: *const Param, given: []const u8, code: api.ErrorCode },
    too_many: *const Param,
    exclusive: [2]*const Param,
    /// Neither of an action's forms is given whole, or more than one is.
    form,
    /// A word of a choice given without the parameter it needs: `receipts export --format
    /// bundle` with no `--dest-path`.
    needs: *const table.Needs,
    /// An input the engine's own validation refuses, found before anything is sent.
    invalid: api.ErrorCode,
    /// `--value-fd` names a file descriptor that is not open.
    closed_fd: u64,
    /// `--value-stdin`, and standard input is not open.
    closed_stdin,
    /// The directory a `--dest-path` names does not exist: the path, as it was given.
    no_such_dir: []const u8,
    /// A `--dest-path`, made absolute, is longer than a path the engine takes.
    path_too_long,
    /// `silo proxy` is given anything but one computer id, with or without `--data`.
    proxy_usage,
};

pub const Usage = struct {
    scope: Scope,
    problem: Problem,

    /// The engine's name for the refusal, when the command line is right and its input is what
    /// the engine refuses; null when the command line itself is wrong.
    pub fn refusal(self: *const Usage) ?api.ErrorCode {
        return switch (self.problem) {
            .invalid => |code| code,
            .refused_value => |r| r.code,
            .no_group, .unknown_group, .no_action, .unknown_action, .unknown_flag, .secret_value_flag, .global_value => null,
            .missing, .extra_argument, .no_value, .takes_no_value, .bad_value, .too_many, .exclusive, .form => null,
            .needs, .closed_fd, .closed_stdin, .no_such_dir, .path_too_long, .proxy_usage => null,
        };
    }
};

pub const What = union(enum) {
    run: Parsed,
    help: Scope,
    version,
    llms,
    schema: Scope,
    usage: Usage,
    /// `silo proxy <computer>`, the `ProxyCommand` of the SSH entries: not an action of the API.
    proxy: ProxyArgs,
};

/// The most `--allow-env` patterns `silo proxy` takes.
pub const allow_env_max = 8;

/// What `silo proxy` is given.
pub const ProxyArgs = struct {
    computer: u64,
    allow_env: [allow_env_max][]const u8 = undefined,
    allow_env_len: u8 = 0,

    /// The variables the user allowed, beyond the locale and git's protocol.
    pub fn allowed(self: *const ProxyArgs) []const []const u8 {
        return self.allow_env[0..self.allow_env_len];
    }
};

pub const Request = struct {
    /// Whether `--json` was given, as a flag and not as another flag's value: then every way the
    /// command line is refused is said as JSON too.
    json: bool,
    /// The data directory `--data` gives.
    data: ?[]const u8,
    what: What,
};

/// Whether two names are the same, `-` and `_` being read alike.
pub fn sameName(given: []const u8, name: []const u8) bool {
    if (given.len != name.len) return false;
    for (given, name) |a, b| {
        if (a == b) continue;
        if ((a == '-' or a == '_') and (b == '-' or b == '_')) continue;
        return false;
    }
    return true;
}

const Global = enum { data, json, help, version, llms, schema };

fn isFlag(a: []const u8) bool {
    return a.len >= 2 and a[0] == '-';
}

/// A flag's name, without its dashes, and the value written after `=`.
fn splitFlag(a: []const u8) struct { []const u8, ?[]const u8 } {
    if (std.mem.eql(u8, a, "-h")) return .{ "help", null };
    const body = if (std.mem.startsWith(u8, a, "--")) a[2..] else a[1..];
    const eq = std.mem.indexOfScalar(u8, body, '=') orelse return .{ body, null };
    return .{ body[0..eq], body[eq + 1 ..] };
}

fn globalOf(name: []const u8) ?Global {
    for (std.enums.values(Global)) |g| {
        if (sameName(name, @tagName(g))) return g;
    }
    return null;
}

fn groupNamed(word: []const u8) ?api.Group {
    for (std.enums.values(api.Group)) |g| {
        if (sameName(word, @tagName(g))) return g;
    }
    return null;
}

fn actionNamed(group: api.Group, word: []const u8) ?Action {
    for (std.enums.values(Action)) |a| {
        if (table.groupOf(a) != group) continue;
        if (sameName(word, table.nameOf(a))) return a;
    }
    return null;
}

fn flagNamed(s: *const Spec, name: []const u8) ?usize {
    for (s.params, 0..) |*p, i| {
        if (p.flag and sameName(name, p.name)) return i;
    }
    return null;
}

/// The place in the table of the `n`-th argument of an action.
fn argumentAt(s: *const Spec, n: usize) ?usize {
    var seen: usize = 0;
    for (s.params, 0..) |*p, i| {
        if (p.flag) continue;
        if (seen == n) return i;
        seen += 1;
    }
    return null;
}

/// The number written in `s`: ASCII digits only, no sign, no space, at most `u64`.
pub fn wholeNumber(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var n: u64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = std.math.mul(u64, n, 10) catch |err| switch (err) {
            error.Overflow => return null,
        };
        n = std.math.add(u64, n, ch - '0') catch |err| switch (err) {
            error.Overflow => return null,
        };
    }
    return n;
}

/// Whether `raw`, given to the parameter `p`, is a text the engine's validation refuses: a
/// text held to a rule that breaks it, or whose length the engine does not take.
fn refusedText(p: *const Param, raw: []const u8) bool {
    return switch (p.value) {
        .text => switch (p.rule) {
            .any => false,
            .computer_name, .secret_name, .env_var, .label, .host => convert(p, raw) == null,
        },
        .id, .choice, .number, .time, .path, .fd, .on => false,
    };
}

/// `raw` as the parameter `p` takes it, or null when it is not a value of it.
pub fn convert(p: *const Param, raw: []const u8) ?Given {
    switch (p.value) {
        .id => {
            const n = wholeNumber(raw) orelse return null;
            return if (n >= 1) .{ .number = n } else null;
        },
        .text => |max| return if (raw.len >= 1 and raw.len <= max and p.rule.valid(raw)) .{ .text = raw } else null,
        .choice => |ws| {
            for (ws, 0..) |w, i| {
                if (sameName(raw, w)) return .{ .word = @intCast(i) };
            }
            return null;
        },
        .number => |r| {
            const n = wholeNumber(raw) orelse return null;
            return if (n >= r.min and n <= r.max) .{ .number = n } else null;
        },
        .time => return if (time.parse(raw)) |t| .{ .time = t } else null,
        .path => return if (raw.len >= 1 and raw.len <= api.Path.capacity) .{ .text = raw } else null,
        .fd => {
            const n = wholeNumber(raw) orelse return null;
            return if (n <= std.math.maxInt(i32)) .{ .number = n } else null;
        },
        .on => return .on,
    }
}

/// `silo proxy <computer> [--data <dir>] [--allow-env <pattern>]...`, the arguments after
/// `proxy`. `--help` is the help of the command as a whole.
fn parseProxy(args: []const []const u8) Request {
    var req: Request = .{ .json = false, .data = null, .what = .version };
    var computer: ?u64 = null;
    var given: ProxyArgs = .{ .computer = 0 };
    var bad = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help")) return withWhat(req, .{ .help = .{} });
        if (std.mem.eql(u8, a, "--allow-env") or std.mem.startsWith(u8, a, "--allow-env=")) {
            const value = if (std.mem.startsWith(u8, a, "--allow-env=")) a["--allow-env=".len..] else blk: {
                if (i + 1 == args.len) break :blk "";
                i += 1;
                break :blk args[i];
            };
            if (!ssh.guard.validEnvPattern(value) or given.allow_env_len == allow_env_max) {
                bad = true;
            } else {
                given.allow_env[given.allow_env_len] = value;
                given.allow_env_len += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, a, "--data") or std.mem.startsWith(u8, a, "--data=")) {
            const value = if (std.mem.startsWith(u8, a, "--data=")) a["--data=".len..] else blk: {
                if (i + 1 == args.len) break :blk "";
                i += 1;
                break :blk args[i];
            };
            if (value.len == 0 or req.data != null) bad = true else req.data = value;
            continue;
        }
        const n = wholeNumber(a) orelse {
            bad = true;
            continue;
        };
        if (n < 1 or computer != null) bad = true else computer = n;
    }
    const id = computer orelse return withWhat(req, .{ .usage = .{ .scope = .{}, .problem = .proxy_usage } });
    if (bad) return withWhat(req, .{ .usage = .{ .scope = .{}, .problem = .proxy_usage } });
    given.computer = id;
    return withWhat(req, .{ .proxy = given });
}

/// Reads the command line, without the program's name.
pub fn parse(args: []const []const u8) Request {
    if (args.len > 0 and std.mem.eql(u8, args[0], "proxy")) return parseProxy(args[1..]);
    var req: Request = .{ .json = false, .data = null, .what = .version };
    var help = false;
    var llms = false;
    var version = false;
    var schema = false;
    var scope: Scope = .{};
    var spec: ?*const Spec = null;
    var parsed: Parsed = .{ .action = .engine_status, .slots = @splat(.{}) };
    var arguments: usize = 0;
    var only_arguments = false;
    var problem: ?Problem = null;
    // A text the engine refuses is said only when the command line is right otherwise: a wrong
    // command line comes first.
    var refusal: ?Problem = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!only_arguments and std.mem.eql(u8, a, "--")) {
            only_arguments = true;
            continue;
        }
        if (!only_arguments and isFlag(a)) {
            const name, const inline_value = splitFlag(a);
            if (globalOf(name)) |g| {
                switch (g) {
                    .data => {
                        const value = inline_value orelse blk: {
                            if (i + 1 == args.len) break :blk null;
                            i += 1;
                            break :blk args[i];
                        };
                        if (value) |v| {
                            if (v.len > 0) req.data = v else problem = problem orelse .{ .global_value = "data" };
                        } else problem = problem orelse .{ .global_value = "data" };
                    },
                    .json, .help, .version, .llms, .schema => {
                        if (inline_value != null) problem = problem orelse .{ .global_value = @tagName(g) };
                        switch (g) {
                            .help => help = true,
                            .version => version = true,
                            .llms => llms = true,
                            .schema => schema = true,
                            // Read where it stands, so a flag's value is never taken for it.
                            .json => req.json = true,
                            .data => {},
                        }
                    },
                }
                continue;
            }
            // After the first problem, only the flags of every command are read.
            if (problem != null) continue;
            if (sameName(name, "value")) {
                problem = .secret_value_flag;
                // The word after it may be the value itself: it is passed over, never read.
                if (inline_value == null) i += 1;
                continue;
            }
            // An unknown flag is said as it was written, but its value.
            const written = a[0 .. std.mem.indexOfScalar(u8, a, '=') orelse a.len];
            const s = spec orelse {
                problem = .{ .unknown_flag = written };
                continue;
            };
            const at = flagNamed(s, name) orelse {
                problem = .{ .unknown_flag = written };
                continue;
            };
            const p = &s.params[at];
            const value: Given = switch (p.value) {
                .on => if (inline_value != null) {
                    problem = .{ .takes_no_value = p };
                    continue;
                } else .on,
                .id, .text, .choice, .number, .time, .path, .fd => blk: {
                    const raw = inline_value orelse raw: {
                        if (i + 1 == args.len) {
                            problem = .{ .no_value = p };
                            break :blk .on;
                        }
                        i += 1;
                        break :raw args[i];
                    };
                    if (refusedText(p, raw)) {
                        refusal = refusal orelse .{ .refused_value = .{ .param = p, .given = raw, .code = p.rule.refusal() } };
                        break :blk .{ .text = raw };
                    }
                    break :blk convert(p, raw) orelse {
                        problem = .{ .bad_value = .{ .param = p, .given = raw } };
                        continue;
                    };
                },
            };
            if (problem != null) continue;
            const slot = &parsed.slots[at];
            if (slot.len == p.most) {
                problem = .{ .too_many = p };
                continue;
            }
            const distinct = switch (p.rule) {
                .host => p.most > 1,
                .any, .computer_name, .secret_name, .env_var, .label => false,
            };
            if (distinct) {
                for (slot.values[0..slot.len]) |earlier| {
                    if (std.mem.eql(u8, earlier.text, value.text)) {
                        refusal = refusal orelse .{ .invalid = .invalid_input };
                        break;
                    }
                }
            }
            slot.values[slot.len] = value;
            slot.len += 1;
            continue;
        }
        if (problem != null) continue;
        // A word in its place: the group, the action, then the action's arguments.
        if (scope.group == null) {
            scope.group = groupNamed(a) orelse {
                problem = .{ .unknown_group = a };
                continue;
            };
            continue;
        }
        if (scope.action == null) {
            const action = actionNamed(scope.group.?, a) orelse {
                problem = .{ .unknown_action = a };
                continue;
            };
            scope.action = action;
            spec = table.specOf(action);
            parsed.action = action;
            continue;
        }
        const s = spec.?;
        const at = argumentAt(s, arguments) orelse {
            problem = .{ .extra_argument = a };
            continue;
        };
        arguments += 1;
        const p = &s.params[at];
        const value: Given = if (refusedText(p, a)) blk: {
            refusal = refusal orelse .{ .refused_value = .{ .param = p, .given = a, .code = p.rule.refusal() } };
            break :blk .{ .text = a };
        } else convert(p, a) orelse {
            problem = .{ .bad_value = .{ .param = p, .given = a } };
            continue;
        };
        parsed.slots[at].values[0] = value;
        parsed.slots[at].len = 1;
    }

    if (help) return withWhat(req, .{ .help = scope });
    if (llms) return withWhat(req, .llms);
    if (version) return withWhat(req, .version);
    if (problem) |p| return withWhat(req, .{ .usage = .{ .scope = scope, .problem = p } });
    if (schema) return withWhat(req, .{ .schema = scope });
    const s = spec orelse return withWhat(req, .{ .usage = .{ .scope = scope, .problem = if (scope.group == null) .no_group else .no_action } });
    if (check(s, &parsed)) |p| return withWhat(req, .{ .usage = .{ .scope = scope, .problem = p } });
    if (refusal) |p| return withWhat(req, .{ .usage = .{ .scope = scope, .problem = p } });
    return withWhat(req, .{ .run = parsed });
}

fn withWhat(req: Request, what: What) Request {
    var out = req;
    out.what = what;
    return out;
}

/// What the action needs of its parameters as a whole, in this order: each required one given;
/// one of its forms given whole, and nothing of the others; at most one of a set that excludes
/// the others; and what a word of a choice needs. No parameter of a form is required: the table
/// holds it so.
fn check(s: *const Spec, parsed: *const Parsed) ?Problem {
    for (s.params, 0..) |*p, i| {
        if (p.required and parsed.slots[i].len == 0) return .{ .missing = p };
    }
    if (s.forms.len > 0) {
        var whole: usize = 0;
        for (s.forms) |form| {
            var all = true;
            for (form) |name| {
                if (!givenNamed(s, parsed, name)) all = false;
            }
            if (all) whole += 1;
        }
        if (whole != 1) return .form;
        // Nothing of a form that is not the one given whole.
        for (s.forms) |form| {
            var all = true;
            var any = false;
            for (form) |name| {
                if (givenNamed(s, parsed, name)) any = true else all = false;
            }
            if (any and !all) return .form;
        }
    }
    var first: ?*const Param = null;
    for (s.exclusive) |name| {
        for (s.params, 0..) |*p, i| {
            if (!std.mem.eql(u8, p.name, name) or parsed.slots[i].len == 0) continue;
            if (first) |f| return .{ .exclusive = .{ f, p } };
            first = p;
        }
    }
    for (s.needs) |*n| {
        const chosen = chosenWord(s, parsed, n.choice) orelse continue;
        if (!std.mem.eql(u8, chosen, n.word)) continue;
        if (!givenNamed(s, parsed, n.needs)) return .{ .needs = n };
    }
    return null;
}

/// The word given to the choice `name`, or its default when it is not given; null when it has
/// neither. The table holds that `name` is a choice.
fn chosenWord(s: *const Spec, parsed: *const Parsed, name: []const u8) ?[]const u8 {
    for (s.params, 0..) |*p, i| {
        if (!std.mem.eql(u8, p.name, name)) continue;
        const words = switch (p.value) {
            .choice => |ws| ws,
            .id, .text, .number, .time, .path, .fd, .on => return null,
        };
        return if (parsed.slots[i].len > 0) words[parsed.slots[i].values[0].word] else p.default;
    }
    return null;
}

fn givenNamed(s: *const Spec, parsed: *const Parsed, name: []const u8) bool {
    for (s.params, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, name)) return parsed.slots[i].len > 0;
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn run(args: []const []const u8) !Parsed {
    const req = parse(args);
    return switch (req.what) {
        .run => |p| p,
        .help, .version, .llms, .schema, .usage, .proxy => error.TestUnexpectedResult,
    };
}

fn problemOf(args: []const []const u8) !Problem {
    return switch (parse(args).what) {
        .usage => |u| u.problem,
        .run, .help, .version, .llms, .schema, .proxy => error.TestUnexpectedResult,
    };
}

test "a group, an action, its arguments in their places and its flags" {
    const p = try run(&.{ "computers", "setup", "main", "limited" });
    try testing.expectEqual(Action.computers_setup, p.action);
    try testing.expectEqualStrings("main", p.text(.computers_setup, "name"));
    try testing.expectEqual(api.NetworkMode.limited, p.choice(.computers_setup, "network_mode", api.NetworkMode));

    // `-` is read as `_`, and a flag's value comes after it or after `=`.
    const q = try run(&.{ "--json", "record", "query", "3", "--kind", "file-change", "--kind=report", "--is", "fact", "--limit=5", "--since", "2026-11-30T09:00:00Z" });
    try testing.expectEqual(@as(?u64, 3), q.optNumber(.record_query, "computer"));
    // Without a computer, the engine's own record.
    try testing.expectEqual(@as(?u64, null), (try run(&.{ "record", "query" })).optNumber(.record_query, "computer"));
    try testing.expectEqual(@as(?u64, null), (try run(&.{ "record", "verify" })).optNumber(.record_verify, "computer"));
    var kinds: [most_max]api.RecordKind = undefined;
    try testing.expectEqualSlices(api.RecordKind, &.{ .file_change, .report }, q.choices(.record_query, "kind", api.RecordKind, &kinds));
    try testing.expectEqual(api.RecordIs.fact, q.choice(.record_query, "is", api.RecordIs));
    try testing.expectEqual(@as(?u64, 5), q.optNumber(.record_query, "limit"));
    try testing.expectEqual(@as(?u64, null), q.optNumber(.record_query, "after"));
    try testing.expect(q.optTime(.record_query, "since") != null);
    try testing.expect(parse(&.{ "record", "query", "3", "--json" }).json);

    // A default stands for a flag left out.
    const r = try run(&.{ "record", "query", "3" });
    try testing.expectEqual(api.RecordIs.all, r.choice(.record_query, "is", api.RecordIs));
    const e = try run(&.{ "receipts", "export", "2", "--include-record" });
    try testing.expectEqual(api.ExportFormat.markdown, e.choice(.receipts_export, "format", api.ExportFormat));
    try testing.expect(e.isOn(.receipts_export, "include_record"));
    try testing.expect(!e.isOn(.receipts_export, "include_diffs"));

    // The actions' names, as the protocol writes them or with `-`.
    try testing.expectEqual(Action.computers_ssh_info, (try run(&.{ "computers", "ssh_info", "1" })).action);
    try testing.expectEqual(Action.computers_ssh_info, (try run(&.{ "computers", "ssh-info", "1" })).action);
    try testing.expectEqual(Action.links_list_pending, (try run(&.{ "links", "list-pending" })).action);

    // `--data`, and the last one given wins, as for `silo-engine`.
    const d = parse(&.{ "--data", "/a", "engine", "status", "--data=/b" });
    try testing.expectEqualStrings("/b", d.data.?);
}

test "a list takes as many values as the table says, and no more" {
    var hosts: [most_max][]const u8 = undefined;
    const p = try run(&.{ "secrets", "add", "gh", "--host", "api.github.com", "--host", "uploads.github.com", "--value-stdin" });
    try testing.expectEqual(@as(usize, 2), p.texts(.secrets_add, "host", &hosts).len);
    var nine: [32][]const u8 = undefined;
    nine[0] = "secrets";
    nine[1] = "add";
    nine[2] = "gh";
    for (0..api.secret_hosts_max + 1) |k| {
        nine[3 + 2 * k] = "--host";
        nine[4 + 2 * k] = "a.example.com";
    }
    try testing.expect(std.meta.activeTag(try problemOf(nine[0 .. 3 + 2 * (api.secret_hosts_max + 1)])) == .too_many);
}

test "wrong command lines are refused, each by what is wrong" {
    const cases = [_]struct { args: []const []const u8, want: std.meta.Tag(Problem) }{
        .{ .args = &.{}, .want = .no_group },
        .{ .args = &.{"nothing"}, .want = .unknown_group },
        .{ .args = &.{"computers"}, .want = .no_action },
        .{ .args = &.{ "computers", "explode" }, .want = .unknown_action },
        .{ .args = &.{ "computers", "get" }, .want = .missing },
        .{ .args = &.{ "computers", "get", "1", "2" }, .want = .extra_argument },
        .{ .args = &.{ "computers", "get", "0" }, .want = .bad_value },
        .{ .args = &.{ "computers", "get", "x1" }, .want = .bad_value },
        .{ .args = &.{ "computers", "get", "18446744073709551616" }, .want = .bad_value },
        .{ .args = &.{ "computers", "setup", "main", "wide" }, .want = .bad_value },
        .{ .args = &.{ "computers", "setup", "a-name-longer-than-thirty-two-bytes", "open" }, .want = .refused_value },
        .{ .args = &.{ "computers", "list", "--verbose" }, .want = .unknown_flag },
        .{ .args = &.{ "--label", "x", "checkpoints", "create", "1" }, .want = .unknown_flag },
        .{ .args = &.{ "checkpoints", "create", "1", "--label" }, .want = .no_value },
        .{ .args = &.{ "checkpoints", "create", "1", "--label", "a", "--label", "b" }, .want = .too_many },
        .{ .args = &.{ "receipts", "export", "2", "--include-record=yes" }, .want = .takes_no_value },
        .{ .args = &.{ "record", "query", "1", "--since", "yesterday" }, .want = .bad_value },
        .{ .args = &.{ "record", "query", "1", "--limit", "-1" }, .want = .bad_value },
        .{ .args = &.{ "ports", "open", "1", "0", "oneshot_callback" }, .want = .bad_value },
        .{ .args = &.{ "ports", "open", "1", "65536", "oneshot_callback" }, .want = .bad_value },
        .{ .args = &.{ "secrets", "add", "gh" }, .want = .missing },
        .{ .args = &.{ "secrets", "add", "gh", "--host", "a.com", "--value-stdin", "--value-fd", "3" }, .want = .exclusive },
        .{ .args = &.{ "receipts", "get" }, .want = .form },
        .{ .args = &.{ "receipts", "get", "2", "--computer", "1", "--from", "1", "--to", "2" }, .want = .form },
        .{ .args = &.{ "receipts", "get", "--computer", "1", "--from", "1" }, .want = .form },
        .{ .args = &.{ "receipts", "get", "2", "--to", "3" }, .want = .form },
        .{ .args = &.{ "receipts", "export", "--format", "jsonl" }, .want = .form },
        .{ .args = &.{ "receipts", "export", "2", "--computer", "1", "--from", "1", "--to", "2" }, .want = .form },
        .{ .args = &.{ "receipts", "export", "2", "--format", "bundle" }, .want = .needs },
        // The engine's own record is named by leaving the computer out, never by 0.
        .{ .args = &.{ "record", "query", "0" }, .want = .bad_value },
        .{ .args = &.{ "record", "head", "0" }, .want = .bad_value },
        // A text the engine's validation refuses is refused here, by the engine's name, before
        // anything is asked; a wrong command line is said before it.
        .{ .args = &.{ "computers", "setup", "Main", "open" }, .want = .refused_value },
        .{ .args = &.{ "network", "allow_host", "1", "127.0.0.1" }, .want = .refused_value },
        .{ .args = &.{ "secrets", "attach", "1", "1", "lower" }, .want = .refused_value },
        .{ .args = &.{ "secrets", "add", "bad name", "--host", "a.com", "--value-stdin" }, .want = .refused_value },
        .{ .args = &.{ "secrets", "add", "gh", "--host", "10.0.0.1", "--value-stdin" }, .want = .refused_value },
        .{ .args = &.{ "checkpoints", "create", "1", "--label=" }, .want = .refused_value },
        .{ .args = &.{ "network", "allow_host", "1", "127.0.0.1", "--bogus" }, .want = .unknown_flag },
        .{ .args = &.{ "network", "allow_host", "x", "127.0.0.1" }, .want = .bad_value },
        .{ .args = &.{ "secrets", "add", "bad name", "--value-stdin" }, .want = .missing },
        // What is required is said first, before the forms.
        .{ .args = &.{ "secrets", "add", "gh", "--value-stdin" }, .want = .missing },
        .{ .args = &.{ "engine", "status", "--json=yes" }, .want = .global_value },
        .{ .args = &.{ "engine", "status", "--data" }, .want = .global_value },
        .{ .args = &.{ "engine", "status", "--data=" }, .want = .global_value },
    };
    for (cases) |case| {
        const got = try problemOf(case.args);
        if (std.meta.activeTag(got) != case.want) {
            for (case.args) |a| std.debug.print("{s} ", .{a});
            std.debug.print(": {s}, not {s}\n", .{ @tagName(std.meta.activeTag(got)), @tagName(case.want) });
            return error.TestUnexpectedResult;
        }
    }
    // Both forms of `receipts get`, each whole.
    try testing.expectEqual(@as(?u64, 2), (try run(&.{ "receipts", "get", "2" })).optNumber(.receipts_get, "receipt"));
    const between = try run(&.{ "receipts", "get", "--computer", "1", "--from", "1", "--to", "3" });
    try testing.expectEqual(@as(?u64, 3), between.optNumber(.receipts_get, "to"));
    const export_between = try run(&.{ "receipts", "export", "--computer", "1", "--from", "1", "--to", "3", "--format", "jsonl" });
    try testing.expectEqual(@as(?u64, 1), export_between.optNumber(.receipts_export, "from"));
    // A word after `--` is an argument, even when it starts with `-`: a secret's name may.
    try testing.expectEqualStrings("-x", (try run(&.{ "secrets", "add", "--host", "a.com", "--value-stdin", "--", "-x" })).text(.secrets_add, "name"));
}

test "a text the engine refuses carries the engine's name: invalid_host for a host, invalid_input for any other" {
    const host = parse(&.{ "network", "allow_host", "1", "192.168.1.10" }).what.usage;
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_host), host.refusal());
    try testing.expectEqualStrings("192.168.1.10", host.problem.refused_value.given);
    for ([_][]const []const u8{
        &.{ "computers", "setup", "Main", "open" },
        &.{ "secrets", "add", "bad name", "--host", "a.com", "--value-stdin" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--host", "a.com", "--value-stdin" },
        &.{ "secrets", "attach", "1", "1", "lower" },
        &.{ "checkpoints", "create", "1", "--label", "tab\there" },
    }) |args| try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), parse(args).what.usage.refusal());
    // A wrong command line names no refusal.
    try testing.expectEqual(@as(?api.ErrorCode, null), parse(&.{ "computers", "get", "0" }).what.usage.refusal());
}

test "a secret's value is never taken from the command line, and the word after the flag is passed over" {
    for ([_][]const []const u8{
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value", "ghp_x" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value=ghp_x" },
        &.{ "--value", "ghp_x", "secrets", "add", "gh", "--host", "a.com" },
        &.{ "computers", "list", "--value", "ghp_x" },
    }) |args| {
        const u = switch (parse(args).what) {
            .usage => |u| u,
            .run, .help, .version, .llms, .schema, .proxy => return error.TestUnexpectedResult,
        };
        try testing.expect(std.meta.activeTag(u.problem) == .secret_value_flag);
    }
}

test "help, the manifest, the version and the schema come before what is wrong" {
    try testing.expect(std.meta.activeTag(parse(&.{ "computers", "get", "x", "--help" }).what) == .help);
    const scope = parse(&.{ "computers", "-h" }).what.help;
    try testing.expectEqual(@as(?api.Group, .computers), scope.group);
    try testing.expect(std.meta.activeTag(parse(&.{ "--llms", "nothing" }).what) == .llms);
    try testing.expect(std.meta.activeTag(parse(&.{"--version"}).what) == .version);
    const s = parse(&.{ "--schema", "computers", "setup" }).what.schema;
    try testing.expectEqual(@as(?Action, .computers_setup), s.action);
    try testing.expect(std.meta.activeTag(parse(&.{ "--schema", "computers", "nothing" }).what) == .usage);
}

test "a flag's value is never read as a flag of every command" {
    const label = parse(&.{ "checkpoints", "create", "1", "--label", "--json" });
    try testing.expect(!label.json);
    try testing.expectEqualStrings("--json", label.what.run.optText(.checkpoints_create, "label").?);
    const data = parse(&.{ "--data", "--json", "engine", "status" });
    try testing.expect(!data.json);
    try testing.expectEqualStrings("--json", data.data.?);
    // A word given in place of an id is said as it was written.
    try testing.expectEqualStrings("-1", parse(&.{ "computers", "get", "-1" }).what.usage.problem.unknown_flag);
}

test "silo proxy takes one computer id and the data directory, and nothing else" {
    switch (parse(&.{ "proxy", "12" }).what) {
        .proxy => |p| try testing.expectEqual(@as(u64, 12), p.computer),
        else => return error.TestUnexpectedResult,
    }
    const with_data = parse(&.{ "proxy", "3", "--data", "/d" });
    try testing.expectEqualStrings("/d", with_data.data.?);
    try testing.expectEqualStrings("/d", parse(&.{ "proxy", "--data=/d", "3" }).data.?);
    switch (parse(&.{ "proxy", "--help" }).what) {
        .help => |scope| try testing.expectEqual(@as(?api.Group, null), scope.group),
        else => return error.TestUnexpectedResult,
    }
    const wrong = [_][]const []const u8{
        &.{"proxy"},
        &.{ "proxy", "0" },
        &.{ "proxy", "main" },
        &.{ "proxy", "-1" },
        &.{ "proxy", "1", "2" },
        &.{ "proxy", "1", "--json" },
        &.{ "proxy", "1", "--data" },
        &.{ "proxy", "1", "--data=" },
        &.{ "proxy", "1", "--data", "/a", "--data", "/b" },
        &.{ "proxy", "1", "-L", "1:2:3" },
        &.{ "proxy", "99999999999999999999999" },
    };
    for (wrong) |args| {
        switch (parse(args).what) {
            .usage => |u| {
                try testing.expectEqual(Problem.proxy_usage, u.problem);
                try testing.expectEqual(@as(?api.ErrorCode, null), u.refusal());
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // Only the first word is `proxy`: elsewhere it is no group.
    try testing.expectEqualStrings("proxy", (try problemOf(&.{ "--json", "proxy", "1" })).unknown_group);
}

test "silo proxy takes the variables the user allows, each a pattern, a few at most" {
    switch (parse(&.{ "proxy", "4", "--allow-env", "AWS_REGION", "--allow-env=GH_*" }).what) {
        .proxy => |p| {
            try testing.expectEqual(@as(u64, 4), p.computer);
            try testing.expectEqual(@as(usize, 2), p.allowed().len);
            try testing.expectEqualStrings("AWS_REGION", p.allowed()[0]);
            try testing.expectEqualStrings("GH_*", p.allowed()[1]);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{ "proxy", "--allow-env", "X_Y9", "4", "--data", "/d" }).what) {
        .proxy => |p| try testing.expectEqual(@as(usize, 1), p.allowed().len),
        else => return error.TestUnexpectedResult,
    }
    var many: [allow_env_max + 1][]const u8 = undefined;
    var args: [3 + 2 * (allow_env_max + 1)][]const u8 = undefined;
    args[0] = "proxy";
    args[1] = "4";
    for (&many, 0..) |*m, i| {
        m.* = "A";
        args[2 + 2 * i] = "--allow-env";
        args[3 + 2 * i] = m.*;
    }
    const wrong = [_][]const []const u8{
        &.{ "proxy", "4", "--allow-env" },
        &.{ "proxy", "4", "--allow-env=" },
        &.{ "proxy", "4", "--allow-env", "*" },
        &.{ "proxy", "4", "--allow-env", "**" },
        &.{ "proxy", "4", "--allow-env", "?*" },
        &.{ "proxy", "4", "--allow-env", "A B" },
        &.{ "proxy", "4", "--allow-env", "-A" },
        &.{ "proxy", "4", "--allow-env", "A\nB" },
        &.{ "proxy", "4", "--allow-env", "a'b" },
        args[0 .. 2 + 2 * (allow_env_max + 1)],
    };
    for (wrong) |w| {
        switch (parse(w).what) {
            .usage => |u| try testing.expectEqual(Problem.proxy_usage, u.problem),
            else => return error.TestUnexpectedResult,
        }
    }
}
