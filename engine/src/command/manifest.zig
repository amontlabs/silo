//! `silo --llms` and `silo --schema`: the whole command described as JSON, for a program that
//! drives it (`silo-command`). Both are written from the table the parser reads and from the
//! protocol's own types, which the JSON encoder writes, so what they say cannot drift from what
//! the command takes and prints.
//!
//! `--schema` prints a JSON Schema (draft 2020-12) of each action's arguments and flags: an
//! object whose properties are the parameters, an argument marked with its place
//! (`x-silo-argument`) and a flag with how it is written (`x-silo-flag`). `--llms` prints one
//! object that holds every group and action with that schema, the schema of each line it
//! prints with `--json`, the refusals it can meet, the flags of every command, every error's
//! name and exit code, and the exit codes.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const table = @import("table.zig");
const parse = @import("parse.zig");
const failure = @import("failure.zig");
const help = @import("help.zig");
const text = @import("text.zig");
const jsonl = @import("jsonl.zig");

const api = engine.api;
const json = io.json;
const Action = table.Action;
const Param = table.Param;
const Stringify = json.Stringify;
const Writer = std.Io.Writer;
pub const Error = Writer.Error;

/// The command's version: the package's, from `build.zig.zon`.
pub const version: []const u8 = @import("build_info").version;

const isText = text.isText;
const isList = text.isList;

fn hexString(jw: *Stringify, digits: usize) Error!void {
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("string");
    try jw.objectField("pattern");
    var buf: [32]u8 = undefined;
    try jw.write(std.fmt.bufPrint(&buf, "^[0-9a-f]{{{d}}}$", .{digits}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.WriteFailed,
    });
    try jw.endObject();
}

/// The RFC 3339 text `silo --json` prints beside a time in nanoseconds (`jsonl.timeTextField`),
/// or null beside a time that is not there.
fn timeTextSchema(jw: *Stringify, nullable: bool) Error!void {
    try jw.beginObject();
    if (nullable) {
        try jw.objectField("type");
        try jw.beginArray();
        try jw.write("string");
        try jw.write("null");
        try jw.endArray();
    } else {
        try jw.objectField("type");
        try jw.write("string");
    }
    try jw.objectField("format");
    try jw.write("date-time");
    try jw.endObject();
}

fn integer(jw: *Stringify, min: anytype, max: anytype) Error!void {
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("integer");
    try jw.objectField("minimum");
    try jw.write(min);
    try jw.objectField("maximum");
    try jw.write(max);
    try jw.endObject();
}

fn isStructOrUnion(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => true,
        .type, .void, .bool, .noreturn, .int, .float, .pointer, .array, .comptime_float, .comptime_int, .undefined, .null => false,
        .optional, .error_union, .error_set, .@"enum", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => false,
    };
}

/// Whether `T` has a definition of its own in the manifest's `$defs`, which every other schema
/// that holds it names: a struct or a union of the protocol, but a text or a list.
fn isNamed(comptime T: type) bool {
    if (T == api.HistoryId or T == []const u8 or T == table.RecordLine) return false;
    return isStructOrUnion(T) and !isText(T) and !isList(T);
}

/// The types a value of `T` holds, at any depth, each once, after those of `seen`.
fn collectNamed(comptime T: type, comptime seen: []const type) []const type {
    @setEvalBranchQuota(1_000_000);
    if (comptime isList(T)) return collectNamed(T.Item, seen);
    switch (@typeInfo(T)) {
        .optional => |o| return collectNamed(o.child, seen),
        .array => |a| return collectNamed(a.child, seen),
        .@"struct", .@"union" => {},
        .type, .void, .bool, .noreturn, .int, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => return seen,
        .error_union, .error_set, .@"enum", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => return seen,
    }
    if (!isNamed(T) and !isLine(T)) return seen;
    var out = seen;
    if (isNamed(T)) {
        for (seen) |U| {
            if (U == T) return seen;
        }
        out = out ++ &[_]type{T};
    }
    const fields = switch (@typeInfo(T)) {
        .@"struct" => |st| st.field_types,
        .@"union" => |u| u.field_types,
        .type, .void, .bool, .noreturn, .int, .float, .pointer, .array, .comptime_float, .comptime_int, .undefined, .null => &[_]type{},
        .optional, .error_union, .error_set, .@"enum", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => &[_]type{},
    };
    for (fields) |F| out = collectNamed(F, out);
    return out;
}

