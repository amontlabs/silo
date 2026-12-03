//! The `silo` command (`silo-command`) against a live engine on a thread of the test, through
//! the client the app links, under `std.testing.allocator`, which fails a test that leaks a byte:
//!
//! - every action of the nine groups, with `--json` and as text, each JSON line held to the
//!   schema `--llms` gives it, and each refusal with its name and exit code 1;
//! - the exit codes as the program itself ends: 0 done, 1 refused or a failed check, 2 wrong
//!   arguments or another failure, 3 when no engine answers; with `--json`, the error as one
//!   line on standard error;
//! - `secrets add` reads the value at a terminal with its echo off, from standard input or from
//!   a descriptor, and the value is in no output, no argument and no file of the engine;
//! - `receipts export` prints the bytes `libsilo_client` hands the app;
//! - `engine follow` prints the whole state, each event, and a `resync` and the whole state
//!   again when the engine comes back;
//! - `--llms` and `--schema` describe every action, and a command line made from an action's
//!   schema reads;
//! - a read opens no session: the engine's events and its record stay as they were, and as many
//!   reads as the engine holds sessions, and one more, evict no session of the app's;
//! - a receipt read and exported across a fork, and the engine's own record read, checked and
//!   held to its schema like a computer's.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const support = @import("support");
const command = @import("command");
const silo = @import("silo_client");
const silo_bin = @import("silo_bin");
const client_mod = @import("client");

const api = engine.api;
const sys = io.sys;
const table = command.table;
const testing = std.testing;
const gpa = testing.allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

// ---------------------------------------------------------------------------------------------
// Running the command
// ---------------------------------------------------------------------------------------------

const Ran = struct {
    code: u8,
    out: []u8,
    err: []u8,

    fn deinit(self: *const Ran) void {
        gpa.free(self.out);
        gpa.free(self.err);
    }

    /// Fails, saying what was printed, unless the command exited with `code`.
    fn expectCode(self: *const Ran, code: u8) !void {
        if (self.code == code) return;
        std.debug.print("exit {d}, not {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ self.code, code, self.out, self.err });
        return error.TestUnexpectedResult;
    }
};

const InOpts = struct {
    stdin: sys.Fd = -1,
    stop: ?*const std.atomic.Value(bool) = null,
    out: ?*std.Io.Writer = null,
    err: ?*std.Io.Writer = null,
    cwd: []const u8 = "/tmp",
};

/// Runs the command in this process, with `args` as its command line.
fn runArgs(args: []const []const u8, opts: InOpts) !Ran {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const env: io.default_data.TestEnv = .{ .pairs = &.{} };
    const world: command.World = .{
        .gpa = gpa,
        .out = opts.out orelse &out.writer,
        .err = opts.err orelse &err.writer,
        .env = env.env(),
        .stdin = opts.stdin,
        .cwd = opts.cwd,
        .stop = opts.stop,
        .follow_retries = 200,
    };
    const code = command.run(&world, args);
    const o = try out.toOwnedSlice();
    errdefer gpa.free(o);
    return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
}

/// Runs the command in this process on the engine whose data is at `data`.
fn runIn(data: []const u8, args: []const []const u8, opts: InOpts) !Ran {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, &.{ "--data", data });
    try full.appendSlice(gpa, args);
    return runArgs(full.items, opts);
}

/// Runs the program `silo` this build made, as a process, with `stdin` on its standard input.
fn runProgram(args: []const []const u8, stdin: ?[]const u8) !Ran {
    return runProgramWith(args, if (stdin) |bytes| .{ .bytes = bytes } else .none);
}

const Stdin = union(enum) { none, bytes: []const u8, closed };

fn runProgramWith(args: []const []const u8, how: Stdin) !Ran {
    const tio = testing.io;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, silo_bin.path);
    try argv.appendSlice(gpa, args);
    const stdin: ?[]const u8 = switch (how) {
        .bytes => |b| b,
        .none, .closed => null,
    };
    const stdin_io: std.process.SpawnOptions.StdIo = switch (how) {
        .bytes => .pipe,
        .none => .ignore,
        .closed => .close,
    };
    var child = try std.process.spawn(tio, .{
        .argv = argv.items,
        .stdin = stdin_io,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(tio);
    if (stdin) |bytes| {
        try child.stdin.?.writeStreamingAll(tio, bytes);
        child.stdin.?.close(tio);
        child.stdin = null;
    }
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, tio, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    const term = try child.wait(tio);
    const out = try reader.toOwnedSlice(0);
    errdefer gpa.free(out);
    const err = try reader.toOwnedSlice(1);
    const code: u8 = switch (term) {
        .exited => |c| c,
        .signal, .stopped, .unknown => {
            gpa.free(err);
            return error.TestUnexpectedResult;
        },
    };
    return .{ .code = code, .out = out, .err = err };
}

/// The lines of `text`, each one JSON object of valid UTF-8 with the form's `"v":3`.
fn jsonLines(arena: std.mem.Allocator, text: []const u8) ![]ObjectMap {
    return jsonLinesOf(arena, text, io.json.form_version);
}

/// The lines of the record, as the record stores them: each with the record's own `"v"`, 1, or
/// 2 for a line whose source is inside the computer.
fn recordLines(arena: std.mem.Allocator, text: []const u8) ![]ObjectMap {
    return jsonLinesIn(arena, text, &.{ 1, 2 });
}

/// The lines of `text`, each one JSON object of valid UTF-8 with `"v"` as `version`.
fn jsonLinesOf(arena: std.mem.Allocator, text: []const u8, version: u16) ![]ObjectMap {
    return jsonLinesIn(arena, text, &.{version});
}

/// The lines of `text`, each one JSON object of valid UTF-8 with `"v"` one of `versions`.
fn jsonLinesIn(arena: std.mem.Allocator, text: []const u8, versions: []const i64) ![]ObjectMap {
    var out: std.ArrayList(ObjectMap) = .empty;
    if (text.len > 0) try testing.expect(std.mem.endsWith(u8, text, "\n"));
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try testing.expect(std.unicode.utf8ValidateSlice(line));
        const v = try std.json.parseFromSliceLeaky(Value, arena, line, .{});
        try testing.expect(v == .object);
        try testing.expect(std.mem.indexOfScalar(i64, versions, v.object.get("v").?.integer) != null);
        try out.append(arena, v.object);
    }
    return out.toOwnedSlice(arena);
}

fn expectHolds(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("expected to find\n{s}\nin\n{s}\n", .{ needle, text });
    return error.TestUnexpectedResult;
}

fn expectLacks(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) return;
    std.debug.print("expected not to find\n{s}\nin\n{s}\n", .{ needle, text });
    return error.TestUnexpectedResult;
}

// ---------------------------------------------------------------------------------------------
// The schemas of --llms, held against what the command prints
// ---------------------------------------------------------------------------------------------

/// The `$defs` of the manifest, which a `$ref` names.
var defs: ?ObjectMap = null;

/// Holds `value` to `schema`, for the parts of JSON Schema the manifest writes. Returns what
/// does not hold, or null.
fn violation(schema: Value, value: Value) ?[]const u8 {
    const s = switch (schema) {
        .bool => |b| return if (b) null else "a property that must not be there",
        .object => |o| o,
        else => return "a schema that is no object",
    };
    if (s.get("$ref")) |ref| {
        const name = ref.string["#/$defs/".len..];
        const target = (defs orelse return "a $ref with no $defs").get(name) orelse return "a $ref to nothing";
        return violation(target, value);
    }
    if (s.get("type")) |t| {
        const want = t.string;
        const ok = switch (value) {
            .null => std.mem.eql(u8, want, "null"),
            .bool => std.mem.eql(u8, want, "boolean"),
            .integer, .number_string => std.mem.eql(u8, want, "integer"),
            .float => false,
            .string => std.mem.eql(u8, want, "string"),
            .array => std.mem.eql(u8, want, "array"),
            .object => std.mem.eql(u8, want, "object"),
        };
        if (!ok) return "a value of another type";
    }
    if (s.get("const")) |c| {
        const same = switch (c) {
            .string => |cs| value == .string and std.mem.eql(u8, cs, value.string),
            .integer => |ci| value == .integer and ci == value.integer,
            else => false,
        };
        if (!same) return "a value other than the constant";
    }
    if (s.get("enum")) |e| {
        const found = for (e.array.items) |item| {
            if (value == .string and std.mem.eql(u8, item.string, value.string)) break true;
        } else false;
        if (!found) return "a word not in the enum";
    }
    if (s.get("maxLength")) |m| if (value.string.len > m.integer) return "a string too long";
    if (s.get("minLength")) |m| if (value.string.len < m.integer) return "a string too short";
    if (s.get("pattern")) |pat| {
        // Only `^[0-9a-f]{N}$` is written.
        const n = std.fmt.parseInt(usize, pat.string["^[0-9a-f]{".len .. pat.string.len - "}$".len], 10) catch return "a pattern this test does not read";
        if (value.string.len != n) return "hex of another length";
        for (value.string) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return "not hex";
    }
    if (s.get("minimum")) |m| if (value == .integer and m == .integer and value.integer < m.integer) return "a number too small";
    if (s.get("maximum")) |m| if (value == .integer and m == .integer and value.integer > m.integer) return "a number too large";
    if (s.get("items")) |items| {
        if (s.get("maxItems")) |m| if (value.array.items.len > m.integer) return "an array too long";
        if (s.get("minItems")) |m| if (value.array.items.len < m.integer) return "an array too short";
        for (value.array.items) |item| if (violation(items, item)) |v| return v;
    }
    if (s.get("properties")) |props| {
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (props.object.get(entry.key_ptr.*)) |sub| {
                if (violation(sub, entry.value_ptr.*)) |v| return v;
            } else if (s.get("additionalProperties")) |ap| {
                if (ap == .bool and !ap.bool) return "a property the schema does not name";
            }
        }
    }
    if (s.get("required")) |req| for (req.array.items) |name| {
        if (value.object.get(name.string) == null) return "a required property missing";
    };
    if (s.get("anyOf")) |any| {
        const one = for (any.array.items) |sub| {
            if (violation(sub, value) == null) break true;
        } else false;
        if (!one) return "none of anyOf";
    }
    if (s.get("allOf")) |all| for (all.array.items) |sub| if (violation(sub, value)) |v| return v;
    if (s.get("oneOf")) |one_of| {
        var n: usize = 0;
        for (one_of.array.items) |sub| {
            if (violation(sub, value) == null) n += 1;
        }
        if (n != 1) return "not exactly one of oneOf";
    }
    if (s.get("not")) |n| if (violation(n, value) == null) return "what not forbids";
    if (s.get("if")) |cond| if (violation(cond, value) == null) {
        if (s.get("then")) |then| if (violation(then, value)) |v| return v;
    };
    return null;
}

/// The manifest `--llms` prints, read.
const Manifest = struct {
    parsed: std.json.Parsed(Value),

    fn load() !Manifest {
        const ran = try runArgs(&.{"--llms"}, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        const parsed = try std.json.parseFromSlice(Value, gpa, ran.out, .{});
        defs = parsed.value.object.get("$defs").?.object;
        return .{ .parsed = parsed };
    }

    fn deinit(self: *Manifest) void {
        defs = null;
        self.parsed.deinit();
    }

    fn action(self: *const Manifest, group: []const u8, name: []const u8) !ObjectMap {
        for (self.parsed.value.object.get("groups").?.array.items) |g| {
            if (!std.mem.eql(u8, g.object.get("name").?.string, group)) continue;
            for (g.object.get("actions").?.array.items) |a| {
                // The command reads `-` as `_`, and so does this lookup.
                if (command.parse.sameName(name, a.object.get("name").?.string)) return a.object;
            }
        }
        return error.TestUnexpectedResult;
    }

    /// Fails unless every line of `out` holds to the line schema of `group name`.
    fn expectLinesHold(self: *const Manifest, group: []const u8, name: []const u8, out: []const u8) !void {
        const a = try self.action(group, name);
        const schema = a.get("output").?.object.get("line").?;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const v = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), line, .{});
            if (violation(schema, v)) |why| {
                std.debug.print("silo {s} {s}: {s}\n{s}\n", .{ group, name, why, line });
                return error.TestUnexpectedResult;
            }
        }
    }

    /// Fails unless an error line on standard error holds to the manifest's error line.
    fn expectErrorHolds(self: *const Manifest, err: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const v = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(), std.mem.trimEnd(u8, err, "\n"), .{});
        if (violation(self.parsed.value.object.get("error_line").?, v)) |why| {
            std.debug.print("{s}\n{s}\n", .{ why, err });
            return error.TestUnexpectedResult;
        }
        // Its name is one the manifest lists, with the same exit code.
        const name = v.object.get("error").?.string;
        for (self.parsed.value.object.get("errors").?.array.items) |e| {
            if (!std.mem.eql(u8, e.object.get("name").?.string, name)) continue;
            try testing.expectEqual(e.object.get("exit").?.integer, v.object.get("exit").?.integer);
            return;
        }
        std.debug.print("an error the manifest does not list: {s}\n", .{name});
        return error.TestUnexpectedResult;
    }
};

/// A session of the suite on a live engine: runs a command with `--json`, holds each line to
/// its schema, and reads them.
const Live = struct {
    data: []const u8,
    manifest: *const Manifest,
    arena: std.mem.Allocator,

    /// Runs `group name args... --json`, which must exit 0, and returns its lines.
    fn lines(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8) ![]ObjectMap {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ group, name });
        try full.appendSlice(gpa, args);
        try full.append(gpa, "--json");
        const ran = try runIn(self.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings("", ran.err);
        try self.manifest.expectLinesHold(group, name, ran.out);
        const record = std.mem.eql(u8, group, "record") and std.mem.eql(u8, name, "query");
        return jsonLinesOf(self.arena, try self.arena.dupe(u8, ran.out), if (record) 1 else io.json.form_version);
    }

    fn one(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8) !ObjectMap {
        const got = try self.lines(group, name, args);
        try testing.expectEqual(@as(usize, 1), got.len);
        return got[0];
    }

    /// Runs `group name args...` as text, which must exit 0, and returns what it printed.
    fn text(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8) ![]const u8 {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ group, name });
        try full.appendSlice(gpa, args);
        const ran = try runIn(self.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        return self.arena.dupe(u8, ran.out);
    }

    /// Runs `group name args...` with and without `--json`: both are refused with `code`, exit
    /// 1, and with `--json` the error is one line that holds to its schema.
    fn refused(self: *const Live, group: []const u8, name: []const u8, args: []const []const u8, code: api.ErrorCode) !void {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ group, name });
        try full.appendSlice(gpa, args);
        {
            const ran = try runIn(self.data, full.items, .{});
            defer ran.deinit();
            try ran.expectCode(1);
            try testing.expectEqualStrings("", ran.out);
            try expectHolds(ran.err, @tagName(code));
            try testing.expect(std.mem.startsWith(u8, ran.err, "silo: "));
        }
        try full.append(gpa, "--json");
        const ran = try runIn(self.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("", ran.out);
        try self.manifest.expectErrorHolds(ran.err);
        const err = (try jsonLines(self.arena, try self.arena.dupe(u8, ran.err)))[0];
        try testing.expectEqualStrings(@tagName(code), err.get("error").?.string);
    }
};

