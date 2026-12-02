//! How to use `silo`, a group or an action, printed from the table (`--help`), and what is wrong
//! with a command line, said in a sentence.

const std = @import("std");
const engine = @import("engine");
const table = @import("table.zig");
const parse = @import("parse.zig");
const text = @import("text.zig");
const failure = @import("failure.zig");
const io = @import("io");

const api = engine.api;
const Action = table.Action;
const Param = table.Param;
const Writer = std.Io.Writer;
pub const Error = Writer.Error;

/// The longest word of a command line repeated in an error; more is cut, and says so.
const echo_max = 80;

/// A parameter as the command line writes it: `--include-record` or `<computer>`.
pub fn writeParamName(w: *Writer, p: *const Param) Error!void {
    if (p.flag) {
        try w.writeAll("--");
        for (p.name) |ch| try w.writeByte(if (ch == '_') '-' else ch);
    } else try w.print("<{s}>", .{p.name});
}

/// What stands for a flag's value in a usage line.
fn placeholder(p: *const Param) []const u8 {
    return switch (p.value) {
        .fd => "fd",
        .time => "time",
        .path => "path",
        .id, .text, .choice, .number, .on => p.name,
    };
}

/// What a parameter takes, as one or two sentences.
pub fn writeTakes(w: *Writer, p: *const Param) Error!void {
    switch (p.value) {
        .id => try w.writeAll("An id: a whole number from 1."),
        .text => |max| {
            try w.print("Text of 1 to {d} bytes.", .{max});
            if (p.rule.about()) |about| try w.print(" {s}", .{about});
        },
        .choice => |ws| {
            try w.writeAll("One of: ");
            for (ws, 0..) |word, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(word);
            }
            try w.writeAll(".");
        },
        .number => |r| try w.print("A whole number from {d} to {d}.", .{ r.min, r.max }),
        .time => try w.writeAll("A time in RFC 3339, such as 2026-11-30T09:00:00Z."),
        .path => try w.writeAll("A path on your Mac; a relative one is taken from the current directory."),
        .fd => try w.writeAll("The number of an open file descriptor."),
        .on => {},
    }
    if (p.default) |d| try w.print(" Without it: {s}.", .{d});
    if (p.most > 1) try w.print(" It may be given up to {d} times, once for each value.", .{p.most});
}