/// The types of the lines the actions print, each once, in the order of the actions, and the
/// line an error prints.
const line_types = blk: {
    @setEvalBranchQuota(100_000);
    var types: []const type = &.{};
    for (std.enums.values(Action)) |a| {
        const T = table.Line(a);
        const seen = for (types) |U| {
            if (U == T) break true;
        } else false;
        if (!seen) types = types ++ &[_]type{T};
    }
    break :blk types ++ &[_]type{table.ErrorLine};
};

fn isLine(comptime T: type) bool {
    for (line_types) |U| {
        if (U == T) return true;
    }
    return false;
}

/// Every type held by a line, each with its definition in `$defs`.
const named_types = blk: {
    var types: []const type = &.{};
    for (line_types) |T| {
        // A line's own fields are written where the line is: what they hold is named.
        const fields = switch (@typeInfo(T)) {
            .@"struct" => |st| st.field_types,
            .@"union" => |u| u.field_types,
            .type, .void, .bool, .noreturn, .int, .float, .pointer, .array, .comptime_float, .comptime_int, .undefined, .null => &[_]type{},
            .optional, .error_union, .error_set, .@"enum", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => &[_]type{},
        };
        for (fields) |F| types = collectNamed(F, types);
    }
    for (types, 0..) |T, i| for (types[0..i]) |U| {
        if (std.mem.eql(u8, defName(T), defName(U))) @compileError("two types are named " ++ defName(T));
    };
    break :blk types;
};

/// The name a type has in the manifest's `$defs`: its own name; a line's has `line.` before it.
fn defName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const at = std.mem.lastIndexOfScalar(u8, full, '.') orelse return full;
    return full[at + 1 ..];
}

fn writeRef(jw: *Stringify, comptime name: []const u8) Error!void {
    try jw.beginObject();
    try jw.objectField("$ref");
    try jw.write("#/$defs/" ++ name);
    try jw.endObject();
}

/// The schema of a value of `T` where another holds it: a reference to its definition when it
/// has one, else its shape.
fn writeSchemaOf(jw: *Stringify, comptime T: type) Error!void {
    if (comptime isNamed(T)) return writeRef(jw, comptime defName(T));
    try writeTypeSchema(jw, T, false);
}