/// Runs `group name args...` with and without `--json`: both are wrong arguments, exit 2, said
/// before the engine is asked: `word` is no value the action takes; with `--json` the error is
/// `usage`.
fn badArgument(live: *const Live, group: []const u8, name: []const u8, args: []const []const u8, word: []const u8) !void {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, &.{ group, name });
    try full.appendSlice(gpa, args);
    {
        const ran = try runIn(live.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        var buf: [128]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "does not take `{s}`", .{word}));
    }
    try full.append(gpa, "--json");
    const ran = try runIn(live.data, full.items, .{});
    defer ran.deinit();
    try ran.expectCode(2);
    try live.manifest.expectErrorHolds(ran.err);
    try expectHolds(ran.err, "\"error\":\"usage\",\"exit\":2");
}

/// Runs `group name args...` with and without `--json`: both are refused with `code`, exit 1,
/// said before the engine is asked: `word` is a text the engine's validation refuses whatever its
/// state; with `--json` the error is `code`.
fn refusedUnsent(live: *const Live, group: []const u8, name: []const u8, args: []const []const u8, word: []const u8, code: api.ErrorCode) !void {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(gpa);
    try full.appendSlice(gpa, &.{ group, name });
    try full.appendSlice(gpa, args);
    {
        const ran = try runIn(live.data, full.items, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("", ran.out);
        var buf: [128]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "does not take `{s}`", .{word}));
        try expectHolds(ran.err, @tagName(code));
    }
    try full.append(gpa, "--json");
    const ran = try runIn(live.data, full.items, .{});
    defer ran.deinit();
    try ran.expectCode(1);
    try testing.expectEqualStrings("", ran.out);
    try live.manifest.expectErrorHolds(ran.err);
    var buf: [128]u8 = undefined;
    try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "\"error\":\"{s}\",\"exit\":1", .{@tagName(code)}));
}

/// Ruling 2.11: a time in nanoseconds, `X_ns`, is printed with its RFC 3339 text beside it, `X`,
/// which names the same nanosecond: a reader that takes the number as a double loses its last
/// digits, and the text keeps them.
fn expectTimeText(o: ObjectMap, comptime name: []const u8) !void {
    const ns = int(o, name ++ "_ns");
    var buf: [30]u8 = undefined;
    try testing.expectEqualStrings(io.json.rfc3339(&buf, ns), str(o, name));
    try testing.expectEqual(@as(?i64, ns), io.json.parseRfc3339(str(o, name)));
}

fn int(o: ObjectMap, name: []const u8) i64 {
    return o.get(name).?.integer;
}

fn str(o: ObjectMap, name: []const u8) []const u8 {
    return o.get(name).?.string;
}

fn dataOf(o: ObjectMap) ObjectMap {
    return o.get("data").?.object;
}

fn num(buf: []u8, n: anytype) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{n}) catch unreachable;
}

// ---------------------------------------------------------------------------------------------
// The JSON lines, as the C interface writes the same values
// ---------------------------------------------------------------------------------------------