fn inForm(form: []const []const u8, name: []const u8) bool {
    for (form) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn inAnyForm(s: *const table.Spec, name: []const u8) bool {
    for (s.forms) |form| {
        if (inForm(form, name)) return true;
    }
    return false;
}

/// One way to write an action: its arguments, then its flags. `only` keeps the parameters of
/// one of its forms.
fn writeUsageLine(w: *Writer, action: Action, only: ?[]const []const u8) Error!void {
    const s = table.specOf(action);
    try w.print("silo {s} {s}", .{ @tagName(table.groupOf(action)), table.nameOf(action) });
    for (s.params) |*p| {
        var required = p.required;
        if (only) |form| {
            // The other forms' parameters are left out of this one's line.
            if (inAnyForm(s, p.name) and !inForm(form, p.name)) continue;
            if (inForm(form, p.name)) required = true;
        }
        try w.writeAll(" ");
        if (!required) try w.writeAll("[");
        try writeParamName(w, p);
        if (p.flag) switch (p.value) {
            .on => {},
            .id, .text, .choice, .number, .time, .path, .fd => try w.print(" <{s}>", .{placeholder(p)}),
        };
        if (!required) try w.writeAll("]");
        if (p.most > 1) try w.writeAll("...");
    }
    try w.writeAll("\n");
}

pub fn writeUsage(w: *Writer, action: Action) Error!void {
    return writeUsageIndented(w, action, "");
}

/// Each way to write an action, one per line, after `indent`.
pub fn writeUsageIndented(w: *Writer, action: Action, indent: []const u8) Error!void {
    const s = table.specOf(action);
    if (s.forms.len == 0) {
        try w.writeAll(indent);
        return writeUsageLine(w, action, null);
    }
    for (s.forms) |form| {
        try w.writeAll(indent);
        try writeUsageLine(w, action, form);
    }
}

pub fn writeHelp(w: *Writer, scope: parse.Scope) Error!void {
    if (scope.action) |a| return writeActionHelp(w, a);
    if (scope.group) |g| return writeGroupHelp(w, g);
    return writeSiloHelp(w);
}

fn writeSiloHelp(w: *Writer) Error!void {
    try w.writeAll(
        \\silo calls Silo's engine on this Mac, through the same API as the Mac app. It prints
        \\plain text for you, and one JSON object per line with --json.
        \\
        \\Usage: silo <group> <action> [arguments] [flags]
        \\
        \\Groups:
        \\
    );
    for (std.enums.values(api.Group)) |g| {
        const name = @tagName(g);
        try w.print("  {s}", .{name});
        try w.splatByteAll(' ', 13 - name.len);
        try w.print("{s}\n", .{table.groupAbout(g)});
    }
    try w.writeAll("\nsilo proxy <computer> is no group: ssh runs it as the ProxyCommand of the entries Silo writes\nfor your SSH settings, and it checks each connection before it hands it over. Beside LANG, LC_* and\nGIT_PROTOCOL, it sends no variable of your Mac unless it is given --allow-env <pattern>.\n");
    try w.writeAll("\nFlags of every command:\n");
    for (&table.global_params) |*p| try writeParamLine(w, p);
    try writeExitCodes(w);
    try w.writeAll(
        \\
        \\Names are written with _ as the engine's API names them, and - is read as _:
        \\ssh-info is ssh_info. Run silo <group> --help for a group's actions, and silo --llms
        \\for all of this as JSON.
        \\
    );
}

fn writeExitCodes(w: *Writer) Error!void {
    try w.writeAll("\nExit codes:\n");
    for (std.enums.values(table.Exit)) |e| try w.print("  {d}  {s}\n", .{ @backingInt(e), e.about() });
}

fn writeGroupHelp(w: *Writer, g: api.Group) Error!void {
    try w.print("silo {s}: {s}\n\nUsage: silo {s} <action> [arguments] [flags]\n\nActions:\n", .{ @tagName(g), table.groupAbout(g), @tagName(g) });
    for (std.enums.values(Action)) |a| {
        if (table.groupOf(a) != g) continue;
        try writeUsageIndented(w, a, "  ");
        try w.print("      {s}\n", .{table.specOf(a).about});
    }
    try w.print("\nRun silo {s} <action> --help for an action's arguments and flags.\n", .{@tagName(g)});
}

fn writeParamLine(w: *Writer, p: *const Param) Error!void {
    try w.writeAll("  ");
    try writeParamName(w, p);
    if (p.flag) switch (p.value) {
        .on => {},
        .id, .text, .choice, .number, .time, .path, .fd => try w.print(" <{s}>", .{placeholder(p)}),
    };
    try w.print("\n      {s}", .{p.about});
    var buf: [512]u8 = undefined;
    var takes: Writer = .fixed(&buf);
    writeTakes(&takes, p) catch |err| switch (err) {
        // Cut to what fits.
        error.WriteFailed => {},
    };
    if (takes.end > 0) try w.print(" {s}", .{takes.buffered()});
    try w.writeAll("\n");
}

fn writeActionHelp(w: *Writer, a: Action) Error!void {
    const s = table.specOf(a);
    try w.print("silo {s} {s}: {s}\n\nUsage:\n", .{ @tagName(table.groupOf(a)), table.nameOf(a), s.about });
    try writeUsageIndented(w, a, "  ");
    var args: usize = 0;
    var flags: usize = 0;
    for (s.params) |p| {
        if (p.flag) flags += 1 else args += 1;
    }
    if (args > 0) {
        try w.writeAll("\nArguments:\n");
        for (s.params) |*p| if (!p.flag) try writeParamLine(w, p);
    }
    if (flags > 0) {
        try w.writeAll("\nFlags:\n");
        for (s.params) |*p| if (p.flag) try writeParamLine(w, p);
    }
    try w.print("\nKind: {s}.\nWith --json: {s}\n", .{ s.kind, shapeAbout(s.shape) });
    if (s.refusals.len > 0) {
        try w.writeAll("Refusals it can meet:");
        for (s.refusals, 0..) |code, i| try w.print("{s} {s}", .{ if (i == 0) "" else ",", @tagName(code) });
        try w.writeAll(", and those of every call.\n");
    }
    try w.writeAll("Run silo --help for the flags of every command and the exit codes.\n");
}

/// What an action prints with `--json`, in a sentence.
pub fn shapeAbout(shape: table.Shape) []const u8 {
    return switch (shape) {
        .one => "one line, the engine's answer.",
        .rows => "one line for each row, every page of the answer.",
        .accepted => "one line, what the engine accepted: kind unchanged when nothing had to be done.",
        .record => "the record's lines as the engine stores them, one JSON object per line.",
        .follow => "a state line, then an event line for each event; after a resync line, a state line again.",
        .export_text => "one line: kind text holds the export's bytes, or kind written holds the path the engine wrote. Without --json, the export's own bytes.",
    };
}

// ---------------------------------------------------------------------------------------------
// What is wrong with a command line
// ---------------------------------------------------------------------------------------------

/// The group and the action named, as the command line writes them: `computers get`.
fn writeScope(w: *Writer, scope: parse.Scope) Error!void {
    if (scope.group) |g| try w.writeAll(@tagName(g));
    if (scope.action) |a| try w.print(" {s}", .{table.nameOf(a)});
}

fn writeGroups(w: *Writer) Error!void {
    for (std.enums.values(api.Group), 0..) |g, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(@tagName(g));
    }
}