/// The JSON Schema of how `io/json.zig` writes a `T`: text as a string, a list as an array, an
/// id as a whole number, a history as 32 hex digits, a hash as hex, a word of the state as its
/// name, and a union as an object whose `kind` names its case and whose `data` holds its
/// payload. What it holds is named by reference. With `versioned`, the object also holds
/// `"v":2`, the form's version, first.
pub fn writeTypeSchema(jw: *Stringify, comptime T: type, comptime versioned: bool) Error!void {
    @setEvalBranchQuota(200_000);
    if (T == api.HistoryId) return hexString(jw, 32);
    if (T == []const u8) {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("string");
        return jw.endObject();
    }
    if (comptime isText(T)) {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("string");
        try jw.objectField("maxLength");
        try jw.write(T.capacity);
        return jw.endObject();
    }
    if (comptime isList(T)) {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("array");
        try jw.objectField("items");
        try writeSchemaOf(jw, T.Item);
        try jw.objectField("maxItems");
        try jw.write(T.capacity);
        return jw.endObject();
    }
    switch (@typeInfo(T)) {
        .void => {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("null");
            try jw.endObject();
        },
        .bool => {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("boolean");
            try jw.endObject();
        },
        .int => try integer(jw, std.math.minInt(T), std.math.maxInt(T)),
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => try integer(jw, std.math.minInt(e.tag_type), std.math.maxInt(e.tag_type)),
            .exhaustive => {
                try jw.beginObject();
                try jw.objectField("enum");
                try jw.beginArray();
                inline for (e.field_names) |name| try jw.write(name);
                try jw.endArray();
                try jw.endObject();
            },
        },
        .optional => |o| {
            try jw.beginObject();
            try jw.objectField("anyOf");
            try jw.beginArray();
            try writeSchemaOf(jw, o.child);
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("null");
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        },
        .array => |a| if (a.child == u8) {
            try hexString(jw, a.len * 2);
        } else {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("array");
            try jw.objectField("items");
            try writeSchemaOf(jw, a.child);
            try jw.objectField("minItems");
            try jw.write(a.len);
            try jw.objectField("maxItems");
            try jw.write(a.len);
            try jw.endObject();
        },
        .@"struct" => |st| {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("object");
            try jw.objectField("properties");
            try jw.beginObject();
            if (versioned) try writeVersion(jw, json.form_version);
            inline for (st.field_names, st.field_types) |name, F| {
                try jw.objectField(name);
                try writeSchemaOf(jw, F);
                if (comptime jsonl.timeTextField(name, F)) |text_name| {
                    try jw.objectField(text_name);
                    try timeTextSchema(jw, F != i64);
                }
            }
            try jw.endObject();
            try jw.objectField("required");
            try jw.beginArray();
            if (versioned) try jw.write("v");
            inline for (st.field_names, st.field_types) |name, F| {
                try jw.write(name);
                if (comptime jsonl.timeTextField(name, F)) |text_name| try jw.write(text_name);
            }
            try jw.endArray();
            try jw.objectField("additionalProperties");
            try jw.write(false);
            try jw.endObject();
        },
        .@"union" => |u| {
            try jw.beginObject();
            try jw.objectField("oneOf");
            try jw.beginArray();
            inline for (u.field_names, u.field_types) |name, F| {
                const has_data = switch (@typeInfo(F)) {
                    .void => false,
                    .type, .noreturn, .bool, .int, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => true,
                    .undefined, .null, .optional, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame => true,
                    .@"anyframe", .vector, .enum_literal, .spirv => true,
                };
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("object");
                try jw.objectField("properties");
                try jw.beginObject();
                if (versioned) try writeVersion(jw, json.form_version);
                try jw.objectField("kind");
                try jw.beginObject();
                try jw.objectField("const");
                try jw.write(name);
                try jw.endObject();
                if (has_data) {
                    try jw.objectField("data");
                    try writeSchemaOf(jw, F);
                }
                try jw.endObject();
                try jw.objectField("required");
                try jw.beginArray();
                if (versioned) try jw.write("v");
                try jw.write("kind");
                if (has_data) try jw.write("data");
                try jw.endArray();
                try jw.objectField("additionalProperties");
                try jw.write(false);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
        },
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set, .float, .pointer => @compileError("no schema for " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no schema for " ++ @typeName(T)),
    }
}

/// Every definition the lines name, and each line's own, under `$defs`.
fn writeDefs(jw: *Stringify) Error!void {
    try jw.beginObject();
    inline for (named_types) |T| {
        try jw.objectField(comptime defName(T));
        try writeTypeSchema(jw, T, false);
    }
    inline for (line_types) |T| {
        try jw.objectField("line." ++ comptime defName(T));
        if (T == table.RecordLine) try writeRecordLineSchema(jw) else try writeTypeSchema(jw, T, true);
    }
    try jw.endObject();
}

/// The `v` of an object, which is always `version`.
fn writeVersion(jw: *Stringify, version_of: u16) Error!void {
    try jw.objectField("v");
    try jw.beginObject();
    try jw.objectField("const");
    try jw.write(version_of);
    try jw.endObject();
}

/// The version a line of the record carries: the record's own, which old records keep
/// (`old-records-stay-readable`), whatever the version of the form of the command's other lines.
const record_line_version: u16 = 1;

/// The schema of a line of the record: its fields every line has; the others depend on its
/// kind, and the recorder writes them.
fn writeRecordLineSchema(jw: *Stringify) Error!void {
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("object");
    try jw.objectField("description");
    try jw.write("A line of the record, as the recorder writes it. is says whether it is a fact, which Silo saw from outside the computer, or a report, which a program inside told Silo and which is unverified; a fact of the kind gap is what the record is missing. The fields after kind depend on the kind.");
    try jw.objectField("properties");
    try jw.beginObject();
    try writeVersion(jw, record_line_version);
    inline for (.{ .{ "seq", "integer" }, .{ "prev", "string" }, .{ "time", "string" }, .{ "computer", "string" }, .{ "source", "object" }, .{ "kind", "string" } }) |f| {
        try jw.objectField(f[0]);
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write(f[1]);
        try jw.endObject();
    }
    try jw.objectField("is");
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("string");
    try jw.objectField("enum");
    try jw.beginArray();
    try jw.write("fact");
    try jw.write("report");
    try jw.endArray();
    try jw.endObject();
    try jw.endObject();
    try jw.objectField("required");
    try jw.beginArray();
    inline for (.{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" }) |name| try jw.write(name);
    try jw.endArray();
    try jw.objectField("additionalProperties");
    try jw.write(true);
    try jw.endObject();
}

/// A reference to the schema of the lines `action` prints, in the manifest's `$defs`.
fn writeLineRef(jw: *Stringify, comptime action: Action) Error!void {
    try writeRef(jw, "line." ++ comptime defName(table.Line(action)));
}

/// The keys of the schema of one value a parameter takes, into an object already begun.
fn writeValueKeys(jw: *Stringify, p: *const Param) Error!void {
    switch (p.value) {
        .id => {
            try jw.objectField("type");
            try jw.write("integer");
            try jw.objectField("minimum");
            try jw.write(1);
            try jw.objectField("maximum");
            try jw.write(std.math.maxInt(u64));
        },
        .text => |max| {
            try jw.objectField("type");
            try jw.write("string");
            try jw.objectField("minLength");
            try jw.write(1);
            try jw.objectField("maxLength");
            try jw.write(max);
            if (p.rule.pattern()) |pat| {
                try jw.objectField("pattern");
                try jw.write(pat);
            }
        },
        .choice => |ws| {
            try jw.objectField("enum");
            try jw.beginArray();
            for (ws) |word| try jw.write(word);
            try jw.endArray();
        },
        .number => |r| {
            try jw.objectField("type");
            try jw.write("integer");
            try jw.objectField("minimum");
            try jw.write(r.min);
            try jw.objectField("maximum");
            try jw.write(r.max);
        },
        .time => {
            try jw.objectField("type");
            try jw.write("string");
            try jw.objectField("format");
            try jw.write("date-time");
        },
        .path => {
            try jw.objectField("type");
            try jw.write("string");
            try jw.objectField("minLength");
            try jw.write(1);
            try jw.objectField("maxLength");
            try jw.write(api.Path.capacity);
        },
        .fd => {
            try jw.objectField("type");
            try jw.write("integer");
            try jw.objectField("minimum");
            try jw.write(0);
            try jw.objectField("maximum");
            try jw.write(std.math.maxInt(i32));
        },
        .on => {
            try jw.objectField("type");
            try jw.write("boolean");
        },
    }
}

fn writeParamSchema(jw: *Stringify, p: *const Param, argument_place: usize) Error!void {
    try jw.beginObject();
    if (p.most > 1) {
        try jw.objectField("type");
        try jw.write("array");
        try jw.objectField("items");
        try jw.beginObject();
        try writeValueKeys(jw, p);
        try jw.endObject();
        try jw.objectField("minItems");
        try jw.write(@as(u8, if (p.required) 1 else 0));
        try jw.objectField("maxItems");
        try jw.write(p.most);
    } else try writeValueKeys(jw, p);
    try jw.objectField("description");
    try jw.write(p.about);
    if (p.default) |d| {
        try jw.objectField("default");
        try jw.write(d);
    }
    if (p.flag) {
        try jw.objectField("x-silo-flag");
        var name_buf: [64]u8 = undefined;
        var nw: Writer = .fixed(&name_buf);
        help.writeParamName(&nw, p) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
        };
        try jw.write(nw.buffered());
    } else {
        try jw.objectField("x-silo-argument");
        try jw.write(argument_place);
    }
    try jw.endObject();
}

/// The JSON Schema of the arguments and flags of `action`, as one object. On its own, as
/// `--schema` prints it, it says what it is; in the manifest, the action says it.
pub fn writeInputSchema(jw: *Stringify, action: Action, own: bool) Error!void {
    const s = table.specOf(action);
    try jw.beginObject();
    if (own) {
        try jw.objectField("$schema");
        try jw.write("https://json-schema.org/draft/2020-12/schema");
        try jw.objectField("title");
        var title_buf: [64]u8 = undefined;
        try jw.write(std.fmt.bufPrint(&title_buf, "silo {s} {s}", .{ @tagName(table.groupOf(action)), table.nameOf(action) }) catch |err| switch (err) {
            error.NoSpaceLeft => return error.WriteFailed,
        });
        try jw.objectField("description");
        try jw.write(s.about);
    }
    try jw.objectField("type");
    try jw.write("object");
    try jw.objectField("properties");
    try jw.beginObject();
    var place: usize = 0;
    for (s.params) |*p| {
        try jw.objectField(p.name);
        try writeParamSchema(jw, p, place);
        if (!p.flag) place += 1;
    }
    try jw.endObject();
    // What is always given; no parameter of a form is.
    try jw.objectField("required");
    try jw.beginArray();
    for (s.params) |p| if (p.required) try jw.write(p.name);
    try jw.endArray();
    if (s.forms.len > 0) {
        // One form, whole, and nothing of the others.
        try jw.objectField("oneOf");
        try jw.beginArray();
        for (s.forms) |form| {
            try jw.beginObject();
            try jw.objectField("required");
            try jw.beginArray();
            for (form) |name| try jw.write(name);
            try jw.endArray();
            try jw.objectField("properties");
            try jw.beginObject();
            for (s.forms) |other| for (other) |name| {
                const mine = for (form) |n| {
                    if (std.mem.eql(u8, n, name)) break true;
                } else false;
                if (mine) continue;
                try jw.objectField(name);
                try jw.write(false);
            };
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();
    }
    if (s.exclusive.len > 0) {
        try jw.objectField("not");
        try jw.beginObject();
        try jw.objectField("anyOf");
        try jw.beginArray();
        for (s.exclusive, 0..) |a, i| for (s.exclusive[i + 1 ..]) |b| {
            try jw.beginObject();
            try jw.objectField("required");
            try jw.beginArray();
            try jw.write(a);
            try jw.write(b);
            try jw.endArray();
            try jw.endObject();
        };
        try jw.endArray();
        try jw.endObject();
    }
    if (s.needs.len > 0) {
        // A word of a choice, given, needs another parameter given too.
        try jw.objectField("allOf");
        try jw.beginArray();
        for (s.needs) |n| {
            try jw.beginObject();
            try jw.objectField("if");
            try jw.beginObject();
            try jw.objectField("properties");
            try jw.beginObject();
            try jw.objectField(n.choice);
            try jw.beginObject();
            try jw.objectField("const");
            try jw.write(n.word);
            try jw.endObject();
            try jw.endObject();
            try jw.objectField("required");
            try jw.beginArray();
            try jw.write(n.choice);
            try jw.endArray();
            try jw.endObject();
            try jw.objectField("then");
            try jw.beginObject();
            try jw.objectField("required");
            try jw.beginArray();
            try jw.write(n.needs);
            try jw.endArray();
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();
    }
    try jw.objectField("additionalProperties");
    try jw.write(false);
    try jw.endObject();
}

/// `--schema`: the schema of every action's arguments, or of a group's, or of one action's,
/// one per line.
pub fn writeSchemas(w: *Writer, scope: parse.Scope) Error!void {
    for (std.enums.values(Action)) |a| {
        if (scope.action) |only| {
            if (only != a) continue;
        } else if (scope.group) |g| {
            if (table.groupOf(a) != g) continue;
        }
        var jw: Stringify = .{ .writer = w };
        try writeInputSchema(&jw, a, true);
        try w.writeAll("\n");
    }
}

/// Every name an error can have, with its exit code: those of the command, then the engine's
/// refusals, each once.
fn writeErrors(jw: *Stringify) Error!void {
    try jw.beginArray();
    inline for (comptime std.meta.fieldNames(failure.Failure)) |name| {
        const f: ?failure.Failure = comptime if (std.mem.eql(u8, name, "refused"))
            null
        else if (std.mem.eql(u8, name, "usage"))
            failure.Failure{ .usage = .{ .scope = .{}, .problem = .no_group } }
        else
            @unionInit(failure.Failure, name, {});
        if (f) |known| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(failure.nameOf(known));
            try jw.objectField("exit");
            try jw.write(@backingInt(failure.exitOf(known)));
            try jw.objectField("about");
            try jw.write(failure.about(known));
            try jw.objectField("from");
            try jw.write("command");
            try jw.endObject();
        }
    }
    for (std.enums.values(api.ErrorCode)) |code| {
        const said_already = for (comptime std.meta.fieldNames(failure.Failure)) |name| {
            if (std.mem.eql(u8, name, @tagName(code))) break true;
        } else false;
        if (said_already) continue;
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(@tagName(code));
        try jw.objectField("exit");
        try jw.write(@backingInt(failure.exitOfCode(code)));
        try jw.objectField("about");
        try jw.write(failure.aboutCode(code));
        try jw.objectField("from");
        try jw.write("engine");
        try jw.endObject();
    }
    try jw.endArray();
}

fn writeGlobalFlags(jw: *Stringify) Error!void {
    try jw.beginArray();
    for (&table.global_params) |*p| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(p.name);
        try jw.objectField("schema");
        try writeParamSchema(jw, p, 0);
        try jw.endObject();
    }
    try jw.endArray();
}

fn writeAction(jw: *Stringify, comptime action: Action) Error!void {
    const s = table.specOf(action);
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(table.nameOf(action));
    try jw.objectField("about");
    try jw.write(s.about);
    try jw.objectField("kind");
    try jw.write(s.kind);
    try jw.objectField("usage");
    var buf: [512]u8 = undefined;
    var w: Writer = .fixed(&buf);
    help.writeUsage(&w, action) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };
    try jw.write(std.mem.trimEnd(u8, w.buffered(), "\n"));
    try jw.objectField("input");
    try writeInputSchema(jw, action, false);
    try jw.objectField("output");
    try jw.beginObject();
    try jw.objectField("shape");
    try jw.write(@tagName(s.shape));
    try jw.objectField("about");
    try jw.write(help.shapeAbout(s.shape));
    try jw.objectField("line");
    try writeLineRef(jw, action);
    try jw.endObject();
    try jw.objectField("refusals");
    try jw.beginArray();
    for (s.refusals) |code| try jw.write(@tagName(code));
    try jw.endArray();
    try jw.endObject();
}

/// `--llms`: the whole command, as one JSON object on one line.
pub fn writeManifest(w: *Writer) Error!void {
    var jw: Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("program");
    try jw.write("silo");
    try jw.objectField("version");
    try jw.write(version);
    try jw.objectField("protocol");
    try jw.write(api.version);
    try jw.objectField("about");
    try jw.write("silo calls Silo's engine on this Mac, through the same API as the Mac app: plain text for a person, and with --json one JSON object per line, each with \"v\":2. A line of the record keeps the record's own \"v\":1.");
    try jw.objectField("usage");
    try jw.write("silo <group> <action> [arguments] [flags]");
    try jw.objectField("conventions");
    try jw.beginArray();
    for ([_][]const u8{
        "Groups, actions, flags and the words of a choice are written with _ as the engine's API names them; - is read as _.",
        "A flag is written --name value or --name=value, before or after the arguments. After --, every word is an argument.",
        "An argument's place is its x-silo-argument in the action's input schema; a flag is written as its x-silo-flag. A flag of type array is given once for each value.",
        "With --json, an error goes to standard error as one line: {\"v\":2,\"error\":name,\"exit\":code,\"message\":text}.",
        "A read opens no session of the engine's: any number of reads takes none from the app or another caller.",
        "A secret's value is never an argument: secrets add reads it at a prompt that does not show it, or from --value-stdin or --value-fd, and never prints it.",
        "A call returns once the engine has accepted it: an operation it starts ends later, and engine follow shows when.",
        "With --json, a field X_ns that holds a time of the wall clock in nanoseconds since 1970 is followed by a field X, the same time as RFC 3339 text in UTC with nine digits of fraction, or null when X_ns is null. A reader that takes numbers as doubles, as jq and JavaScript do, loses the last digits of X_ns past 2^53: X keeps them. A time on the awake clock has no such field.",
        "engine follow, stopped by a signal, exits 0 when every line it printed is whole, and 4 (cut_line) when a reader that did not read held it in a write: what it printed may then end inside a line, which a program that reads the lines drops.",
    }) |c| try jw.write(c);
    try jw.endArray();
    try jw.objectField("flags");
    try writeGlobalFlags(&jw);
    try jw.objectField("exit_codes");
    try jw.beginArray();
    for (std.enums.values(table.Exit)) |e| {
        try jw.beginObject();
        try jw.objectField("code");
        try jw.write(@backingInt(e));
        try jw.objectField("name");
        try jw.write(@tagName(e));
        try jw.objectField("about");
        try jw.write(e.about());
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("errors");
    try writeErrors(&jw);
    try jw.objectField("error_line");
    try writeRef(&jw, "line." ++ comptime defName(table.ErrorLine));
    try jw.objectField("refusals_of_every_call");
    try jw.beginArray();
    for (table.shared_refusals) |code| try jw.write(@tagName(code));
    try jw.endArray();
    try jw.objectField("groups");
    try jw.beginArray();
    for (std.enums.values(api.Group)) |g| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(@tagName(g));
        try jw.objectField("about");
        try jw.write(table.groupAbout(g));
        try jw.objectField("actions");
        try jw.beginArray();
        inline for (comptime std.enums.values(Action)) |a| {
            if (table.groupOf(a) == g) try writeAction(&jw, a);
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endArray();
    // The schema of each kind of line, once: the actions' `output.line` point here.
    try jw.objectField("$defs");
    try writeDefs(&jw);
    try jw.endObject();
    try w.writeAll("\n");
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const Value = std.json.Value;

test "the manifest is one JSON object that names every action, flag, output and exit code" {
    const gpa = testing.allocator;
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeManifest(&aw.writer);
    const written = aw.written();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\n"));
    const parsed = try std.json.parseFromSlice(Value, gpa, written, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqual(@as(i64, 2), root.get("v").?.integer);
    var actions: usize = 0;
    for (root.get("groups").?.array.items) |g| {
        const group = std.meta.stringToEnum(api.Group, g.object.get("name").?.string).?;
        for (g.object.get("actions").?.array.items) |a| {
            const name = a.object.get("name").?.string;
            const action = for (std.enums.values(Action)) |x| {
                if (table.groupOf(x) == group and std.mem.eql(u8, table.nameOf(x), name)) break x;
            } else return error.TestUnexpectedResult;
            const s = table.specOf(action);
            actions += 1;
            // The input schema names each parameter of the table, and no other.
            const props = a.object.get("input").?.object.get("properties").?.object;
            try testing.expectEqual(s.params.len, props.count());
            for (s.params) |p| try testing.expect(props.get(p.name) != null);
            try testing.expect(a.object.get("output").?.object.get("line") != null);
        }
    }
    try testing.expectEqual(std.enums.values(Action).len, actions);
    try testing.expectEqual(@as(usize, std.enums.values(table.Exit).len), root.get("exit_codes").?.array.items.len);
    try testing.expectEqual(@as(usize, 5), root.get("exit_codes").?.array.items.len);
    // The conventions say how a time is printed with --json, and what exit 4 of follow means.
    var says_time = false;
    var says_cut = false;
    for (root.get("conventions").?.array.items) |c| {
        if (std.mem.indexOf(u8, c.string, "RFC 3339") != null and std.mem.indexOf(u8, c.string, "X_ns") != null) says_time = true;
        if (std.mem.indexOf(u8, c.string, "4 (cut_line)") != null) says_cut = true;
    }
    try testing.expect(says_time and says_cut);
    // Each refusal of the engine is listed with the exit code it gives.
    for (std.enums.values(api.ErrorCode)) |code| {
        for (root.get("errors").?.array.items) |e| {
            if (!std.mem.eql(u8, e.object.get("name").?.string, @tagName(code))) continue;
            if (e.object.get("exit").?.integer != @backingInt(failure.exitOfCode(code))) {
                std.debug.print("{s} is listed with exit {d}, and exits with {d}\n", .{ @tagName(code), e.object.get("exit").?.integer, @backingInt(failure.exitOfCode(code)) });
                return error.TestUnexpectedResult;
            }
        }
    }
    // Every refusal of the engine has an exit code, once.
    for (std.enums.values(api.ErrorCode)) |code| {
        var seen: usize = 0;
        for (root.get("errors").?.array.items) |e| {
            if (std.mem.eql(u8, e.object.get("name").?.string, @tagName(code))) seen += 1;
        }
        try testing.expectEqual(@as(usize, 1), seen);
    }
    for (table.global_params) |p| {
        const found = for (root.get("flags").?.array.items) |f| {
            if (std.mem.eql(u8, f.object.get("name").?.string, p.name)) break true;
        } else false;
        try testing.expect(found);
    }
}