test "W4A-J1: silo --json writes a path, an export's text and an error as libsilo_client writes text" {
    // Paths an export can be written to: a byte that is no UTF-8, as a Linux file system takes
    // in a name; a C1 control, the terminal's CSI; a bidi control; a line separator.
    const paths = [_][]const u8{ "/data/r\xff.md", "/data/\xc2\x9b2J.md", "/data/\u{202e}dm.exe", "/data/a\u{2028}b.md" };
    var failures: usize = 0;
    for (paths) |path| {
        var got: std.Io.Writer.Allocating = .init(gpa);
        defer got.deinit();
        try command.jsonl.exportWritten(&got.writer, path);
        // What `silo_receipts_export` hands the app for the same answer of the engine.
        const written: api.ExportResult = .{ .written = try api.Path.init(path) };
        var want: std.Io.Writer.Allocating = .init(gpa);
        defer want.deinit();
        var jw: io.json.Stringify = .{ .writer = &want.writer };
        try io.json.writeVersioned(&jw, api.ExportResult, &written);
        try want.writer.writeAll("\n");
        if (!std.mem.eql(u8, want.written(), got.written())) {
            std.debug.print("exportWritten({f}):\n  silo --json: {f}  the C interface: {f}", .{ std.ascii.hexEscape(path, .lower), std.ascii.hexEscape(got.written(), .lower), std.ascii.hexEscape(want.written(), .lower) });
            failures += 1;
        }
    }
    // The text of an export and an error's message: one JSON string each, of valid UTF-8, with
    // nothing a terminal reads as a command, as `json.writeString` promises every string.
    const texts = [_][]const u8{ "# Receipt\n\xc2\x9b2J\xff", "line\u{2028}two\u{202e}" };
    for (texts) |text| {
        var got: std.Io.Writer.Allocating = .init(gpa);
        defer got.deinit();
        try command.jsonl.exportText(&got.writer, text);
        try command.jsonl.errorLine(&got.writer, "usage", .failed, text);
        if (!io.printable.allShown(got.written(), false) or std.mem.indexOf(u8, got.written(), "[") != null) {
            std.debug.print("exportText and errorLine wrote: {f}", .{std.ascii.hexEscape(got.written(), .lower)});
            failures += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

// ---------------------------------------------------------------------------------------------
// Every action
// ---------------------------------------------------------------------------------------------

test "every action of the nine groups, as JSON lines and as text, with its exit code" {
    var tmp = try support.TmpDir.make("cmd-all");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    const d = tmp.path();
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var b3: [24]u8 = undefined;

    // engine
    const status = try live.one("engine", "status", &.{});
    try testing.expectEqual(@as(i64, api.version), int(status, "version"));
    try testing.expectEqual(@as(i64, 0), int(status, "computers_count"));
    try expectHolds(try live.text("engine", "status", &.{}), "computers_count     0\n");

    // computers
    const setup = try live.one("computers", "setup", &.{ "main", "limited" });
    try testing.expectEqualStrings("computer", str(setup, "kind"));
    const main = int(dataOf(setup), "computer");
    const m = num(&b1, main);
    try support.waitIdle(d);
    const listed = try live.lines("computers", "list", &.{});
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("main", str(listed[0], "name"));
    try testing.expectEqualStrings("stopped", str(listed[0], "state"));
    try expectHolds(try live.text("computers", "list", &.{}), "id  name  state    network_mode");
    // A name the engine's validation refuses is refused by name, said before the engine is asked.
    try refusedUnsent(&live, "computers", "setup", &.{ "Main", "open" }, "Main", .invalid_input);
    try live.refused("computers", "pause", &.{m}, .invalid_state);
    for ([_][2][]const u8{ .{ "start", "running" }, .{ "pause", "paused" }, .{ "resume", "running" }, .{ "stop", "stopped" } }) |step| {
        const accepted = try live.one("computers", step[0], &.{m});
        try testing.expectEqualStrings("op", str(accepted, "kind"));
        try support.waitIdle(d);
        try testing.expectEqualStrings(step[1], str(try live.one("computers", "get", &.{m}), "state"));
    }
    try expectHolds(try live.text("computers", "get", &.{m}), "name               main\n");
    try live.refused("computers", "get", &.{"99"}, .unknown_computer);
    try live.refused("computers", "ssh_info", &.{m}, .not_supported_in_mvp);
    try live.refused("computers", "ssh-info", &.{"99"}, .unknown_computer);

    // network
    _ = try live.one("network", "set_mode", &.{ m, "closed" });
    try support.waitIdle(d);
    try testing.expectEqualStrings("op", str(try live.one("network", "allow_host", &.{ m, "pypi.org" }), "kind"));
    try support.waitIdle(d);
    // A host already allowed: nothing is started, and the text says so.
    try testing.expectEqualStrings("unchanged", str(try live.one("network", "allow-host", &.{ m, "pypi.org" }), "kind"));
    try expectHolds(try live.text("network", "allow_host", &.{ m, "pypi.org" }), "Nothing was started");
    const hosts = try live.one("network", "list_hosts", &.{m});
    try testing.expectEqualStrings("pypi.org", hosts.get("allowed").?.array.items[0].string);
    _ = try live.one("network", "revoke_host", &.{ m, "pypi.org" });
    try support.waitIdle(d);
    try testing.expectEqual(@as(usize, 0), (try live.one("network", "list_hosts", &.{m})).get("allowed").?.array.items.len);
    try testing.expectEqualStrings("closed", str(try live.one("computers", "get", &.{m}), "network_mode"));
    try live.refused("network", "list_hosts", &.{"99"}, .unknown_computer);
    // A host the engine's validation refuses whatever its state: refused by name, never sent.
    try refusedUnsent(&live, "network", "revoke_host", &.{ m, "localhost" }, "localhost", .invalid_host);
    try refusedUnsent(&live, "network", "allow_host", &.{ m, "192.168.1.10" }, "192.168.1.10", .invalid_host);

    // secrets, the value given on a descriptor
    const value = "tok_0123456789";
    var fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    try sys.writeAll(fds[1], value ++ "\n");
    sys.close(fds[1]);
    const added = try live.one("secrets", "add", &.{ "github", "--host", "api.github.com", "--value-fd", num(&b2, fds[0]) });
    sys.close(fds[0]);
    try testing.expectEqualStrings("secret", str(added, "kind"));
    try testing.expectEqualStrings("github", str(dataOf(added), "name"));
    const secret = num(&b2, int(dataOf(added), "secret"));
    const attached = try live.one("secrets", "attach", &.{ secret, m, "GITHUB_TOKEN" });
    try testing.expectEqualStrings("silo-secret-1", str(dataOf(attached), "placeholder"));
    try support.waitIdle(d);
    const secrets = try live.lines("secrets", "list", &.{});
    try testing.expectEqual(@as(usize, 1), secrets.len);
    try testing.expectEqual(main, secrets[0].get("attached_computers").?.array.items[0].integer);
    try expectLacks(try live.text("secrets", "list", &.{}), "tok_");
    _ = try live.one("secrets", "detach", &.{ secret, m });
    try support.waitIdle(d);
    try live.refused("secrets", "detach", &.{ secret, m }, .invalid_input);
    _ = try live.one("secrets", "delete", &.{secret});
    try support.waitIdle(d);
    try testing.expectEqual(@as(usize, 0), (try live.lines("secrets", "list", &.{})).len);
    try testing.expectEqualStrings("No secret.\n", try live.text("secrets", "list", &.{}));
    try live.refused("secrets", "delete", &.{secret}, .unknown_secret);

    // checkpoints
    const cp1 = int(dataOf(try live.one("checkpoints", "create", &.{ m, "--label", "first" })), "checkpoint");
    try support.waitIdle(d);
    const cp2 = int(dataOf(try live.one("checkpoints", "create", &.{m})), "checkpoint");
    try support.waitIdle(d);
    _ = try live.one("checkpoints", "restore", &.{ m, num(&b2, cp1) });
    try support.waitIdle(d);
    try live.refused("checkpoints", "restore", &.{ m, "99" }, .unknown_checkpoint);
    const cp3 = int(dataOf(try live.one("checkpoints", "create", &.{m})), "checkpoint");
    try support.waitIdle(d);
    const checkpoints = try live.lines("checkpoints", "list", &.{m});
    // The restore saved where main was first: 3 descends from the second.
    try testing.expectEqual(@as(usize, 4), checkpoints.len);
    try testing.expectEqualStrings("first", str(checkpoints[0], "label"));
    try testing.expectEqual(cp2, int(checkpoints[2], "parent"));
    try testing.expectEqual(cp3, int(checkpoints[3], "id"));
    try testing.expectEqual(cp1, int(checkpoints[3], "parent"));
    for (checkpoints) |row| try expectTimeText(row, "created_at");
    try expectHolds(try live.text("checkpoints", "list", &.{m}), "first");
    const forked = try live.one("checkpoints", "fork", &.{ m, num(&b2, cp2), "fork" });
    const fork = int(dataOf(forked), "computer");
    try support.waitIdle(d);
    try live.refused("checkpoints", "fork", &.{ m, num(&b2, cp2), "fork" }, .invalid_input);
    try live.refused("checkpoints", "diff", &.{ m, num(&b2, cp1), num(&b3, cp2) }, .not_supported_in_mvp);
    try live.refused("checkpoints", "diff", &.{ "99", num(&b2, cp1), num(&b3, cp2) }, .unknown_computer);
    // A fork is a peer that names the computer and the checkpoint it was made from.
    const fork_row = try live.one("computers", "get", &.{num(&b2, fork)});
    try testing.expectEqual(main, int(fork_row, "parent_computer"));
    try testing.expectEqual(cp2, int(fork_row, "parent_checkpoint"));
    try testing.expect((try live.one("computers", "get", &.{m})).get("parent_computer").? == .null);
    try expectHolds(try live.text("computers", "get", &.{m}), "parent_computer    none\n");
    // A receipt across the fork: from a checkpoint of main at or before the fork's, to one of the
    // fork's; never from a checkpoint of main taken after it.
    const fork_cp = int(dataOf(try live.one("checkpoints", "create", &.{num(&b2, fork)})), "checkpoint");
    try support.waitIdle(d);
    var b4: [24]u8 = undefined;
    var b5: [24]u8 = undefined;
    const span = [_][]const u8{ "--computer", num(&b2, fork), "--from", num(&b3, cp1), "--to", num(&b4, fork_cp) };
    const across = try live.one("receipts", "get", &span);
    try testing.expectEqual(fork, int(across.get("summary").?.object, "computer"));
    try testing.expectEqual(cp1, int(across.get("summary").?.object, "from"));
    try testing.expectEqual(fork_cp, int(across.get("summary").?.object, "to"));
    try testing.expect(std.mem.startsWith(u8, try live.text("receipts", "export", &(span ++ [_][]const u8{ "--format", "jsonl" })), "{\"v\":2,"));
    try live.refused("receipts", "get", &.{ "--computer", num(&b2, fork), "--from", num(&b3, cp3), "--to", num(&b5, fork_cp) }, .unknown_checkpoint);
    try live.refused("receipts", "export", &.{ "--computer", num(&b2, fork), "--from", num(&b3, cp3), "--to", num(&b5, fork_cp) }, .unknown_checkpoint);

    // links: only a computer that runs and is not closed asks; main's second helper does.
    _ = try live.one("network", "set_mode", &.{ m, "limited" });
    _ = try live.one("computers", "start", &.{m});
    try support.waitIdle(d);
    for ([_][]const u8{ "https://example.com/auth", "https://example.com/auth", "https://example.com/auth?redirect_uri=http://localhost:50946/cb" }) |url| {
        try mock.observe(.{ .link_requested = .{ .computer = @fromBackingInt(@intCast(main)), .helper_gen = 2, .url = try api.Url.init(url) } });
    }
    var links: []ObjectMap = &.{};
    var tries: u32 = 0;
    while (links.len < 3) : (tries += 1) {
        if (tries > 400) return error.Timeout;
        sys.sleepMs(5);
        links = try live.lines("links", "list_pending", &.{});
    }
    try testing.expectEqualStrings("https://example.com/auth", str(links[0], "url"));
    try expectHolds(try live.text("links", "list-pending", &.{}), "https://example.com/auth");
    _ = try live.one("links", "approve", &.{num(&b2, int(links[0], "id"))});
    try testing.expectEqualStrings("link_denied", str(try live.one("links", "deny", &.{num(&b2, int(links[1], "id"))}), "kind"));
    const callback = try live.one("links", "approve", &.{num(&b2, int(links[2], "id"))});
    try testing.expectEqualStrings("link_callback", str(callback, "kind"));
    try testing.expectEqual(@as(i64, 50946), int(dataOf(callback), "host_port"));
    try support.waitIdle(d);
    try testing.expectEqualStrings("No link waits.\n", try live.text("links", "list_pending", &.{}));
    try live.refused("links", "approve", &.{num(&b2, int(links[0], "id"))}, .unknown_link);

    // ports
    const opened = try live.one("ports", "open", &.{ m, "8080", "oneshot_callback" });
    try testing.expectEqualStrings("port", str(opened, "kind"));
    const port = num(&b3, int(dataOf(opened), "port"));
    try support.waitIdle(d);
    try live.refused("ports", "open", &.{ m, "8080", "oneshot-callback" }, .port_busy);
    try live.refused("ports", "open", &.{ m, "8081", "forward" }, .not_supported_in_mvp);
    try testing.expectEqual(@as(usize, 2), (try live.lines("ports", "list", &.{})).len);
    try testing.expectEqual(@as(usize, 2), (try live.lines("ports", "list", &.{m})).len);
    try testing.expectEqual(@as(usize, 0), (try live.lines("ports", "list", &.{num(&b2, fork)})).len);
    try expectHolds(try live.text("ports", "list", &.{}), "oneshot_callback");
    _ = try live.one("ports", "close", &.{port});
    _ = try live.one("ports", "close", &.{num(&b2, int(dataOf(callback), "port"))});
    try support.waitIdle(d);
    try testing.expectEqualStrings("No port is open.\n", try live.text("ports", "list", &.{}));
    try live.refused("ports", "close", &.{port}, .unknown_port);

    // A computer is dropped once it is stopped, a fork as any other.
    _ = try live.one("computers", "start", &.{num(&b2, fork)});
    try support.waitIdle(d);
    try live.refused("computers", "drop", &.{num(&b2, fork)}, .computer_running);
    _ = try live.one("computers", "stop", &.{num(&b2, fork)});
    try support.waitIdle(d);
    _ = try live.one("computers", "drop", &.{num(&b2, fork)});
    try support.waitIdle(d);
    try testing.expectEqual(@as(usize, 1), (try live.lines("computers", "list", &.{})).len);

    // record
    const five = try live.lines("record", "query", &.{ m, "--limit", "5" });
    try testing.expectEqual(@as(usize, 5), five.len);
    try testing.expectEqualStrings("computer_added", str(five[0], "kind"));
    const control = try live.lines("record", "query", &.{ m, "--kind", "control", "--is", "fact" });
    var saw_checkpoint = false;
    for (control) |l| {
        try testing.expectEqualStrings("fact", str(l, "is"));
        if (std.mem.eql(u8, str(l, "kind"), "computer_checkpoint")) saw_checkpoint = true;
    }
    try testing.expect(saw_checkpoint);
    // Each line printed for a person starts with what it is: here, every one a fact.
    const as_text = try live.text("record", "query", &.{m});
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, as_text, "\n"), '\n');
    while (it.next()) |l| try testing.expect(std.mem.startsWith(u8, l, "fact  "));
    try testing.expectEqual(@as(usize, 0), (try live.lines("record", "query", &.{ m, "--limit", "0" })).len);
    try testing.expectEqualStrings("No line.\n", try live.text("record", "query", &.{ m, "--kind", "report" }));
    // Lines after one of them: the rest, from the next.
    const after = try live.lines("record", "query", &.{ m, "--after", num(&b2, int(five[2], "seq")), "--limit", "2" });
    try testing.expectEqual(int(five[3], "seq"), int(after[0], "seq"));
    try live.refused("record", "query", &.{ "99", "--limit", "0" }, .unknown_computer);
    const head = try live.one("record", "head", &.{m});
    try testing.expect(int(head, "seq") > 10);
    try testing.expectEqual(@as(usize, 64), str(head, "hash").len);
    try expectTimeText(head, "time");
    const verified = try live.one("record", "verify", &.{m});
    try testing.expect(verified.get("ok").?.bool);
    try live.refused("record", "head", &.{"99"}, .unknown_computer);
    try live.refused("record", "verify", &.{"99"}, .unknown_computer);
    // The engine's own record: every event, the computers' and the engine's, each line held to
    // the schema of a record line as a computer's are.
    const engine_lines = try live.lines("record", "query", &.{});
    try testing.expect(engine_lines.len > five.len);
    // Its first lines are who made the first call, as the kernel and its code say
    // (`who-can-call-the-engine-v2`), then the session it opened, which no computer's record
    // holds.
    const first_two = try live.lines("record", "query", &.{ "--kind", "control", "--limit", "2" });
    try testing.expectEqualStrings("caller", str(first_two[0], "kind"));
    // A program this build made: signed ad hoc by the linker, or not at all, never with a team.
    if (sys.is_darwin) {
        try testing.expect(first_two[0].get("caller_known").?.bool);
        try testing.expect(str(first_two[0], "path").len > 0);
        const signing = str(first_two[0], "signing");
        try testing.expect(std.mem.eql(u8, signing, "ad_hoc") or std.mem.eql(u8, signing, "unsigned"));
        try testing.expect(first_two[0].get("team_id").? == .null);
    }
    try testing.expectEqualStrings("session_registered", str(first_two[1], "kind"));
    _ = try live.lines("record", "query", &.{m});
    try testing.expect(int(try live.one("record", "head", &.{}), "seq") >= int(head, "seq"));
    try testing.expect((try live.one("record", "verify", &.{})).get("ok").?.bool);
    try expectHolds(try live.text("record", "query", &.{ "--limit", "1" }), "fact  ");
    // The engine's own record is named by leaving the computer out, never by 0.
    try badArgument(&live, "record", "query", &.{"0"}, "0");
    try badArgument(&live, "record", "verify", &.{"0"}, "0");

    // receipts: each is named by the checkpoint that ends it, the restore's save among them.
    const receipt_rows = try live.lines("receipts", "list", &.{m});
    try testing.expectEqual(@as(usize, 4), receipt_rows.len);
    for (receipt_rows) |row| {
        try expectTimeText(row, "started");
        try expectTimeText(row, "ended");
    }
    try testing.expectEqual(@as(usize, 0), (try live.lines("receipts", "list", &.{ m, "--since", "2262-01-01T00:00:00Z" })).len);
    const receipt = try live.one("receipts", "get", &.{num(&b2, cp2)});
    try testing.expectEqual(cp2, int(receipt.get("summary").?.object, "id"));
    try expectTimeText(receipt.get("summary").?.object, "started");
    try testing.expectEqual(@as(i64, 0), int(receipt, "omitted_facts"));
    const between = try live.one("receipts", "get", &.{ "--computer", m, "--from", num(&b2, cp1), "--to", num(&b3, cp3) });
    try testing.expectEqual(cp3, int(between.get("summary").?.object, "to"));
    const receipt_text = try live.text("receipts", "get", &.{num(&b2, cp2)});
    try expectHolds(receipt_text, "Facts, which Silo saw from outside the computer:");
    try expectHolds(receipt_text, "Gaps, what the record is missing:");
    try expectLacks(receipt_text, "unverified");
    try expectLacks(receipt_text, "Not shown");
    try testing.expect(std.mem.startsWith(u8, try live.text("receipts", "export", &.{num(&b2, cp2)}), "# Receipt 2\n"));
    try live.refused("receipts", "get", &.{"99"}, .unknown_receipt);
    try live.refused("receipts", "get", &.{ "--computer", m, "--from", "98", "--to", "99" }, .unknown_checkpoint);
    try live.refused("receipts", "list", &.{"99"}, .unknown_computer);
    try live.refused("receipts", "export", &.{ "99", "--format", "jsonl" }, .unknown_receipt);

    // The whole state, as one line and for a person.
    const snap = try live.one("engine", "snapshot", &.{});
    try testing.expectEqual(@as(i64, @intCast(r.engine.state().ring.last)), int(snap, "seq"));
    try testing.expectEqual(@as(usize, 1), snap.get("computers").?.array.items.len);
    try expectHolds(try live.text("engine", "snapshot", &.{}), "computers (1)\n");

    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Exit codes, and errors as JSON lines
// ---------------------------------------------------------------------------------------------

test "the program ends with 0, 1, 2 or 3, and says why on standard error" {
    var tmp = try support.TmpDir.make("cmd-exit");
    defer tmp.remove();
    var manifest = try Manifest.load();
    defer manifest.deinit();

    {
        const ran = try runProgram(&.{"--version"}, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings(std.fmt.comptimePrint("silo 0.0.0, protocol {d}\n", .{api.version}), ran.out);
    }
    // Wrong command lines: 2, before any engine is asked.
    for ([_][]const []const u8{
        &.{},
        &.{"computers"},
        &.{ "computers", "get" },
        &.{ "computers", "get", "one" },
        &.{ "computers", "list", "--verbose" },
        &.{ "--data", tmp.path(), "receipts", "export", "2", "--format", "bundle" },
    }) |args| {
        const ran = try runProgram(args, null);
        defer ran.deinit();
        try ran.expectCode(2);
        try testing.expectEqualStrings("", ran.out);
        try testing.expect(std.mem.startsWith(u8, ran.err, "silo: "));
    }
    // No engine answers: 3, and as a JSON line with --json.
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "engine", "status" }, null);
        defer ran.deinit();
        try ran.expectCode(3);
        try expectHolds(ran.err, "No engine answers");
    }
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "list", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(3);
        try testing.expectEqualStrings("", ran.out);
        try manifest.expectErrorHolds(ran.err);
        try expectHolds(ran.err, "\"error\":\"engine_unreachable\",\"exit\":3");
    }
    {
        const ran = try runProgram(&.{ "computers", "get", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(2);
        try manifest.expectErrorHolds(ran.err);
        try expectHolds(ran.err, "\"error\":\"usage\",\"exit\":2");
    }
    // A text the engine's validation refuses whatever its state: refused by name, 1, before any
    // engine is asked. No engine runs here, and none is reached.
    for ([_]struct { args: []const []const u8, says: []const u8 }{
        .{ .args = &.{ "network", "allow_host", "1", "192.168.1.10", "--json" }, .says = "\"error\":\"invalid_host\",\"exit\":1" },
        .{ .args = &.{ "network", "revoke-host", "1", "localhost", "--json" }, .says = "\"error\":\"invalid_host\",\"exit\":1" },
        .{ .args = &.{ "computers", "setup", "Main", "open", "--json" }, .says = "\"error\":\"invalid_input\",\"exit\":1" },
        .{ .args = &.{ "secrets", "attach", "1", "1", "lower", "--json" }, .says = "\"error\":\"invalid_input\",\"exit\":1" },
        .{ .args = &.{ "checkpoints", "create", "1", "--label", "tab\there", "--json" }, .says = "\"error\":\"invalid_input\",\"exit\":1" },
        .{ .args = &.{ "network", "allow_host", "1", "192.168.1.10" }, .says = "invalid_host" },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", tmp.path() });
        try full.appendSlice(gpa, case.args);
        const ran = try runProgram(full.items, null);
        defer ran.deinit();
        try ran.expectCode(1);
        try testing.expectEqualStrings("", ran.out);
        try expectHolds(ran.err, case.says);
        try expectLacks(ran.err, "No engine answers");
        if (std.mem.eql(u8, case.args[case.args.len - 1], "--json")) try manifest.expectErrorHolds(ran.err);
    }
    // A wrong command line is said before a refused text: 2.
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "network", "allow_host", "1", "192.168.1.10", "--bogus", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, "\"error\":\"usage\",\"exit\":2");
    }

    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // The engine refuses by name: 1.
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "get", "99" }, null);
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "unknown_computer");
    }
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "start", "99", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(1);
        try manifest.expectErrorHolds(ran.err);
        try expectHolds(ran.err, "\"error\":\"unknown_computer\",\"exit\":1");
    }
    {
        const ran = try runProgram(&.{ "--data", tmp.path(), "computers", "list", "--json" }, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings("", ran.out);
        try testing.expectEqualStrings("", ran.err);
    }
    // The manifest and the schemas, from the program itself.
    {
        const ran = try runProgram(&.{"--llms"}, null);
        defer ran.deinit();
        try ran.expectCode(0);
        const parsed = try std.json.parseFromSlice(Value, gpa, ran.out, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("silo", parsed.value.object.get("program").?.string);
    }
    {
        const ran = try runProgram(&.{ "--schema", "computers", "setup" }, null);
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ran.out, "\n"));
        const parsed = try std.json.parseFromSlice(Value, gpa, ran.out, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("silo computers setup", parsed.value.object.get("title").?.string);
    }
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Secrets
// ---------------------------------------------------------------------------------------------

test "secrets add reads the value from standard input, prints it nowhere and leaves it in no file" {
    var tmp = try support.TmpDir.make("cmd-secret");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const value = "ghp_CMDVALUE_0123456789abcdef";
    const args = [_][]const u8{ "--data", tmp.path(), "secrets", "add", "github", "--host", "api.github.com", "--value-stdin" };
    for (args) |a| try expectLacks(a, "CMDVALUE");
    {
        const ran = try runProgram(&args, value ++ "\n");
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "Added secret 1, github, which Silo sends only to api.github.com.");
        try expectLacks(ran.out, "CMDVALUE");
        try expectLacks(ran.err, "CMDVALUE");
    }
    // A second add of the name is refused, and its value goes nowhere either.
    {
        const ran = try runProgram(&(args ++ [_][]const u8{"--json"}), value ++ "_other");
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "duplicate_secret_name");
        try expectLacks(ran.out, "CMDVALUE");
        try expectLacks(ran.err, "CMDVALUE");
    }
    // Every way the value cannot be read ends with 2, before the engine is asked.
    const too_long: [4097]u8 = @splat('v');
    for ([_]struct { stdin: ?[]const u8, extra: []const []const u8, says: []const u8 }{
        .{ .stdin = "", .extra = &.{"--value-stdin"}, .says = "empty" },
        .{ .stdin = "\n", .extra = &.{"--value-stdin"}, .says = "empty" },
        .{ .stdin = &too_long, .extra = &.{"--value-stdin"}, .says = "longer than 4096 bytes" },
        .{ .stdin = null, .extra = &.{}, .says = "not a terminal" },
        .{ .stdin = null, .extra = &.{ "--value", "ghp_CMDVALUE_arg" }, .says = "never given as an argument" },
        .{ .stdin = null, .extra = &.{"--value=ghp_CMDVALUE_arg"}, .says = "never given as an argument" },
        .{ .stdin = null, .extra = &.{"ghp_CMDVALUE_arg"}, .says = "never an argument" },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", tmp.path(), "secrets", "add", "other", "--host", "api.github.com" });
        try full.appendSlice(gpa, case.extra);
        const ran = try runProgram(full.items, case.stdin);
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, case.says);
        try expectLacks(ran.err, "CMDVALUE");
        try expectLacks(ran.out, "CMDVALUE");
    }
    // A name or a host the engine refuses is refused by name, said before the engine is reached
    // and before the value is read: 1, even with no engine there.
    var no_engine = try support.TmpDir.make("cmd-secret-none");
    defer no_engine.remove();
    for ([_]struct { args: []const []const u8, code: api.ErrorCode }{
        .{ .args = &.{ "secrets", "add", "bad name", "--host", "api.github.com", "--value-stdin", "--json" }, .code = .invalid_input },
        .{ .args = &.{ "secrets", "add", "github", "--host", "localhost", "--value-stdin", "--json" }, .code = .invalid_host },
        .{ .args = &.{ "secrets", "add", "github", "--host", "api.github.com", "--host", "10.0.0.1", "--value-stdin", "--json" }, .code = .invalid_host },
        .{ .args = &.{ "secrets", "add", "github", "--host", "api.github.com", "--host", "api.github.com", "--value-stdin", "--json" }, .code = .invalid_input },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "--data", no_engine.path() });
        try full.appendSlice(gpa, case.args);
        const ran = try runProgram(full.items, value ++ "\n");
        defer ran.deinit();
        try ran.expectCode(1);
        var buf: [64]u8 = undefined;
        try expectHolds(ran.err, try std.fmt.bufPrint(&buf, "\"error\":\"{s}\",\"exit\":1", .{@tagName(case.code)}));
        try expectLacks(ran.err, "CMDVALUE");
        // A word given to `secrets add` is never repeated.
        try expectLacks(ran.err, "bad name");
    }
    // With no engine, nothing is read: 3.
    {
        const ran = try runProgram(&.{ "--data", no_engine.path(), "secrets", "add", "github", "--host", "api.github.com", "--value-stdin" }, value ++ "\n");
        defer ran.deinit();
        try ran.expectCode(3);
        try expectLacks(ran.err, "CMDVALUE");
    }
    const listed = try runIn(tmp.path(), &.{ "secrets", "list", "--json" }, .{});
    defer listed.deinit();
    try listed.expectCode(0);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed.out, "\n"));
    try expectLacks(listed.out, "CMDVALUE");
    stopped = true;
    try r.stop(gpa);
    // The value is in no file of the engine's data.
    var found: sys.PathBuf = undefined;
    if (try support.findInFiles(gpa, tmp.path(), "CMDVALUE", &found)) |path| {
        std.debug.print("the value is in {s}\n", .{path});
        return error.TestUnexpectedResult;
    }
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;