fn writeActions(w: *Writer, group: api.Group) Error!void {
    var first = true;
    for (std.enums.values(Action)) |a| {
        if (table.groupOf(a) != group) continue;
        if (!first) try w.writeAll(", ");
        first = false;
        try w.writeAll(table.nameOf(a));
    }
}

/// A word of the command line, escaped and cut to `echo_max`; never a word given to
/// `secrets add`, which may be a secret's value typed in the wrong place.
fn writeWord(w: *Writer, scope: parse.Scope, word: []const u8) Error!void {
    if (scope.action) |a| {
        if (table.specOf(a).takes_secret) return w.writeAll("(not repeated: it may be a secret's value)");
    }
    try w.writeAll("`");
    try text.writeEscaped(w, io.printable.cut(word, echo_max));
    if (word.len > echo_max) try w.writeAll("...");
    try w.writeAll("`");
}

/// What is wrong, in a sentence.
pub fn writeProblem(w: *Writer, u: *const parse.Usage) Error!void {
    const scope = u.scope;
    switch (u.problem) {
        .no_group => {
            try w.writeAll("A group is needed: ");
            try writeGroups(w);
            try w.writeAll(".");
        },
        .unknown_group => |word| {
            try w.writeAll("There is no group ");
            try writeWord(w, scope, word);
            try w.writeAll(". The groups are ");
            try writeGroups(w);
            try w.writeAll(".");
        },
        .no_action => {
            try writeScope(w, scope);
            try w.writeAll(" needs an action: ");
            if (scope.group) |g| try writeActions(w, g);
            try w.writeAll(".");
        },
        .unknown_action => |word| {
            try writeScope(w, scope);
            try w.writeAll(" has no action ");
            try writeWord(w, scope, word);
            try w.writeAll(". Its actions are ");
            if (scope.group) |g| try writeActions(w, g);
            try w.writeAll(".");
        },
        .unknown_flag => |written| {
            if (scope.action != null) {
                try writeScope(w, scope);
                try w.writeAll(" takes no flag ");
            } else try w.writeAll("No flag of every command is ");
            // As it was written: a word given to `secrets add` is never repeated.
            try writeWord(w, scope, written);
            try w.writeAll(".");
            if (scope.action == null) try w.writeAll(" An action's flags come after the action.");
        },
        .secret_value_flag => try w.writeAll("A secret's value is never given as an argument, where other programs and the shell's history can read it. Type it at the prompt silo secrets add shows, or give --value-stdin or --value-fd."),
        .global_value => |name| {
            if (std.mem.eql(u8, name, "data")) return w.writeAll("--data needs a directory.");
            try w.print("--{s} takes no value.", .{name});
        },
        .missing => |p| {
            try writeScope(w, scope);
            try w.writeAll(" needs ");
            try writeParamName(w, p);
            try w.writeAll(".");
        },
        .extra_argument => |word| {
            try writeScope(w, scope);
            try w.writeAll(" takes no more arguments: ");
            try writeWord(w, scope, word);
            try w.writeAll(" is one too many.");
            if (scope.action) |a| {
                if (table.specOf(a).takes_secret) try w.writeAll(" A secret's value is never an argument: type it at the prompt, or give --value-stdin or --value-fd.");
            }
        },
        .no_value => |p| {
            try writeParamName(w, p);
            try w.writeAll(" needs a value.");
        },
        .takes_no_value => |p| {
            try writeParamName(w, p);
            try w.writeAll(" takes no value.");
        },
        .bad_value => |b| {
            try writeParamName(w, b.param);
            try w.writeAll(" does not take ");
            try writeWord(w, scope, b.given);
            try w.writeAll(". ");
            try writeTakes(w, b.param);
        },
        .too_many => |p| {
            try writeParamName(w, p);
            if (p.most == 1) try w.writeAll(" is given more than once.") else try w.print(" is given more than {d} times.", .{p.most});
        },
        .exclusive => |pair| {
            try writeParamName(w, pair[0]);
            try w.writeAll(" and ");
            try writeParamName(w, pair[1]);
            try w.writeAll(" cannot both be given.");
        },
        .form => {
            try writeScope(w, scope);
            try w.writeAll(" takes one of these, whole, and nothing of the other:");
            if (scope.action) |a| {
                for (table.specOf(a).forms) |form| {
                    try w.writeAll(" (");
                    for (form, 0..) |name, i| {
                        if (i > 0) try w.writeAll(", ");
                        for (table.specOf(a).params) |*p| {
                            if (std.mem.eql(u8, p.name, name)) try writeParamName(w, p);
                        }
                    }
                    try w.writeAll(")");
                }
            }
            try w.writeAll(".");
        },
        .needs => |n| {
            try w.print("{s}: ", .{n.why});
            if (scope.action) |a| for (table.specOf(a).params) |*p| {
                if (std.mem.eql(u8, p.name, n.choice)) try writeParamName(w, p);
            };
            try w.print(" {s} needs ", .{n.word});
            if (scope.action) |a| for (table.specOf(a).params) |*p| {
                if (std.mem.eql(u8, p.name, n.needs)) try writeParamName(w, p);
            };
            try w.writeAll(".");
        },
        .refused_value => |r| {
            try writeParamName(w, r.param);
            try w.writeAll(" does not take ");
            try writeWord(w, scope, r.given);
            try w.writeAll(". ");
            try writeTakes(w, r.param);
            try w.print(" The engine refuses it, {s}, and it is not sent.", .{@tagName(r.code)});
        },
        .invalid => |code| try w.print("The engine does not take this input, and it is not sent: {s}. {s}", .{ @tagName(code), failure.aboutCode(code) }),
        .closed_fd => |fd| try w.print("--value-fd {d} names no open file descriptor.", .{fd}),
        .closed_stdin => try w.writeAll("--value-stdin reads standard input, and it is not open."),
        .no_such_dir => |path| {
            try w.writeAll("The directory of --dest-path ");
            try writeWord(w, scope, path);
            try w.writeAll(" does not exist.");
        },
        .path_too_long => try w.print("--dest-path, made absolute, is longer than {d} bytes.", .{api.Path.capacity}),
        .proxy_usage => try w.writeAll("silo proxy takes one computer id: silo proxy <computer> [--data <dir>] [--allow-env <pattern>]... ssh runs it as the ProxyCommand of a Silo entry."),
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "the usage of an action is written from the table" {
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeUsage(&aw.writer, .secrets_add);
    try writeUsage(&aw.writer, .record_query);
    try writeUsage(&aw.writer, .receipts_get);
    try testing.expectEqualStrings(
        \\silo secrets add <name> --host <host>... [--value-stdin] [--value-fd <fd>]
        \\silo record query [<computer>] [--since <time>] [--until <time>] [--kind <kind>]... [--is <is>] [--limit <limit>] [--after <after>]
        \\silo receipts get <receipt>
        \\silo receipts get --computer <computer> --from <from> --to <to>
        \\
    , aw.written());
    aw.clearRetainingCapacity();
    try writeUsage(&aw.writer, .receipts_export);
    try testing.expectEqualStrings(
        \\silo receipts export <receipt> [--format <format>] [--include-record] [--include-diffs] [--dest-path <path>]
        \\silo receipts export --computer <computer> --from <from> --to <to> [--format <format>] [--include-record] [--include-diffs] [--dest-path <path>]
        \\
    , aw.written());
}

test "every problem is said in a sentence, and a word given to secrets add is never repeated" {
    const gpa = testing.allocator;
    for ([_][]const []const u8{
        &.{},
        &.{"nothing"},
        &.{"computers"},
        &.{ "computers", "explode" },
        &.{ "computers", "get" },
        &.{ "computers", "get", "1", "2" },
        &.{ "computers", "get", "x" },
        &.{ "--label", "x", "checkpoints", "create", "1" },
        &.{ "checkpoints", "create", "1", "--label" },
        &.{ "receipts", "export", "2", "--include-record=1" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value-stdin", "--value-fd", "3" },
        &.{ "receipts", "get" },
        &.{ "engine", "status", "--json=1" },
        &.{ "secrets", "add", "gh", "--value", "x" },
    }) |args| {
        const u = parse.parse(args).what.usage;
        var aw: Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try writeProblem(&aw.writer, &u);
        try testing.expect(aw.written().len > 10);
        try testing.expect(std.mem.endsWith(u8, aw.written(), "."));
    }
    for ([_][]const []const u8{
        &.{ "secrets", "add", "gh", "ghp_TOPSECRET", "--host", "a.com" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--ghp_TOPSECRET" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value=ghp_TOPSECRET" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value", "ghp_TOPSECRET" },
        &.{ "secrets", "add", "gh", "--host", "a.com", "--value-fd", "ghp_TOPSECRET" },
    }) |args| {
        const u = parse.parse(args).what.usage;
        var aw: Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try writeProblem(&aw.writer, &u);
        try testing.expect(std.mem.indexOf(u8, aw.written(), "TOPSECRET") == null);
    }
}

test "a word that is no flag is said as it was written" {
    const u = parse.parse(&.{ "computers", "get", "-1" }).what.usage;
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeProblem(&aw.writer, &u);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "`-1`") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "--1") == null);
}