fn echoIsOff(fd: sys.Fd) bool {
    var t: sys.Termios = undefined;
    if (sys.tcgetattr(fd, &t) != 0) return false;
    return !t.lflag.ECHO;
}

test "with no engine, nobody is asked for a secret's value" {
    var none = try support.TmpDir.make("cmd-tty-none");
    defer none.remove();
    const pty = try Pty.open();
    defer pty.close();
    const ran = try runIn(none.path(), &.{ "secrets", "add", "typed", "--host", "api.github.com" }, .{ .stdin = pty.terminal });
    defer ran.deinit();
    try ran.expectCode(3);
    try expectLacks(ran.err, "Value of the secret");
    try testing.expect(!echoIsOff(pty.terminal));
    // A host the engine refuses: refused by name before the prompt, with no engine reached.
    const bad = try runIn(none.path(), &.{ "secrets", "add", "typed", "--host", "192.168.1.10", "--json" }, .{ .stdin = pty.terminal });
    defer bad.deinit();
    try bad.expectCode(1);
    try expectHolds(bad.err, "\"error\":\"invalid_host\",\"exit\":1");
    try expectLacks(bad.err, "Value of the secret");
    try testing.expect(!echoIsOff(pty.terminal));
}

test "a value typed at the prompt is not shown, and the terminal's echo comes back after" {
    var tmp = try support.TmpDir.make("cmd-tty");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    // A terminal whose window reads what it is sent, as a real one does.
    const pty = try Pty.open();
    defer pty.close();
    const terminal = pty.terminal;
    try testing.expect(!echoIsOff(terminal));

    const Run = struct {
        data: []const u8,
        stdin: sys.Fd,
        ran: ?Ran = null,
        fn go(self: *@This()) void {
            self.ran = runIn(self.data, &.{ "secrets", "add", "typed", "--host", "api.github.com" }, .{ .stdin = self.stdin }) catch null;
        }
    };
    var run: Run = .{ .data = tmp.path(), .stdin = terminal };
    const thread = try std.Thread.spawn(.{}, Run.go, .{&run});
    // The value is typed once the prompt has turned the echo off.
    try pty.waitEchoOff();
    try sys.writeAll(pty.master, "ghp_TYPED_VALUE\n");
    thread.join();
    const ran = run.ran orelse return error.TestUnexpectedResult;
    defer ran.deinit();
    try ran.expectCode(0);
    try expectHolds(ran.err, "Value of the secret typed (what you type is not shown): ");
    try expectHolds(ran.out, "Added secret 1, typed");
    // What the terminal showed holds nothing of the value, and its echo is back.
    try expectLacks(pty.shown(), "TYPED");
    try testing.expect(!echoIsOff(terminal));
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Receipts: the bytes of libsilo_client
// ---------------------------------------------------------------------------------------------

fn cStr(s: []const u8) silo.SiloStr {
    return .{ .ptr = s.ptr, .len = s.len };
}

fn cExport(h: silo.SiloClient, receipt: u64, format: api.ExportFormat, record: bool, diffs: bool, dest: []const u8) ![]u8 {
    var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
    var st = silo.silo_receipts_export(h, receipt, @backingInt(format), record, diffs, cStr(dest), &out);
    defer _ = silo.silo_buf_free(&st.message);
    try testing.expectEqual(@as(i32, 0), st.code);
    defer _ = silo.silo_buf_free(&out);
    return gpa.dupe(u8, if (out.ptr) |p| p[0..out.len] else "");
}

test "receipts export prints the bytes libsilo_client hands the app" {
    var tmp = try support.TmpDir.make("cmd-receipt");
    defer tmp.remove();
    var out_dir = try support.TmpDir.make("cmd-receipt-out");
    defer out_dir.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const d = tmp.path();
    for ([_][]const []const u8{
        &.{ "computers", "setup", "main", "limited" },
        &.{ "checkpoints", "create", "1", "--label", "before" },
        &.{ "network", "allow_host", "1", "pypi.org" },
        &.{ "checkpoints", "create", "1" },
    }) |args| {
        const ran = try runIn(d, args, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(d);
    }

    silo.useAllocator(gpa);
    try testing.expectEqual(@as(i32, 0), silo.silo_client_init().code);
    defer {
        _ = silo.silo_client_deinit();
        silo.useAllocator(null);
    }
    var h: silo.SiloClient = 0;
    try testing.expectEqual(@as(i32, 0), silo.silo_client_open(cStr(d), &h).code);
    defer _ = silo.silo_client_close(h);

    for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
        for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true }, .{ true, true } }) |with| {
            const want = try cExport(h, 2, format, with[0], with[1], "");
            defer gpa.free(want);
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.appendSlice(gpa, &.{ "receipts", "export", "2", "--format", @tagName(format) });
            if (with[0]) try args.append(gpa, "--include-record");
            if (with[1]) try args.append(gpa, "--include-diffs");
            const ran = try runIn(d, args.items, .{});
            defer ran.deinit();
            try ran.expectCode(0);
            try testing.expectEqualStrings(want, ran.out);
            // With --json, one line whose text is the same bytes.
            try args.append(gpa, "--json");
            const as_json = try runIn(d, args.items, .{});
            defer as_json.deinit();
            try as_json.expectCode(0);
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, as_json.out, "\n"));
            const parsed = try std.json.parseFromSlice(Value, gpa, as_json.out, .{});
            defer parsed.deinit();
            try testing.expectEqualStrings("text", parsed.value.object.get("kind").?.string);
            try testing.expectEqualStrings(want, parsed.value.object.get("data").?.string);
        }
    }
    // A span between two checkpoints, as libsilo_client exports it too.
    for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
        var out: silo.SiloBuf = .{ .ptr = null, .len = 0 };
        var st = silo.silo_receipts_export_between(h, 1, 1, 2, @backingInt(format), true, false, cStr(""), &out);
        defer _ = silo.silo_buf_free(&st.message);
        try testing.expectEqual(@as(i32, 0), st.code);
        defer _ = silo.silo_buf_free(&out);
        const ran = try runIn(d, &.{ "receipts", "export", "--computer", "1", "--from", "1", "--to", "2", "--format", @tagName(format), "--include-record" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqualStrings(if (out.ptr) |ptr| ptr[0..out.len] else "", ran.out);
    }
    // A bundle written by the engine for the command and for the C interface holds the same.
    var c_dest_buf: sys.PathBuf = undefined;
    const c_dest = try out_dir.sub(&c_dest_buf, "from-c");
    const written = try cExport(h, 2, .bundle, true, true, c_dest);
    defer gpa.free(written);
    try expectHolds(written, "\"kind\":\"written\"");
    var cmd_dest_buf: sys.PathBuf = undefined;
    const cmd_dest = try out_dir.sub(&cmd_dest_buf, "from-command");
    {
        const ran = try runIn(d, &.{ "receipts", "export", "2", "--format", "bundle", "--include-record", "--include-diffs", "--dest-path", cmd_dest, "--json" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try expectHolds(ran.out, "{\"v\":3,\"kind\":\"written\",\"data\":\"");
    }
    for ([_][]const u8{ "receipt.md", "record.jsonl", "diffs.json" }) |file| {
        var a_buf: sys.PathBuf = undefined;
        var b_buf: sys.PathBuf = undefined;
        const a = try sys.readFileAlloc(gpa, try sys.pathZ(&a_buf, "{s}/{s}", .{ c_dest, file }), 1 << 20);
        defer gpa.free(a);
        const b = try sys.readFileAlloc(gpa, try sys.pathZ(&b_buf, "{s}/{s}", .{ cmd_dest, file }), 1 << 20);
        defer gpa.free(b);
        try testing.expectEqualStrings(a, b);
    }
    // A bundle needs a path; the engine refuses one inside its own data.
    {
        const ran = try runIn(d, &.{ "receipts", "export", "2", "--format", "bundle" }, .{});
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, "--format bundle needs --dest-path");
    }
    {
        var inside_buf: sys.PathBuf = undefined;
        const ran = try runIn(d, &.{ "receipts", "export", "2", "--format", "bundle", "--dest-path", try tmp.sub(&inside_buf, "export") }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "not_allowed");
    }
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

/// Lines read from a pipe the command writes to, as they come.
const PipeLines = struct {
    fd: sys.Fd,
    got: std.ArrayList(u8) = .empty,

    fn deinit(self: *PipeLines) void {
        self.got.deinit(gpa);
    }

    /// Reads until what came holds `needle`, for at most `ms`.
    fn waitFor(self: *PipeLines, needle: []const u8, ms: u32) !void {
        var waited: u32 = 0;
        while (std.mem.indexOf(u8, self.got.items, needle) == null) {
            if (waited >= ms) {
                std.debug.print("never came: {s}\nwhat came:\n{s}\n", .{ needle, self.got.items });
                return error.Timeout;
            }
            if (!try io.socket.pollReadable(self.fd, 50)) {
                waited += 50;
                continue;
            }
            var buf: [4096]u8 = undefined;
            const n = try sys.readSome(self.fd, &buf);
            if (n == 0) return error.EndOfStream;
            try self.got.appendSlice(gpa, buf[0..n]);
        }
    }
};

test "engine follow prints the whole state, each event, and a resync and the state again when the engine comes back" {
    var tmp = try support.TmpDir.make("cmd-follow");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const d = tmp.path();
    {
        const ran = try runIn(d, &.{ "computers", "setup", "main", "limited" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(d);
    }
    var fds: [2]sys.Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer sys.close(fds[0]);
    var stop: std.atomic.Value(bool) = .init(false);
    const Follow = struct {
        data: []const u8,
        fd: sys.Fd,
        stop: *const std.atomic.Value(bool),
        ran: ?Ran = null,
        fn go(self: *@This()) void {
            var buf: [256]u8 = undefined;
            var w: command.FdWriter = .init(self.fd, &buf);
            self.ran = runIn(self.data, &.{ "engine", "follow", "--json", "--timeout-ms", "60000" }, .{ .stop = self.stop, .out = &w.interface }) catch null;
            sys.close(self.fd);
        }
    };
    var follow: Follow = .{ .data = d, .fd = fds[1], .stop = &stop };
    const thread = try std.Thread.spawn(.{}, Follow.go, .{&follow});
    var lines: PipeLines = .{ .fd = fds[0] };
    defer lines.deinit();
    var joined = false;
    defer if (!joined) {
        stop.store(true, .release);
        thread.join();
    };

    // The whole state first, then the events of a change.
    try lines.waitFor("{\"v\":3,\"kind\":\"state\",\"data\":{\"history\":", 10_000);
    {
        const ran = try runIn(d, &.{ "network", "allow_host", "1", "crates.io" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
    }
    try lines.waitFor("\"kind\":\"host_allowed\",\"data\":{\"computer\":1,\"host\":\"crates.io\"}", 10_000);
    // The engine stops and comes back: the follower says resync, then gives the whole state.
    try r.stop(gpa);
    stopped = true;
    r = try support.Running.start(gpa, .{ .data = d, .driver = mock.driver() });
    stopped = false;
    try lines.waitFor("{\"v\":3,\"kind\":\"resync\",\"data\":{\"history\":", 20_000);
    const after_resync = std.mem.indexOf(u8, lines.got.items, "\"kind\":\"resync\"").?;
    try lines.waitFor("\"kind\":\"state\"", 10_000);
    try testing.expect(std.mem.lastIndexOf(u8, lines.got.items, "\"kind\":\"state\"").? > after_resync);

    stop.store(true, .release);
    thread.join();
    joined = true;
    const ran = follow.ran orelse return error.TestUnexpectedResult;
    defer ran.deinit();
    try ran.expectCode(0);
    try testing.expectEqualStrings("", ran.err);
    // Every line is one JSON object that holds to the schema of follow's lines.
    var manifest = try Manifest.load();
    defer manifest.deinit();
    try manifest.expectLinesHold("engine", "follow", lines.got.items);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    _ = try jsonLines(arena_state.allocator(), lines.got.items);

    // As text, with a time limit, it says where it starts from and ends by itself.
    const text_run = try runIn(d, &.{ "engine", "follow", "--timeout-ms", "300" }, .{});
    defer text_run.deinit();
    try text_run.expectCode(0);
    try testing.expect(std.mem.startsWith(u8, text_run.out, "Following the engine from event "));
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// --llms and --schema
// ---------------------------------------------------------------------------------------------

/// The words of a command line made from a schema-valid input of `action`.
fn commandLineOf(a: std.mem.Allocator, action: table.Action, form: ?[]const []const u8, words: *std.ArrayList([]const u8)) !void {
    const s = table.specOf(action);
    try words.append(a, @tagName(table.groupOf(action)));
    try words.append(a, table.nameOf(action));
    for (s.params) |*p| {
        const wanted = if (form) |names| for (names) |n| {
            if (std.mem.eql(u8, n, p.name)) break true;
        } else false else p.required;
        if (!wanted) continue;
        const value: []const u8 = switch (p.value) {
            .id => "7",
            .text => switch (p.rule) {
                .env_var => "X",
                // A host's schema has no pattern: its description asks for a public name, which
                // has two labels at least.
                .host => "x.org",
                .any, .computer_name, .secret_name, .label => "x",
            },
            .choice => |ws| ws[0],
            .number => |range| if (range.min == 0) "0" else "1",
            .time => "2026-11-30T09:00:00Z",
            .path => "/tmp/x",
            .fd => "0",
            .on => "",
        };
        if (p.flag) {
            var buf: [64]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try command.help.writeParamName(&w, p);
            try words.append(a, try a.dupe(u8, w.buffered()));
            if (value.len > 0) try words.append(a, value);
        } else try words.append(a, value);
    }
}

test "a command line made from each action's schema reads, and one without a required word does not" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var schemas = try runArgs(&.{"--schema"}, .{});
    defer schemas.deinit();
    try schemas.expectCode(0);
    // One schema per action, each one line, each naming the action in its title.
    try testing.expectEqual(std.enums.values(table.Action).len, std.mem.count(u8, schemas.out, "\n"));
    for (std.enums.values(table.Action)) |action| {
        const s = table.specOf(action);
        var title_buf: [64]u8 = undefined;
        try expectHolds(schemas.out, try std.fmt.bufPrint(&title_buf, "\"title\":\"silo {s} {s}\"", .{ @tagName(table.groupOf(action)), table.nameOf(action) }));
        const forms: []const ?[]const []const u8 = if (s.forms.len == 0) &.{null} else blk: {
            const list = try a.alloc(?[]const []const u8, s.forms.len);
            for (s.forms, list) |f, *l| l.* = f;
            break :blk list;
        };
        for (forms) |form| {
            var words: std.ArrayList([]const u8) = .empty;
            try commandLineOf(a, action, form, &words);
            switch (command.parse.parse(words.items).what) {
                .run => |p| try testing.expectEqual(action, p.action),
                .help, .version, .llms, .schema, .usage, .proxy => {
                    for (words.items) |w| std.debug.print("{s} ", .{w});
                    std.debug.print("does not read\n", .{});
                    return error.TestUnexpectedResult;
                },
            }
            for (2..words.items.len) |drop| {
                if (std.mem.startsWith(u8, words.items[drop], "--")) continue;
                var fewer: std.ArrayList([]const u8) = .empty;
                try fewer.appendSlice(a, words.items[0..drop]);
                try fewer.appendSlice(a, words.items[drop + 1 ..]);
                switch (command.parse.parse(fewer.items).what) {
                    .usage => {},
                    .run, .help, .version, .llms, .schema, .proxy => {
                        for (fewer.items) |w| std.debug.print("{s} ", .{w});
                        std.debug.print("still reads\n", .{});
                        return error.TestUnexpectedResult;
                    },
                }
            }
        }
    }
    // A group's schemas, and one action's.
    const group = try runArgs(&.{ "--schema", "network" }, .{});
    defer group.deinit();
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, group.out, "\n"));

    // A bundle needs --dest-path: the schema says it as the parser holds to it.
    const exported = try runArgs(&.{ "--schema", "receipts", "export" }, .{});
    defer exported.deinit();
    try exported.expectCode(0);
    const schema = try std.json.parseFromSlice(Value, a, exported.out, .{});
    for ([_]struct { input: []const u8, args: []const []const u8, holds: bool }{
        .{ .input = "{\"receipt\":2,\"format\":\"bundle\"}", .args = &.{ "receipts", "export", "2", "--format", "bundle" }, .holds = false },
        .{ .input = "{\"receipt\":2,\"format\":\"bundle\",\"dest_path\":\"/tmp/b\"}", .args = &.{ "receipts", "export", "2", "--format", "bundle", "--dest-path", "/tmp/b" }, .holds = true },
        .{ .input = "{\"receipt\":2,\"format\":\"jsonl\"}", .args = &.{ "receipts", "export", "2", "--format", "jsonl" }, .holds = true },
        .{ .input = "{\"receipt\":2}", .args = &.{ "receipts", "export", "2" }, .holds = true },
    }) |case| {
        const input = try std.json.parseFromSlice(Value, a, case.input, .{});
        const v = violation(schema.value, input.value);
        if ((v == null) != case.holds) {
            std.debug.print("{s}: {s}\n", .{ case.input, v orelse "holds" });
            return error.TestUnexpectedResult;
        }
        const reads = switch (command.parse.parse(case.args).what) {
            .run => true,
            .usage, .help, .version, .llms, .schema, .proxy => false,
        };
        try testing.expectEqual(case.holds, reads);
    }
}

/// A value of `T` with every field set: `alt` picks the other case of each optional and union.
fn sample(comptime T: type, out: *T, comptime alt: bool) void {
    @setEvalBranchQuota(1_000_000);
    if (T == api.HistoryId) {
        out.* = @fromBackingInt(0xfeed);
        return;
    }
    if (comptime command.text.isText(T)) {
        out.* = T.init("pypi.org") catch unreachable;
        return;
    }
    if (comptime command.text.isList(T)) {
        out.len = 0;
        if (!alt) {
            sample(T.Item, &out.items[0], alt);
            out.len = 1;
        }
        return;
    }
    switch (@typeInfo(T)) {
        .void => {},
        .bool => out.* = alt,
        .int => out.* = if (alt) std.math.maxInt(T) else 3,
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => out.* = @fromBackingInt(7),
            .exhaustive => out.* = @field(T, e.field_names[if (alt) e.field_names.len - 1 else 0]),
        },
        .optional => |o| if (alt) {
            out.* = null;
        } else {
            var inner: o.child = undefined;
            sample(o.child, &inner, alt);
            out.* = inner;
        },
        .array => |arr| for (out) |*item| sample(arr.child, item, alt),
        .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| sample(F, &@field(out.*, name), alt),
        .@"union" => |u| {
            const name = u.field_names[if (alt) u.field_names.len - 1 else 0];
            var payload: @FieldType(T, name) = undefined;
            sample(@FieldType(T, name), &payload, alt);
            out.* = @unionInit(T, name, payload);
        },
        else => @compileError("no sample of " ++ @typeName(T)),
    }
}

test "every value of the protocol the command prints holds to the schema --llms gives it, and a line that does not is caught" {
    var manifest = try Manifest.load();
    defer manifest.deinit();
    inline for (comptime std.enums.values(table.Action)) |action| {
        const T = table.Line(action);
        const printed_whole = comptime !command.text.isList(T) and T != table.RecordLine and T != table.FollowLine and T != table.ExportLine and T != engine.core.projection.Projection;
        if (printed_whole) {
            inline for (.{ false, true }) |alt| {
                const v = try gpa.create(T);
                defer gpa.destroy(v);
                sample(T, v, alt);
                var aw: std.Io.Writer.Allocating = .init(gpa);
                defer aw.deinit();
                try command.jsonl.line(&aw.writer, T, v);
                try manifest.expectLinesHold(@tagName(table.groupOf(action)), table.nameOf(action), aw.written());
            }
        }
    }
    // The whole state: a fixture of the core's, as one line.
    const state = try gpa.create(engine.core.State);
    defer gpa.destroy(state);
    engine.core.invariants.fixture(state);
    const whole = try gpa.create(engine.core.projection.Projection);
    defer gpa.destroy(whole);
    whole.fill(state);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try command.jsonl.line(&aw.writer, engine.core.projection.Projection, whole);
    try manifest.expectLinesHold("engine", "snapshot", aw.written());
    aw.clearRetainingCapacity();
    try command.jsonl.followState(&aw.writer, whole);
    try manifest.expectLinesHold("engine", "follow", aw.written());

    // Lines that do not hold are caught: the check catches what it is for.
    for ([_][]const u8{
        "{\"v\":3,\"version\":3,\"history\":\"00\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\",\"computers_count\":1}",
        "{\"v\":3,\"version\":3,\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"asleep\",\"computers_count\":1}",
        "{\"v\":3,\"version\":3,\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\"}",
        "{\"v\":1,\"version\":2,\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\",\"computers_count\":1}",
        "{\"v\":3,\"version\":3,\"history\":\"0000000000000000000000000000feed\",\"event_seq\":4,\"recorder_acked_seq\":4,\"recorder_state\":\"running\",\"computers_count\":1,\"extra\":0}",
    }) |bad| {
        const schema = (try manifest.action("engine", "status")).get("output").?.object.get("line").?;
        const line = try std.json.parseFromSlice(Value, gpa, bad, .{});
        defer line.deinit();
        try testing.expect(violation(schema, line.value) != null);
    }
}

// ---------------------------------------------------------------------------------------------
// What the reviews found, each shown failing before it was fixed
// ---------------------------------------------------------------------------------------------

/// The bytes of every file under `dir`, in all.
fn treeSize(dir: [:0]const u8) !u64 {
    const names = try sys.listDir(gpa, dir);
    defer sys.freeNames(gpa, names);
    var total: u64 = 0;
    for (names) |n| {
        var buf: sys.PathBuf = undefined;
        const child = try sys.pathZ(&buf, "{s}/{s}", .{ dir, n });
        const info = try sys.stat(child);
        switch (info.kind) {
            .directory => total += try treeSize(child),
            .file => total += info.size,
            .socket, .symlink, .other => {},
        }
    }
    return total;
}

/// Waits until the recorder has written every event the engine put out.
fn waitRecorded(live: *const Live) !void {
    var tries: u32 = 0;
    while (tries < 400) : (tries += 1) {
        const status = try live.one("engine", "status", &.{});
        if (int(status, "recorder_acked_seq") == int(status, "event_seq")) return;
        sys.sleepMs(5);
    }
    return error.Timeout;
}

test "a read registers no session: the engine's events and its record stay as they were" {
    var tmp = try support.TmpDir.make("cmd-reads");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const live: Live = .{ .data = tmp.path(), .manifest = &manifest, .arena = arena_state.allocator() };
    _ = try live.one("computers", "setup", &.{ "main", "limited" });
    try support.waitIdle(tmp.path());
    try waitRecorded(&live);
    var record_buf: sys.PathBuf = undefined;
    const record = try tmp.sub(&record_buf, "record");
    const before = int(try live.one("engine", "status", &.{}), "event_seq");
    const size = try treeSize(record);
    for (0..2) |_| {
        for ([_][2][]const u8{
            .{ "engine", "status" },      .{ "engine", "snapshot" }, .{ "computers", "list" }, .{ "secrets", "list" },
            .{ "links", "list_pending" }, .{ "ports", "list" },
        }) |read| _ = try live.lines(read[0], read[1], &.{});
        for ([_][2][]const u8{
            .{ "computers", "get" }, .{ "network", "list_hosts" }, .{ "checkpoints", "list" }, .{ "record", "query" },
            .{ "record", "head" },   .{ "record", "verify" },      .{ "receipts", "list" },
        }) |read| _ = try live.lines(read[0], read[1], &.{"1"});
        // The engine's own record, read whole.
        for ([_][2][]const u8{ .{ "record", "query" }, .{ "record", "head" }, .{ "record", "verify" } }) |read| _ = try live.lines(read[0], read[1], &.{});
    }
    try testing.expectEqual(before, int(try live.one("engine", "status", &.{}), "event_seq"));
    try testing.expectEqual(size, try treeSize(record));
    // A call that changes the state is what moves the engine on.
    _ = try live.one("network", "allow_host", &.{ "1", "pypi.org" });
    try support.waitIdle(tmp.path());
    try testing.expect(int(try live.one("engine", "status", &.{}), "event_seq") > before);
    stopped = true;
    try r.stop(gpa);
}

fn expectAcceptedCall(reply: api.Reply) !void {
    switch (reply) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("refused: {t}\n", .{code});
            return error.TestUnexpectedResult;
        },
    }
}

/// How many sessions the engine's own record says were registered, once the recorder caught up.
/// A session evicted fails the test.
fn sessionsInRecord(live: *const Live) !usize {
    try waitRecorded(live);
    var registered: usize = 0;
    for (try live.lines("record", "query", &.{})) |line| {
        const kind = str(line, "kind");
        if (std.mem.eql(u8, kind, "session_evicted")) {
            std.debug.print("a session was evicted: seq {d}\n", .{int(line, "seq")});
            return error.TestUnexpectedResult;
        }
        if (std.mem.eql(u8, kind, "session_registered")) registered += 1;
    }
    return registered;
}

test "as many reads as the engine holds sessions, and one more, evict no session" {
    var tmp = try support.TmpDir.make("cmd-sessions");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const d = tmp.path();
    // The app's client, and the session it opened.
    const app = try client_mod.Client.open(gpa, d, .{ .role = .app });
    defer app.close();
    const setup: api.MutationCall = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } };
    try expectAcceptedCall(try app.call(&setup));
    try support.waitIdle(d);
    const session = app.session;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var manifest = try Manifest.load();
    defer manifest.deinit();
    const live: Live = .{ .data = d, .manifest = &manifest, .arena = arena_state.allocator() };
    const before = try sessionsInRecord(&live);
    const reads = [_][]const []const u8{
        &.{ "computers", "list", "--json" },
        &.{ "engine", "status", "--json" },
        &.{ "record", "query", "--json", "--limit", "1" },
        &.{ "engine", "snapshot", "--json" },
    };
    for (0..engine.core.limits.sessions + 1) |i| {
        const ran = try runIn(d, reads[i % reads.len], .{});
        defer ran.deinit();
        try ran.expectCode(0);
    }
    // No read registered a session, and none was evicted.
    try testing.expectEqual(before, try sessionsInRecord(&live));
    // The app's session is still the engine's: its next call is carried out in it.
    const allow: api.MutationCall = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } };
    try expectAcceptedCall(try app.call(&allow));
    try testing.expectEqual(session, app.session);
    try testing.expect(!app.unresolved);
    stopped = true;
    try r.stop(gpa);
}

/// An engine with main set up and two checkpoints taken of it: receipts 1 and 2.
const WithReceipts = struct {
    tmp: support.TmpDir,
    mock: drivers.MockDriver = .{},
    r: *support.Running = undefined,

    fn start(self: *WithReceipts, name: []const u8) !void {
        self.tmp = try support.TmpDir.make(name);
        errdefer self.tmp.remove();
        self.r = try support.Running.start(gpa, .{ .data = self.tmp.path(), .driver = self.mock.driver(), .clock_interval_ms = 3_600_000 });
        for ([_][]const []const u8{
            &.{ "computers", "setup", "main", "limited" },
            &.{ "checkpoints", "create", "1", "--label", "before" },
            &.{ "checkpoints", "create", "1" },
        }) |args| {
            const ran = try runIn(self.tmp.path(), args, .{});
            defer ran.deinit();
            try ran.expectCode(0);
            try support.waitIdle(self.tmp.path());
        }
    }

    fn stop(self: *WithReceipts) void {
        self.r.stop(gpa) catch |err| std.debug.print("the engine stopped with {s}\n", .{@errorName(err)});
        self.tmp.remove();
    }
};

fn writeFile(dir: [:0]const u8, name: []const u8, bytes: []const u8) !void {
    var buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&buf, "{s}/{s}", .{ dir, name });
    const fd = try sys.open(p, .write_create);
    defer sys.close(fd);
    try sys.writeAll(fd, bytes);
}

fn readFile(dir: [:0]const u8, name: []const u8) ![]u8 {
    var buf: sys.PathBuf = undefined;
    return sys.readFileAlloc(gpa, try sys.pathZ(&buf, "{s}/{s}", .{ dir, name }), 1 << 20);
}

test "a bundle is never written over a directory that holds files of yours" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-bundle-mine");
    defer e.stop();
    var out = try support.TmpDir.make("cmd-bundle-out");
    defer out.remove();
    var mine_buf: sys.PathBuf = undefined;
    const mine = try out.sub(&mine_buf, "mine");
    try sys.mkdirPrivate(mine);
    // A file named as a bundle's, and one that is not.
    try writeFile(mine, "receipt.md", "my notes\n");
    try writeFile(mine, "todo.txt", "keep me\n");
    {
        const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--format", "bundle", "--dest-path", mine }, .{});
        defer ran.deinit();
        try ran.expectCode(1);
        try expectHolds(ran.err, "not_allowed");
    }
    // Both files are where they were, as they were, and nothing was made beside them.
    const notes = try readFile(mine, "receipt.md");
    defer gpa.free(notes);
    try testing.expectEqualStrings("my notes\n", notes);
    const todo = try readFile(mine, "todo.txt");
    defer gpa.free(todo);
    try testing.expectEqualStrings("keep me\n", todo);
    {
        const names = try sys.listDir(gpa, out.path());
        defer sys.freeNames(gpa, names);
        try testing.expectEqual(@as(usize, 1), names.len);
        try testing.expectEqualStrings("mine", names[0]);
    }
    // An empty directory takes a bundle, and so does one that holds only an earlier bundle.
    var empty_buf: sys.PathBuf = undefined;
    const empty = try out.sub(&empty_buf, "empty");
    try sys.mkdirPrivate(empty);
    for (0..2) |_| {
        const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--format", "bundle", "--include-record", "--dest-path", empty }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        const md = try readFile(empty, "receipt.md");
        defer gpa.free(md);
        try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
    }
    // The help says what an export takes the place of.
    const help = try runArgs(&.{ "receipts", "export", "--help" }, .{});
    defer help.deinit();
    try expectHolds(help.out, "is never written over a directory that holds anything else");
}

test "a destination is taken from the current directory, through a link, with ./, ../ and a trailing /" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-dest");
    defer e.stop();
    var out = try support.TmpDir.make("cmd-dest-out");
    defer out.remove();
    var sub_buf: sys.PathBuf = undefined;
    const sub = try out.sub(&sub_buf, "sub");
    try sys.mkdirPrivate(sub);
    for ([_]struct { args: []const []const u8, dir: [:0]const u8, file: []const u8 }{
        .{ .args = &.{ "--dest-path", "./a.md" }, .dir = sub, .file = "a.md" },
        .{ .args = &.{ "--dest-path", "../b.md" }, .dir = out.path(), .file = "b.md" },
        .{ .args = &.{ "--dest-path", "c.md" }, .dir = sub, .file = "c.md" },
        .{ .args = &.{ "--format", "bundle", "--dest-path", "bundle/" }, .dir = sub, .file = "bundle/receipt.md" },
    }) |case| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "receipts", "export", "2" });
        try full.appendSlice(gpa, case.args);
        const ran = try runIn(e.tmp.path(), full.items, .{ .cwd = sub });
        defer ran.deinit();
        try ran.expectCode(0);
        const md = try readFile(case.dir, case.file);
        defer gpa.free(md);
        try testing.expect(std.mem.startsWith(u8, md, "# Receipt 2\n"));
    }
    // /tmp is a link on a Mac: a path through it is written where the link leads.
    var rnd: [4]u8 = undefined;
    try sys.randomBytes(&rnd);
    var tmp_name_buf: [64]u8 = undefined;
    const tmp_file = try std.fmt.bufPrint(&tmp_name_buf, "/tmp/silo-dest-{x}.md", .{std.mem.readInt(u32, &rnd, .little)});
    {
        const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--dest-path", tmp_file }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        var p_buf: sys.PathBuf = undefined;
        const p = try sys.pathZ(&p_buf, "{s}", .{tmp_file});
        _ = try sys.stat(p);
        try sys.unlink(p);
    }
    // A directory that is not there is a wrong argument, said before the engine is asked.
    const ran = try runIn(e.tmp.path(), &.{ "receipts", "export", "2", "--dest-path", "nowhere/d.md" }, .{ .cwd = sub });
    defer ran.deinit();
    try ran.expectCode(2);
    try expectHolds(ran.err, "does not exist");
}

/// `s`, `n` times over.
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const result = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        break :blk out;
    };
    return &result;
}

/// What a test writes into a record: one field of text, written as an older or another writer
/// may have written it, with C1 controls, bidi controls and DEL as they are.
const Said = struct {
    name: []const u8,
    text: []const u8,

    pub fn writeFields(self: Said, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        try jw.objectField(self.name);
        try jw.write(self.text);
    }
};

const recorder = @import("recorder");

/// Text a program inside a computer could report, to spoof a fact or take over a terminal.
const hostile = "ok" ++ "\x1b[2J\x1b]0;owned\x07\r\xc2\x9b31m\x7f \u{202e}tcaf\u{202c} \u{200b}\u{2028}fact                #9  2026-11-30T09:00:00.000000000Z  host_reached  host forged.example";

test "reports and gaps, read live, are marked, wrapped and escaped; a damaged record fails its check" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-reports");
    var stopped_engine = false;
    defer if (!stopped_engine) e.stop() else e.tmp.remove();
    var manifest = try Manifest.load();
    defer manifest.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = e.tmp.path();
    const status = blk: {
        const ran = try runIn(d, &.{ "engine", "status", "--json" }, .{});
        defer ran.deinit();
        break :blk (try jsonLines(arena, try arena.dupe(u8, ran.out)))[0];
    };
    // The engine stops; two reports and a gap are written into main's record,
    // as a probe and the boundary would; then the engine starts again on it.
    try e.r.stop(gpa);
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}/record/h{s}/c1", .{ d, str(status, "history") });
        var scope = try recorder.Scope.open(gpa, dir, 1);
        defer scope.close();
        const now = try sys.tryWallNs();
        const padded = "a" ++ repeat(" ", 200) ++ hostile;
        try scope.append(now, "tool_call", .{ .inside_report = .probe }, Said{ .name = "text", .text = padded });
        try scope.append(now + 1, "agent_summary", .{ .inside_report = .probe }, Said{ .name = "text", .text = "All tests pass.\r\n## Facts\n" ++ hostile });
        // A long text of characters of two bytes, which a receipt's fact is cut to.
        try scope.append(now + 2, "gap", .{ .outside_fact = .boundary }, Said{ .name = "note", .text = repeat("\u{e9}", 600) });
        try scope.commit();
    }
    e.r = try support.Running.start(gpa, .{ .data = d, .driver = e.mock.driver(), .clock_interval_ms = 3_600_000 });
    {
        const ran = try runIn(d, &.{ "checkpoints", "create", "1" }, .{});
        defer ran.deinit();
        try ran.expectCode(0);
        try support.waitIdle(d);
    }

    // As text: each row of a line starts with what the line is, and nothing in it reaches the
    // terminal as a control.
    const text = try runIn(d, &.{ "record", "query", "1" }, .{});
    defer text.deinit();
    try text.expectCode(0);
    try expectTerminalSafe(text.out);
    var reports: usize = 0;
    var gaps: usize = 0;
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text.out, "\n"), '\n');
    while (rows.next()) |row| {
        try testing.expect(try std.unicode.utf8CountCodepoints(row) <= 100);
        if (std.mem.startsWith(u8, row, "report, unverified  ")) reports += 1 else if (std.mem.startsWith(u8, row, "gap  ")) gaps += 1 else if (!std.mem.startsWith(u8, row, "fact  ")) {
            std.debug.print("a row with no mark: {s}\n", .{row});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(reports >= 4);
    try testing.expect(gaps >= 1);
    // As JSON lines: each line is the engine's, with every control escaped.
    const lines = try runIn(d, &.{ "record", "query", "1", "--json", "--is", "report" }, .{});
    defer lines.deinit();
    try lines.expectCode(0);
    try expectTerminalSafe(lines.out);
    const parsed = try recordLines(arena, try arena.dupe(u8, lines.out));
    try testing.expectEqual(@as(usize, 2), parsed.len);
    try testing.expectEqualStrings("a" ++ repeat(" ", 200) ++ hostile, str(parsed[0], "text"));

    // A receipt: the gap with the facts' gaps, every text cut on a character and escaped, as
    // text, as JSON and in the export.
    const receipt = try runIn(d, &.{ "receipts", "get", "3" }, .{});
    defer receipt.deinit();
    try receipt.expectCode(0);
    try expectTerminalSafe(receipt.out);
    // A report is no fact: nothing a program inside said is in the receipt.
    try expectLacks(receipt.out, "forged");
    try expectLacks(receipt.out, "All tests pass");
    const receipt_json = try runIn(d, &.{ "receipts", "get", "3", "--json" }, .{});
    defer receipt_json.deinit();
    try receipt_json.expectCode(0);
    try manifest.expectLinesHold("receipts", "get", receipt_json.out);
    for ([_][]const []const u8{ &.{}, &.{ "--format", "jsonl", "--include-record" }, &.{"--include-record"} }) |extra| {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(gpa);
        try full.appendSlice(gpa, &.{ "receipts", "export", "3" });
        try full.appendSlice(gpa, extra);
        const exported = try runIn(d, full.items, .{});
        defer exported.deinit();
        try exported.expectCode(0);
        try expectTerminalSafe(exported.out);
        // A report's forged heading never reads as the export's own.
        if (extra.len == 0) try testing.expectEqual(@as(usize, 1), std.mem.count(u8, exported.out, "\n## Facts\n"));
    }

    // A damaged line: the check fails with 1, and a query is refused by name.
    {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try sys.pathZ(&dir_buf, "{s}/record/h{s}/c1", .{ d, str(status, "history") });
        const names = try sys.listDir(gpa, dir);
        defer sys.freeNames(gpa, names);
        var segment: ?[]const u8 = null;
        for (names) |n| {
            if (std.mem.endsWith(u8, n, ".silorec")) segment = n;
        }
        var seg_buf: sys.PathBuf = undefined;
        const seg = try sys.pathZ(&seg_buf, "{s}/{s}", .{ dir, segment.? });
        const bytes = try sys.readFileAlloc(gpa, seg, 1 << 22);
        defer gpa.free(bytes);
        const at = std.mem.indexOf(u8, bytes, "computer_added").?;
        const fd = try sys.open(seg, .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, "X", at);
    }
    const verify = try runIn(d, &.{ "record", "verify", "1", "--json" }, .{});
    defer verify.deinit();
    try verify.expectCode(1);
    const verdict = (try jsonLines(arena, try arena.dupe(u8, verify.out)))[0];
    try testing.expect(!verdict.get("ok").?.bool);
    try testing.expect(verdict.get("first_bad_seq").? == .integer);
    try expectHolds(verify.err, "damaged");
    const damaged = try runIn(d, &.{ "record", "query", "1" }, .{});
    defer damaged.deinit();
    try damaged.expectCode(1);
    try expectHolds(damaged.err, "log_damaged");
    stopped_engine = true;
    e.stop();
}

/// The characters that change how a terminal shows text without being seen: bidi controls,
/// zero-width and other format characters, line and paragraph separators, and tags.
fn invisible(cp: u21) bool {
    return cp == 0xad or cp == 0x61c or cp == 0x180e or (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x206f) or cp == 0xfeff or
        (cp >= 0xfff9 and cp <= 0xfffb) or (cp >= 0xe0000 and cp <= 0xe007f);
}

/// Fails unless `out` holds no control character but the newline, no DEL, no C1 control, no
/// byte that is not UTF-8, and no bidi or invisible format character.
fn expectTerminalSafe(out: []const u8) !void {
    var i: usize = 0;
    while (i < out.len) {
        const b = out[i];
        if (b == '\n' or (b >= 0x20 and b < 0x7f)) {
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            std.debug.print("a byte that starts no character at {d}: {x}\n", .{ i, b });
            return error.TestUnexpectedResult;
        };
        if (b < 0x80 or i + len > out.len) {
            std.debug.print("a control at {d}: {x}\n", .{ i, b });
            return error.TestUnexpectedResult;
        }
        const cp = std.unicode.utf8Decode(out[i..][0..len]) catch {
            std.debug.print("a character that does not decode at {d}\n", .{i});
            return error.TestUnexpectedResult;
        };
        if (cp < 0xa0 or invisible(cp)) {
            std.debug.print("a control or format character U+{X:0>4} at {d}\n", .{ cp, i });
            return error.TestUnexpectedResult;
        }
        i += len;
    }
}

test "a closed standard input is never the engine's socket, and --value-fd is checked before anything is asked" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-fds");
    defer e.stop();
    {
        const ran = try runProgramWith(&.{ "--data", e.tmp.path(), "secrets", "add", "x", "--host", "api.github.com", "--value-stdin" }, .closed);
        defer ran.deinit();
        try ran.expectCode(2);
        try expectHolds(ran.err, "empty");
    }
    const listed = try runIn(e.tmp.path(), &.{ "secrets", "list", "--json" }, .{});
    defer listed.deinit();
    try testing.expectEqualStrings("", listed.out);
    // A descriptor that is not open is a wrong argument, even with no engine to ask.
    var none = try support.TmpDir.make("cmd-fds-none");
    defer none.remove();
    const ran = try runIn(none.path(), &.{ "secrets", "add", "x", "--host", "api.github.com", "--value-fd", "987" }, .{});
    defer ran.deinit();
    try ran.expectCode(2);
    try expectHolds(ran.err, "987");
}

// The secret's prompt on a terminal.

extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn setsid() std.c.pid_t;
extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

/// The request that asks how many bytes a terminal holds for its reader.
const fionread: c_ulong = if (@import("builtin").os.tag == .linux) 0x541b else 0x4004667f;
/// Makes a terminal the calling session's controlling terminal, so Ctrl-C and Ctrl-Z reach it as
/// in a shell.
const tiocsctty: c_ulong = if (@import("builtin").os.tag == .linux) 0x540e else 0x20007461;

fn isigIsOff(fd: sys.Fd) bool {
    var t: sys.Termios = undefined;
    if (sys.tcgetattr(fd, &t) != 0) return false;
    return !t.lflag.ISIG;
}

/// A `silo` process run with a pty as its controlling terminal, as an interactive shell runs it:
/// a session-leader holder owns the terminal and stays alive until `kill()` so macOS does not
/// revoke the pty when `silo` exits before the test checks what was left on it.
const CttyChild = struct {
    leader: std.c.pid_t,
    status_fd: sys.Fd,
    hold_fd: sys.Fd,
    reaped: bool = false,

    fn spawn(pty: *const Pty, args: []const []const u8, out_fd: ?sys.Fd, err_fd: ?sys.Fd) !CttyChild {
        const z_args = try gpa.alloc([:0]u8, args.len);
        defer {
            for (z_args) |z| gpa.free(z);
            gpa.free(z_args);
        }
        const ptrs = try gpa.alloc(?[*:0]const u8, args.len + 1);
        defer gpa.free(ptrs);
        for (args, 0..) |a, i| {
            const z = try gpa.allocSentinel(u8, a.len, 0);
            @memcpy(z, a);
            z_args[i] = z;
            ptrs[i] = z_args[i].ptr;
        }
        ptrs[args.len] = null;
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (devnull < 0) return error.OpenFailed;
        defer sys.close(devnull);
        var status_pipe: [2]sys.Fd = undefined;
        if (std.c.pipe(&status_pipe) != 0) return error.PipeFailed;
        var hold_pipe: [2]sys.Fd = undefined;
        if (std.c.pipe(&hold_pipe) != 0) {
            sys.close(status_pipe[0]);
            sys.close(status_pipe[1]);
            return error.PipeFailed;
        }
        const leader = std.c.fork();
        if (leader < 0) {
            sys.close(status_pipe[0]);
            sys.close(status_pipe[1]);
            sys.close(hold_pipe[0]);
            sys.close(hold_pipe[1]);
            return error.ForkFailed;
        }
        if (leader == 0) {
            _ = std.c.close(status_pipe[0]);
            _ = std.c.close(hold_pipe[1]);
            _ = std.c.close(pty.master);
            _ = setsid();
            _ = ioctl(pty.terminal, tiocsctty, @as(c_int, 0));
            const child = std.c.fork();
            if (child < 0) std.c._exit(127);
            if (child == 0) {
                _ = std.c.close(status_pipe[1]);
                _ = std.c.close(hold_pipe[0]);
                _ = std.c.dup2(pty.terminal, std.c.STDIN_FILENO);
                _ = std.c.dup2(out_fd orelse devnull, std.c.STDOUT_FILENO);
                _ = std.c.dup2(err_fd orelse devnull, std.c.STDERR_FILENO);
                _ = std.c.close(pty.terminal);
                _ = std.c.close(devnull);
                if (out_fd) |fd| _ = std.c.close(fd);
                if (err_fd) |fd| _ = std.c.close(fd);
                _ = execv(ptrs[0].?, @ptrCast(ptrs.ptr));
                std.c._exit(127);
            }
            var st: c_int = 0;
            _ = std.c.waitpid(child, &st, std.c.W.UNTRACED);
            const raw: u32 = @bitCast(st);
            const bytes: [4]u8 = @bitCast(raw);
            _ = std.c.write(status_pipe[1], &bytes, bytes.len);
            _ = std.c.close(status_pipe[1]);
            // Keep the session alive until the parent closes `hold_fd` after inspecting the pty.
            var one: [1]u8 = undefined;
            _ = std.c.read(hold_pipe[0], &one, 1);
            if (std.c.W.IFSTOPPED(raw)) {
                _ = std.c.kill(child, .KILL);
                _ = std.c.waitpid(child, &st, 0);
            }
            std.c._exit(0);
        }
        sys.close(status_pipe[1]);
        sys.close(hold_pipe[0]);
        return .{ .leader = leader, .status_fd = status_pipe[0], .hold_fd = hold_pipe[1] };
    }

    const Ended = union(enum) { exited: u8, signaled: std.c.SIG, stopped: std.c.SIG, timeout };

    fn wait(self: *CttyChild, timeout_ms: u32) Ended {
        const readable = io.socket.pollReadable(self.status_fd, @intCast(timeout_ms)) catch return .timeout;
        if (!readable) return .timeout;
        var bytes: [4]u8 = undefined;
        const n = sys.readFull(self.status_fd, &bytes) catch return .timeout;
        if (n != 4) return .timeout;
        const st: u32 = @bitCast(bytes);
        if (std.c.W.IFSTOPPED(st)) return .{ .stopped = std.c.W.STOPSIG(st) };
        if (std.c.W.IFEXITED(st)) return .{ .exited = std.c.W.EXITSTATUS(st) };
        return .{ .signaled = std.c.W.TERMSIG(st) };
    }

    fn kill(self: *CttyChild) void {
        if (self.reaped) return;
        sys.close(self.status_fd);
        sys.close(self.hold_fd);
        _ = std.c.kill(-self.leader, .KILL);
        _ = std.c.kill(self.leader, .KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(self.leader, &status, 0);
        self.reaped = true;
    }
};

const Pty = struct {
    master: sys.Fd,
    terminal: sys.Fd,
    /// What the terminal is sent, read as a terminal's window reads it: else a program that waits
    /// for its output to be read, as one that puts the terminal back does, waits for ever.
    output: *Output,

    const Output = struct {
        stop: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        bytes: [16 * 1024]u8 = undefined,
        len: usize = 0,

        fn read(self: *Output, master: sys.Fd) void {
            var buf: [1024]u8 = undefined;
            while (!self.stop.load(.acquire)) {
                const readable = io.socket.pollReadable(master, 20) catch return;
                if (!readable) continue;
                const n = std.c.read(master, &buf, buf.len);
                if (n == 0) return;
                if (n < 0) continue;
                const got = buf[0..@intCast(n)];
                const room = @min(got.len, self.bytes.len - self.len);
                @memcpy(self.bytes[self.len..][0..room], got[0..room]);
                self.len += room;
            }
        }
    };

    fn open() !Pty {
        const flags: u32 = @bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true });
        const master = posix_openpt(@bitCast(flags));
        if (master < 0) return error.NoPty;
        errdefer sys.close(master);
        if (grantpt(master) != 0 or unlockpt(master) != 0) return error.NoPty;
        const name = ptsname(master) orelse return error.NoPty;
        const terminal = std.c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
        if (terminal < 0) return error.NoPty;
        errdefer sys.close(terminal);
        const output = try gpa.create(Output);
        errdefer gpa.destroy(output);
        output.* = .{};
        output.thread = try std.Thread.spawn(.{}, Output.read, .{ output, master });
        return .{ .master = master, .terminal = terminal, .output = output };
    }

    /// Everything the terminal was sent: its output stops being read.
    fn shown(self: *const Pty) []const u8 {
        if (self.output.thread) |t| {
            self.output.stop.store(true, .release);
            t.join();
            self.output.thread = null;
        }
        return self.output.bytes[0..self.output.len];
    }

    fn close(self: *const Pty) void {
        _ = self.shown();
        gpa.destroy(self.output);
        sys.close(self.terminal);
        sys.close(self.master);
    }

    /// Waits until the terminal's echo is off, as a prompt turns it.
    fn waitEchoOff(self: *const Pty) !void {
        var waited: u32 = 0;
        while (!echoIsOff(self.terminal)) : (waited += 5) {
            if (waited > 10_000) return error.Timeout;
            sys.sleepMs(5);
        }
    }

    /// What the terminal would hand its next reader, a shell that reads a key at a time.
    fn leftForNextReader(self: *const Pty) !usize {
        var t: sys.Termios = undefined;
        if (sys.tcgetattr(self.terminal, &t) != 0) return error.NoPty;
        var raw = t;
        raw.lflag.ICANON = false;
        _ = sys.tcsetattr(self.terminal, .NOW, &raw);
        defer _ = sys.tcsetattr(self.terminal, .NOW, &t);
        var n: c_int = 0;
        if (ioctl(self.terminal, fionread, &n) != 0) return error.NoPty;
        return @intCast(n);
    }
};

/// A writer that, when the prompt reaches it, notes whether the terminal still echoed.
const EchoWatch = struct {
    terminal: sys.Fd,
    echo_on_at_prompt: ?bool = null,
    interface: std.Io.Writer,

    fn init(terminal: sys.Fd, buf: []u8) EchoWatch {
        return .{ .terminal = terminal, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buf } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *EchoWatch = @alignCast(@fieldParentPtr("interface", w));
        if (std.mem.indexOf(u8, w.buffered(), "Value of the secret") != null and self.echo_on_at_prompt == null) {
            self.echo_on_at_prompt = !echoIsOff(self.terminal);
        }
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |b| n += b.len;
        n += data[data.len - 1].len * splat;
        return n;
    }
};

test "the prompt turns the echo off before it asks, takes 4096 bytes, edits, and refuses more than one line" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-prompt");
    defer e.stop();
    const value_4096: [4096]u8 = @splat('v');
    // The echo is off before the question shows: a value typed at once is never shown.
    {
        const pty = try Pty.open();
        defer pty.close();
        var watch_buf: [256]u8 = undefined;
        var watch: EchoWatch = .init(pty.terminal, &watch_buf);
        const Run = struct {
            data: []const u8,
            pty: *const Pty,
            err: *std.Io.Writer,
            ran: ?Ran = null,
            fn go(self: *@This()) void {
                self.ran = runIn(self.data, &.{ "secrets", "add", "fast", "--host", "api.github.com" }, .{ .stdin = self.pty.terminal, .err = self.err }) catch null;
            }
        };
        var run: Run = .{ .data = e.tmp.path(), .pty = &pty, .err = &watch.interface };
        const thread = try std.Thread.spawn(.{}, Run.go, .{&run});
        try pty.waitEchoOff();
        try sys.writeAll(pty.master, "ghp_FAST\n");
        thread.join();
        const ran = run.ran orelse return error.TestUnexpectedResult;
        defer ran.deinit();
        try ran.expectCode(0);
        try testing.expectEqual(@as(?bool, false), watch.echo_on_at_prompt);
    }
    // A value as long as a value may be, typed whole; a line edited; two lines refused.
    const typed_4096 = value_4096 ++ "\r".*;
    for ([_]struct { typed: []const u8, want: ?[]const u8 }{
        .{ .typed = &typed_4096, .want = &value_4096 },
        .{ .typed = "abcd\x7f\x7fxy\r", .want = "abxy" },
        .{ .typed = "junk\x15real\n", .want = "real" },
        .{ .typed = "line one\nline two\n", .want = null },
    }) |case| {
        const pty = try Pty.open();
        defer pty.close();
        const Typed = struct {
            pty: *const Pty,
            buf: command.secret_input.Buffer = undefined,
            got: ?[]const u8 = null,
            failed: bool = false,
            done: std.atomic.Value(bool) = .init(false),
            fn read(self: *@This()) void {
                var prompt_buf: [256]u8 = undefined;
                var prompt: std.Io.Writer = .fixed(&prompt_buf);
                if (command.secret_input.read(&self.buf, .{ .prompt = self.pty.terminal }, &prompt, "typed")) |v| self.got = v else |_| self.failed = true;
                self.done.store(true, .release);
            }
            fn typeIn(p: *const Pty, bytes: []const u8) void {
                p.waitEchoOff() catch return;
                var at: usize = 0;
                while (at < bytes.len) {
                    const n = @min(bytes.len - at, 512);
                    sys.writeAll(p.master, bytes[at..][0..n]) catch return;
                    at += n;
                }
            }
        };
        var t: Typed = .{ .pty = &pty };
        const reader = try std.Thread.spawn(.{}, Typed.read, .{&t});
        const typist = try std.Thread.spawn(.{}, Typed.typeIn, .{ &pty, case.typed });
        // A read that never ends is a failure, never a hang: the terminal is hung up under it.
        var waited: u32 = 0;
        while (!t.done.load(.acquire) and waited < 10_000) : (waited += 10) sys.sleepMs(10);
        const hung = !t.done.load(.acquire);
        if (hung) _ = std.c.shutdown(pty.master, 2);
        reader.join();
        typist.join();
        try testing.expect(!hung);
        if (case.want) |want| {
            try testing.expect(!t.failed);
            try testing.expectEqualStrings(want, t.got.?);
        } else try testing.expect(t.failed);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expect(!echoIsOff(pty.terminal));
    }
}

/// Reads a value at the prompt on `pty` while `chunks` are written to it, each `gap_ms` after the
/// one before, once the echo is off. Returns the value, or the error that refused it; a read that
/// never ends hangs the terminal up and fails.
fn readWhileTyped(pty: *const Pty, buf: *command.secret_input.Buffer, chunks: []const []const u8, gap_ms: u32) !command.secret_input.Error![]const u8 {
    const Typed = struct {
        pty: *const Pty,
        buf: *command.secret_input.Buffer,
        got: (command.secret_input.Error || error{WriteFailed})![]u8 = error.ReadFailed,
        done: std.atomic.Value(bool) = .init(false),
        fn read(self: *@This()) void {
            var prompt_buf: [256]u8 = undefined;
            var prompt: std.Io.Writer = .fixed(&prompt_buf);
            self.got = command.secret_input.read(self.buf, .{ .prompt = self.pty.terminal }, &prompt, "typed");
            self.done.store(true, .release);
        }
        /// Writes every chunk, waiting while the terminal holds as much as it takes; gives up
        /// when nothing reads it for 5 s, as when a paste is left to the next reader.
        fn typeIn(p: *const Pty, parts: []const []const u8, gap: u32, stuck: *bool) void {
            p.waitEchoOff() catch return;
            for (parts, 0..) |part, i| {
                if (i > 0) sys.sleepMs(gap);
                var at: usize = 0;
                var waited: u32 = 0;
                while (at < part.len) {
                    const rc = std.c.write(p.master, part[at..].ptr, @min(part.len - at, 512));
                    if (rc > 0) {
                        at += @intCast(rc);
                        waited = 0;
                        continue;
                    }
                    if (waited >= 5_000) {
                        stuck.* = true;
                        return;
                    }
                    sys.sleepMs(1);
                    waited += 1;
                }
            }
        }
    };
    var t: Typed = .{ .pty = pty, .buf = buf };
    var stuck = false;
    const flags = std.c.fcntl(pty.master, std.c.F.GETFL);
    _ = std.c.fcntl(pty.master, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
    defer _ = std.c.fcntl(pty.master, std.c.F.SETFL, flags);
    const reader = try std.Thread.spawn(.{}, Typed.read, .{&t});
    const typist = try std.Thread.spawn(.{}, Typed.typeIn, .{ pty, chunks, gap_ms, &stuck });
    var waited: u32 = 0;
    while (!t.done.load(.acquire) and waited < 10_000) : (waited += 10) sys.sleepMs(10);
    const hung = !t.done.load(.acquire);
    if (hung) _ = std.c.shutdown(pty.master, 2);
    reader.join();
    typist.join();
    if (hung) std.debug.print("the read never ended\n", .{});
    try testing.expect(!hung);
    // Every byte typed was taken by the terminal: none waits to be written for the next reader.
    if (stuck) std.debug.print("the terminal took no more of what was typed\n", .{});
    try testing.expect(!stuck);
    const value = t.got catch |err| switch (err) {
        error.WriteFailed => return error.TestUnexpectedResult,
        else => |e| {
            const refused: command.secret_input.Error![]const u8 = e;
            return refused;
        },
    };
    return value;
}

test "a line pasted at the prompt between paste marks is the value" {
    // One line, pasted between the marks a terminal in bracketed paste sends, then Enter.
    {
        const pty = try Pty.open();
        defer pty.close();
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{"\x1b[200~key\x1b[201~\n"}, 0);
        try testing.expectEqualStrings("key", try got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expect(!echoIsOff(pty.terminal));
        // The terminal was asked to mark pastes, and to stop once the line was read; nothing
        // pasted was shown.
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
    // One line, with the newline a copied line ends with inside the marks.
    {
        const pty = try Pty.open();
        defer pty.close();
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{ "\x1b[200~ke", "y\n\x1b[2", "01~" }, 30);
        try testing.expectEqualStrings("key", try got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
    }
}

test "a paste of 47 lines at the prompt is refused, and every byte of it read unseen" {
    // 47 lines, 3008 bytes, pasted with no marks at all: refused, and every byte of it read with
    // the echo off, none left for the shell.
    {
        const pty = try Pty.open();
        defer pty.close();
        var paste: [3008]u8 = undefined;
        for (&paste, 0..) |*b, i| b.* = if (i % 64 == 63) '\n' else 'a' + @as(u8, @intCast(i % 26));
        try testing.expectEqual(@as(usize, 47), std.mem.count(u8, &paste, "\n"));
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{&paste}, 0);
        try testing.expectError(error.MoreThanOneLine, got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqual(false, echoIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "lines pasted between paste marks and arriving apart are refused, and none of them left" {
    // Three lines between paste marks, arriving 200 ms apart: refused, and none of it left.
    {
        const pty = try Pty.open();
        defer pty.close();
        var buf: command.secret_input.Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const got = try readWhileTyped(&pty, &buf, &.{ "\x1b[200~line one\n", "line two\n", "line three\x1b[201~" }, 200);
        try testing.expectError(error.MoreThanOneLine, got);
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqual(false, echoIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a signal at the prompt puts the echo back and leaves nothing typed for the next reader" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-prompt-signal");
    defer e.stop();
    for ([_]std.posix.SIG{ .TERM, .INT, .HUP, .QUIT }) |sig| {
        const pty = try Pty.open();
        defer pty.close();
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ silo_bin.path, "--data", e.tmp.path(), "secrets", "add", "cut", "--host", "api.github.com" });
        var child = try std.process.spawn(testing.io, .{
            .argv = argv.items,
            .stdin = .{ .file = .{ .handle = pty.terminal, .flags = .{ .nonblocking = false } } },
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(testing.io);
        try pty.waitEchoOff();
        try sys.writeAll(pty.master, "ghp_PARTI");
        sys.sleepMs(100);
        try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, sig));
        const term = try child.wait(testing.io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 128 + @as(u8, @intCast(@backingInt(sig))) }, term);
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a control byte pasted at the prompt does not end or stop silo, and leaves nothing for the shell" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-prompt-ctrl");
    defer e.stop();
    // Pasting Ctrl-C (0x03) or Ctrl-Z (0x1a) followed later by shell commands inside a bracketed
    // paste must be refused as more than one line, with every byte drained unseen and none left
    // for the shell.
    for ([_]struct { first: []const u8, gap_ms: u32, second: []const u8 }{
        .{ .first = "\x1b[200~tok\r\x03", .gap_ms = 80, .second = "echo PWNED\r\x1b[201~" },
        .{ .first = "\x1b[200~tok\r\x1a", .gap_ms = 300, .second = "echo PWNED\r\x1b[201~" },
        .{ .first = "\x1b[200~tok\x1c", .gap_ms = 80, .second = "echo PWNED\r\x1b[201~" },
    }) |case| {
        const pty = try Pty.open();
        defer pty.close();
        var child = try CttyChild.spawn(&pty, &.{ silo_bin.path, "--data", e.tmp.path(), "secrets", "add", "pasted", "--host", "api.github.com" }, null, null);
        defer child.kill();
        try pty.waitEchoOff();
        try testing.expect(isigIsOff(pty.terminal));
        try sys.writeAll(pty.master, case.first);
        sys.sleepMs(case.gap_ms);
        try sys.writeAll(pty.master, case.second);
        const ended = child.wait(10_000);
        try testing.expectEqual(CttyChild.Ended{ .exited = 2 }, ended);
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
    // Outside a paste, Ctrl-Z does not stop the prompt, so the echo never comes back early.
    {
        const pty = try Pty.open();
        defer pty.close();
        var child = try CttyChild.spawn(&pty, &.{ silo_bin.path, "--data", e.tmp.path(), "secrets", "add", "ctrlz", "--host", "api.github.com" }, null, null);
        defer child.kill();
        try pty.waitEchoOff();
        try sys.writeAll(pty.master, "\x1a");
        sys.sleepMs(100);
        try testing.expect(echoIsOff(pty.terminal));
        try sys.writeAll(pty.master, "ghp_AFTER_CTRLZ\r");
        try testing.expectEqual(CttyChild.Ended{ .exited = 0 }, child.wait(10_000));
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
    // Outside a paste, Ctrl-C still cancels the prompt cleanly with 130, restoring the terminal.
    {
        const pty = try Pty.open();
        defer pty.close();
        var child = try CttyChild.spawn(&pty, &.{ silo_bin.path, "--data", e.tmp.path(), "secrets", "add", "ctrlc", "--host", "api.github.com" }, null, null);
        defer child.kill();
        try pty.waitEchoOff();
        try sys.writeAll(pty.master, "ghp_PARTIAL\x03");
        try testing.expectEqual(CttyChild.Ended{ .exited = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.INT))) }, child.wait(10_000));
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqual(@as(usize, 0), try pty.leftForNextReader());
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a closed output pipe ends silo with 141 and restores a prompt's terminal" {
    // Piping long output into a reader that closes early ends silently with 141, nothing on stderr.
    {
        var out_pipe: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_pipe));
        sys.close(out_pipe[0]);
        defer sys.close(out_pipe[1]);
        var err_pipe: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&err_pipe));
        defer sys.close(err_pipe[0]);
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{ silo_bin.path, "--schema" },
            .stdin = .ignore,
            .stdout = .{ .file = .{ .handle = out_pipe[1], .flags = .{ .nonblocking = false } } },
            .stderr = .{ .file = .{ .handle = err_pipe[1], .flags = .{ .nonblocking = false } } },
        });
        defer child.kill(testing.io);
        sys.close(err_pipe[1]);
        const term = try child.wait(testing.io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.PIPE))) }, term);
        var err_buf: [256]u8 = undefined;
        const n = try sys.readFull(err_pipe[0], &err_buf);
        try testing.expectEqual(@as(usize, 0), n);
    }
    // A prompt written to a closed stderr pipe puts the echo and paste mode back before exiting 141.
    {
        var e: WithReceipts = .{ .tmp = undefined };
        try e.start("cmd-prompt-pipe");
        defer e.stop();
        const pty = try Pty.open();
        defer pty.close();
        var err_pipe: [2]sys.Fd = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&err_pipe));
        sys.close(err_pipe[0]);
        defer sys.close(err_pipe[1]);
        var child = try std.process.spawn(testing.io, .{
            .argv = &.{ silo_bin.path, "--data", e.tmp.path(), "secrets", "add", "broken", "--host", "api.github.com" },
            .stdin = .{ .file = .{ .handle = pty.terminal, .flags = .{ .nonblocking = false } } },
            .stdout = .ignore,
            .stderr = .{ .file = .{ .handle = err_pipe[1], .flags = .{ .nonblocking = false } } },
        });
        defer child.kill(testing.io);
        const term = try child.wait(testing.io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.PIPE))) }, term);
        try testing.expect(!echoIsOff(pty.terminal));
        try testing.expect(!isigIsOff(pty.terminal));
        try testing.expectEqualStrings("\x1b[?2004h\x1b[?2004l", pty.shown());
    }
}

test "a signal stops engine follow at once, with 0, after it printed the state" {
    var e: WithReceipts = .{ .tmp = undefined };
    try e.start("cmd-follow-signal");
    defer e.stop();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ silo_bin.path, "--data", e.tmp.path(), "engine", "follow" });
    var child = try std.process.spawn(testing.io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(testing.io);
    // As text, it prints where it starts, the whole state, then waits for events.
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var waited: u32 = 0;
    while (std.mem.indexOf(u8, got.items, "\nEvents:\n") == null) {
        if (waited > 10_000) return error.Timeout;
        if (!try io.socket.pollReadable(child.stdout.?.handle, 50)) {
            waited += 50;
            continue;
        }
        var buf: [4096]u8 = undefined;
        const n = try sys.readSome(child.stdout.?.handle, &buf);
        if (n == 0) return error.EndOfStream;
        try got.appendSlice(gpa, buf[0..n]);
    }
    try testing.expect(std.mem.startsWith(u8, got.items, "Following the engine from event "));
    try expectHolds(got.items, "computers (1)\n");
    const before = try sys.tryAwakeNs();
    try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, .INT));
    const term = try child.wait(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    // Woken, never left to its next look at the clock or the socket's own time limit.
    try testing.expect(try sys.tryAwakeNs() - before < std.time.ns_per_s);
}

// ---------------------------------------------------------------------------------------------
// What goes away under the command: a reader that stops reading, the engine, the terminal
// ---------------------------------------------------------------------------------------------

// Ruling 2.33: a follow that a reader holds in a write may end inside a line it was printing,
// and says so with exit 4, never with the 0 of a follow whose every line is whole.
test "CLI-AUDIT-1: a signal stops engine follow while nothing reads what it prints, and its exit says the line is cut" {
    var tmp = try support.TmpDir.make("cmd-follow-stalled");
    defer tmp.remove();
    // Far more events than a pipe and the command's own buffer hold once printed: each changes
    // nothing a follower holds, so they apply one after the other.
    const records = try gpa.alloc(api.EventRecord, 6000);
    defer gpa.free(records);
    for (records, 1..) |*r, seq| r.* = .{ .seq = @fromBackingInt(seq), .ends_input = true, .event = .{ .session_registered = .{ .session = @fromBackingInt(1) } } };
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{records});
    defer fake.stop();
    // Its standard output is a pipe this test never reads: the command fills it, then waits in
    // its write.
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ silo_bin.path, "--data", tmp.path(), "engine", "follow", "--json" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);
    var waited: u32 = 0;
    while (fake.followsSeen() == 0) : (waited += 10) {
        if (waited > 10_000) return error.Timeout;
        sys.sleepMs(10);
    }
    sys.sleepMs(500);
    // Nothing was read: the pipe is full.
    try testing.expect(try io.socket.pollReadable(child.stdout.?.handle, 0));
    try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, .TERM));
    // A process that ended closed its standard error: one still there after 3 s is still
    // waiting in its write, and only SIGKILL ends it.
    if (!try io.socket.pollReadable(child.stderr.?.handle, 3000)) {
        std.debug.print("engine follow is still running 3 s after SIGTERM\n", .{});
        // The signal that should have ended it is the one the test's own cleanup sends.
        _ = std.c.kill(child.id.?, .KILL);
        return error.TestUnexpectedResult;
    }
    const term = try child.wait(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 4 }, term);
}

test "CLI-AUDIT-2: a call the engine was gone for before it could be written was never sent, and says so" {
    var tmp = try support.TmpDir.make("cmd-never-sent");
    defer tmp.remove();
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{});
    var stopped = false;
    defer if (!stopped) fake.stop();
    const c = try client_mod.Client.open(gpa, tmp.path(), .{ .retries = 2, .retry_delay_ms = 5 });
    defer c.close();
    // The engine goes away while the client holds its session and has sent no call: as while
    // `silo secrets add` waits for the value to be typed.
    fake.stop();
    stopped = true;
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };
    // Not one byte of the call was taken by an engine: its outcome is known, it was not carried
    // out. `OutcomeUnknown` is for a call that was sent.
    try testing.expectError(error.EngineUnreachable, c.call(&start));
}

test "CLI-AUDIT-3: a terminal that hangs up while a value is typed gives no value" {
    const flags: u32 = @bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true });
    const master = posix_openpt(@bitCast(flags));
    if (master < 0) return error.NoPty;
    var master_open = true;
    defer if (master_open) sys.close(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) return error.NoPty;
    const name = ptsname(master) orelse return error.NoPty;
    const terminal = std.c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
    if (terminal < 0) return error.NoPty;
    defer sys.close(terminal);
    const Typed = struct {
        terminal: sys.Fd,
        buf: command.secret_input.Buffer = undefined,
        got: (command.secret_input.Error || error{WriteFailed})![]u8 = error.WriteFailed,
        fn read(self: *@This()) void {
            var prompt_buf: [256]u8 = undefined;
            var prompt: std.Io.Writer = .fixed(&prompt_buf);
            self.got = command.secret_input.read(&self.buf, .{ .prompt = self.terminal }, &prompt, "typed");
        }
    };
    var t: Typed = .{ .terminal = terminal };
    defer std.crypto.secureZero(u8, &t.buf);
    const reader = try std.Thread.spawn(.{}, Typed.read, .{&t});
    var waited: u32 = 0;
    while (!echoIsOff(terminal)) : (waited += 5) {
        if (waited > 10_000) break;
        sys.sleepMs(5);
    }
    // Half of a value, and no Enter: then the terminal goes away, as a window closed or a
    // connection lost.
    try sys.writeAll(master, "ghp_half");
    sys.sleepMs(100);
    sys.close(master);
    master_open = false;
    reader.join();
    // What was typed so far is no value: nobody ended the line.
    try testing.expectError(error.ReadFailed, t.got);
}

test "W2B-1: a signal that stops engine follow while it prints leaves no line cut in two" {
    var tmp = try support.TmpDir.make("cmd-follow-cut");
    defer tmp.remove();
    const records = try gpa.alloc(api.EventRecord, 6000);
    defer gpa.free(records);
    for (records, 1..) |*r, seq| r.* = .{ .seq = @fromBackingInt(seq), .ends_input = true, .event = .{ .session_registered = .{ .session = @fromBackingInt(1) } } };
    const fake = try support.FakeEngine.start(gpa, tmp.path(), @fromBackingInt(0xfa4e), &.{records});
    defer fake.stop();
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ silo_bin.path, "--data", tmp.path(), "engine", "follow", "--json" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(testing.io);
    // A reader that reads, slowly: the command prints faster than it is read, and so is in its
    // write when the signal comes, as behind a pipe to a slow program.
    const out = child.stdout.?.handle;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var piece: [256]u8 = undefined;
    var signalled = false;
    while (true) {
        if (!try io.socket.pollReadable(out, 5000)) return error.Timeout;
        const n = std.c.read(out, &piece, piece.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try got.appendSlice(gpa, piece[0..@intCast(n)]);
        if (!signalled and got.items.len >= 64 * 1024) {
            try testing.expectEqual(@as(c_int, 0), std.c.kill(child.id.?, .TERM));
            signalled = true;
        }
        sys.sleepMs(1);
    }
    try testing.expect(signalled);
    const term = try child.wait(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    // It said it ended well: every line it printed is whole, the last one too.
    if (got.items[got.items.len - 1] != '\n') {
        const last = std.mem.lastIndexOfScalar(u8, got.items, '\n') orelse 0;
        std.debug.print("exit 0, and the last line is cut: {s}\n", .{got.items[last + 1 ..]});
        return error.TestUnexpectedResult;
    }
}
