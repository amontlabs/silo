//! The source check of the core (`engine-states-and-failures`, `tigerstyle-by-place`). It reads
//! every file of `src/core/` with Zig's own parser, so that comments and strings never count as
//! code, and refuses the ways of writing that the compiler lets through:
//!
//! - an `else` prong in a `switch`: a state or a failure is read by a `switch` that names every case;
//! - comparing a value with an enum literal (`== .running`), which forgets the cases added later;
//! - `catch unreachable`, and any `catch` that does not name its failure and `switch` on it;
//! - a bare `unreachable` and `@setRuntimeSafety`: every stop is a defined stop;
//! - `@truncate`, `@ptrCast`, `@bitCast`, `@intCast` and `+%`, `-%`, `*%` outside `checked.zig`;
//! - a print or a log;
//! - `TODO` and `FIXME`;
//! - an `@import` of anything but `std`, a file of the core, or the protocol;
//! - building an `Input` anywhere but in `input.zig`.
//!
//! Test blocks are not read: they are not part of what ships. `check/planted/` holds one file
//! per refused form, and this check's own test fails unless it refuses every one of them
//! (`check-must-catch-a-fault`).

const std = @import("std");
const Ast = std.zig.Ast;

pub const Rule = enum {
    parse_error,
    else_prong,
    tag_comparison,
    catch_unreachable,
    catch_wildcard,
    bare_unreachable,
    set_runtime_safety,
    unchecked_cast,
    wrapping_arithmetic,
    print_or_log,
    todo_marker,
    foreign_import,
    input_built_outside,
};

pub const Finding = struct {
    rule: Rule,
    line: usize,
    column: usize,
};

/// The file that may narrow and wrap.
const checked_file = "checked.zig";
/// The file that may build an `Input`.
const input_file = "input.zig";
/// The protocol, the one import of the core outside itself and `std`.
const protocol_import = "../protocol/api.zig";

const Checker = struct {
    tree: *const Ast,
    gpa: std.mem.Allocator,
    findings: *std.ArrayList(Finding),
    may_cast: bool,
    may_build_input: bool,
    tests: std.ArrayList([2]Ast.TokenIndex) = .empty,

    fn report(c: *Checker, rule: Rule, token: Ast.TokenIndex) !void {
        const loc = c.tree.tokenLocation(0, token);
        try c.findings.append(c.gpa, .{ .rule = rule, .line = loc.line + 1, .column = loc.column + 1 });
    }

    fn inTest(c: *const Checker, token: Ast.TokenIndex) bool {
        for (c.tests.items) |range| {
            if (token >= range[0] and token <= range[1]) return true;
        }
        return false;
    }

    fn slice(c: *const Checker, token: Ast.TokenIndex) []const u8 {
        return c.tree.tokenSlice(token);
    }

    fn isIdentifier(c: *const Checker, node: Ast.Node.Index, name: []const u8) bool {
        return c.tree.nodeTag(node) == .identifier and std.mem.eql(u8, c.slice(c.tree.nodeMainToken(node)), name);
    }

    /// Whether `node` names a type `Input` or `ValidatedInput`, bare or through a field access.
    fn namesInput(c: *const Checker, node: Ast.Node.Index) bool {
        const name_token = switch (c.tree.nodeTag(node)) {
            .identifier => c.tree.nodeMainToken(node),
            .field_access => c.tree.nodeData(node).node_and_token[1],
            else => return false,
        };
        const name = c.slice(name_token);
        return std.mem.eql(u8, name, "Input") or std.mem.eql(u8, name, "ValidatedInput");
    }

    fn checkNode(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        switch (tree.nodeTag(node)) {
            .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
                const case = tree.fullSwitchCase(node).?;
                if (case.ast.values.len == 0) try c.report(.else_prong, tree.firstToken(node));
            },
            .equal_equal, .bang_equal => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (tree.nodeTag(lhs) == .enum_literal or tree.nodeTag(rhs) == .enum_literal) {
                    try c.report(.tag_comparison, main_token);
                }
            },
            .@"catch" => {
                const rhs = tree.nodeData(node).node_and_node[1];
                if (tree.nodeTag(rhs) == .unreachable_literal) {
                    try c.report(.catch_unreachable, main_token);
                } else {
                    const named = tree.tokenTag(main_token + 1) == .pipe;
                    const switches = switch (tree.nodeTag(rhs)) {
                        .@"switch", .switch_comma => true,
                        else => false,
                    };
                    if (!named or !switches) try c.report(.catch_wildcard, main_token);
                }
            },
            .unreachable_literal => try c.report(.bare_unreachable, main_token),
            .add_wrap, .sub_wrap, .mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap, .negation_wrap => {
                if (!c.may_cast) try c.report(.wrapping_arithmetic, main_token);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => try c.checkBuiltin(node),
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const name = c.slice(field);
                if (std.mem.eql(u8, name, "log") and c.isIdentifier(lhs, "std")) try c.report(.print_or_log, field);
                if (std.mem.eql(u8, name, "print") and tree.nodeTag(lhs) == .field_access and
                    std.mem.eql(u8, c.slice(tree.nodeData(lhs).node_and_token[1]), "debug"))
                {
                    try c.report(.print_or_log, field);
                }
            },
            .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                var buf: [2]Ast.Node.Index = undefined;
                const init = tree.fullStructInit(&buf, node).?;
                if (init.ast.type_expr.unwrap()) |type_expr| {
                    if (!c.may_build_input and c.namesInput(type_expr)) try c.report(.input_built_outside, main_token);
                }
            },
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                const decl = tree.fullVarDecl(node).?;
                const type_node = decl.ast.type_node.unwrap() orelse return;
                const init_node = decl.ast.init_node.unwrap() orelse return;
                if (!c.may_build_input and c.namesInput(type_node) and c.isIdentifier(init_node, "undefined")) {
                    try c.report(.input_built_outside, main_token);
                }
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buf, node).?;
                if (c.may_build_input) return;
                const callee_name = switch (tree.nodeTag(call.ast.fn_expr)) {
                    .identifier => c.slice(tree.nodeMainToken(call.ast.fn_expr)),
                    .field_access => c.slice(tree.nodeData(call.ast.fn_expr).node_and_token[1]),
                    else => return,
                };
                if (!std.mem.eql(u8, callee_name, "zeroes")) return;
                for (call.ast.params) |param| {
                    if (c.namesInput(param)) try c.report(.input_built_outside, main_token);
                }
            },
            else => {},
        }
    }

    fn checkBuiltin(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        const name = c.slice(main_token);
        const casts = [_][]const u8{ "@truncate", "@ptrCast", "@bitCast", "@intCast" };
        if (std.mem.eql(u8, name, "@setRuntimeSafety")) return c.report(.set_runtime_safety, main_token);
        for (casts) |cast| {
            if (std.mem.eql(u8, name, cast) and !c.may_cast) return c.report(.unchecked_cast, main_token);
        }
        if (std.mem.eql(u8, name, "@embedFile") or std.mem.eql(u8, name, "@cImport")) {
            return c.report(.foreign_import, main_token);
        }
        if (!std.mem.eql(u8, name, "@import")) return;
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node).?;
        if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return c.report(.foreign_import, main_token);
        const literal = c.slice(tree.nodeMainToken(params[0]));
        const path = literal[1 .. literal.len - 1];
        const sibling = std.mem.endsWith(u8, path, ".zig") and std.mem.indexOfScalar(u8, path, '/') == null;
        if (!(std.mem.eql(u8, path, "std") or std.mem.eql(u8, path, protocol_import) or sibling)) {
            try c.report(.foreign_import, main_token);
        }
    }

    /// `.seal = ...` and `x.seal = ...` build or change an `Input`.
    fn checkSeal(c: *Checker) !void {
        const tree = c.tree;
        if (c.may_build_input) return;
        var token: Ast.TokenIndex = 1;
        while (token + 1 < tree.tokens.len) : (token += 1) {
            if (tree.tokenTag(token) != .identifier) continue;
            if (!std.mem.eql(u8, c.slice(token), "seal")) continue;
            if (tree.tokenTag(token - 1) == .period and tree.tokenTag(token + 1) == .equal and !c.inTest(token)) {
                try c.report(.input_built_outside, token);
            }
        }
    }

    /// `TODO` and `FIXME` anywhere but inside a string literal.
    fn checkMarkers(c: *Checker, source: []const u8) !void {
        const tree = c.tree;
        for ([_][]const u8{ "TODO", "FIXME" }) |marker| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, source, from, marker)) |pos| : (from = pos + marker.len) {
                if (inString(tree, pos)) continue;
                const line = std.mem.count(u8, source[0..pos], "\n") + 1;
                const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..pos], '\n')) |nl| nl + 1 else 0;
                try c.findings.append(c.gpa, .{ .rule = .todo_marker, .line = line, .column = pos - line_start + 1 });
            }
        }
    }
};

fn inString(tree: *const Ast, pos: usize) bool {
    for (tree.tokens.items(.tag), tree.tokens.items(.start), 0..) |tag, start, i| {
        switch (tag) {
            .string_literal, .multiline_string_literal_line, .char_literal => {
                const len = tree.tokenSlice(@intCast(i)).len;
                if (pos >= start and pos < start + len) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Checks one file of the core. `file_name` is its base name, which decides the files allowed
/// to cast and to build an `Input`.
pub fn checkSource(
    gpa: std.mem.Allocator,
    file_name: []const u8,
    source: [:0]const u8,
    findings: *std.ArrayList(Finding),
) !void {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        try findings.append(gpa, .{ .rule = .parse_error, .line = loc.line + 1, .column = loc.column + 1 });
        return;
    }
    var c: Checker = .{
        .tree = &tree,
        .gpa = gpa,
        .findings = findings,
        .may_cast = std.mem.eql(u8, file_name, checked_file),
        .may_build_input = std.mem.eql(u8, file_name, input_file),
    };
    defer c.tests.deinit(gpa);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) {
            try c.tests.append(gpa, .{ tree.firstToken(decl), tree.lastToken(decl) });
        }
    }
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node == .root) continue;
        if (c.inTest(tree.nodeMainToken(node))) continue;
        try c.checkNode(node);
    }
    try c.checkSeal();
    try c.checkMarkers(source);
}

pub const Report = struct {
    /// Files of the core and what each breaks.
    core_findings: usize = 0,
    /// Planted files the check did not refuse for their rule.
    planted_missed: usize = 0,
    planted_count: usize = 0,
    core_files: usize = 0,
};

/// The rule a planted file is planted for: its name up to the first `-` or `.`.
pub fn plantedRule(file_name: []const u8) ?Rule {
    const end = std.mem.indexOfAny(u8, file_name, "-.") orelse return null;
    return std.meta.stringToEnum(Rule, file_name[0..end]);
}

/// Checks every `.zig` file of `core_dir`, and that every file of `planted_dir` is refused for
/// the rule its name gives.
pub fn run(gpa: std.mem.Allocator, io: std.Io, core_path: []const u8, planted_path: []const u8, verbose: bool) !Report {
    var report: Report = .{};
    var findings: std.ArrayList(Finding) = .empty;
    defer findings.deinit(gpa);

    const cwd = std.Io.Dir.cwd();
    var core_dir = try cwd.openDir(io, core_path, .{ .iterate = true });
    defer core_dir.close(io);
    var it = core_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const source = try core_dir.readFileAllocOptions(io, entry.name, gpa, .limited(1 << 22), .of(u8), 0);
        defer gpa.free(source);
        findings.clearRetainingCapacity();
        try checkSource(gpa, entry.name, source, &findings);
        report.core_files += 1;
        for (findings.items) |f| {
            report.core_findings += 1;
            std.debug.print("{s}/{s}:{d}:{d}: refused: {s}\n", .{ core_path, entry.name, f.line, f.column, @tagName(f.rule) });
        }
    }

    var planted_dir = try cwd.openDir(io, planted_path, .{ .iterate = true });
    defer planted_dir.close(io);
    var pit = planted_dir.iterate();
    while (try pit.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        report.planted_count += 1;
        const rule = plantedRule(entry.name) orelse {
            report.planted_missed += 1;
            std.debug.print("{s}/{s}: the name names no rule\n", .{ planted_path, entry.name });
            continue;
        };
        const source = try planted_dir.readFileAllocOptions(io, entry.name, gpa, .limited(1 << 20), .of(u8), 0);
        defer gpa.free(source);
        findings.clearRetainingCapacity();
        // A planted file is checked as an ordinary file of the core.
        try checkSource(gpa, "planted.zig", source, &findings);
        var caught = false;
        for (findings.items) |f| {
            if (f.rule == rule) caught = true;
        }
        if (!caught) {
            report.planted_missed += 1;
            std.debug.print("{s}/{s}: not refused for {s}\n", .{ planted_path, entry.name, @tagName(rule) });
        } else if (verbose) {
            std.debug.print("{s}/{s}: refused for {s}\n", .{ planted_path, entry.name, @tagName(rule) });
        }
    }
    return report;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: source-check <core dir> <planted dir>\n", .{});
        std.process.exit(2);
    }
    const report = try run(init.gpa, init.io, args[1], args[2], false);
    std.debug.print("source check: {d} files of the core, {d} refused forms; {d} planted files, {d} missed\n", .{
        report.core_files, report.core_findings, report.planted_count, report.planted_missed,
    });
    if (report.core_files == 0 or report.planted_count == 0 or report.core_findings != 0 or report.planted_missed != 0) {
        std.process.exit(1);
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const paths = @import("paths");

fn findingsOf(file_name: []const u8, source: [:0]const u8) !std.ArrayList(Finding) {
    var findings: std.ArrayList(Finding) = .empty;
    try checkSource(testing.allocator, file_name, source, &findings);
    return findings;
}

test "the core passes, and every planted file is refused for its rule" {
    const report = try run(testing.allocator, testing.io, paths.core_dir, paths.planted_dir, false);
    try testing.expect(report.core_files > 0);
    try testing.expectEqual(@as(usize, 0), report.core_findings);
    try testing.expect(report.planted_count >= std.enums.values(Rule).len - 1);
    try testing.expectEqual(@as(usize, 0), report.planted_missed);
}

test "every rule but parse_error has a planted file" {
    const cwd = std.Io.Dir.cwd();
    var dir = try cwd.openDir(testing.io, paths.planted_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    var seen = std.EnumSet(Rule).empty;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (plantedRule(entry.name)) |rule| seen.insert(rule);
    }
    for (std.enums.values(Rule)) |rule| {
        switch (rule) {
            .parse_error => {},
            else => if (!seen.contains(rule)) {
                std.debug.print("no planted file for {s}\n", .{@tagName(rule)});
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "words in comments and strings are not code" {
    var findings = try findingsOf("state.zig",
        \\//! A `switch` with `else`, `catch unreachable` and std.debug.print in a comment.
        \\const std = @import("std");
        \\const api = @import("../protocol/api.zig");
        \\const ids = @import("ids.zig");
        \\const words = "catch unreachable; else => TODO";
        \\const E = enum { a, b };
        \\fn f(e: E) u8 {
        \\    return switch (e) {
        \\        .a => 1,
        \\        .b => 2,
        \\    };
        \\}
        \\fn g(x: error{A}!u8) u8 {
        \\    return x catch |err| switch (err) {
        \\        error.A => 0,
        \\    };
        \\}
        \\fn h(a: E, b: E) bool {
        \\    return a == b;
        \\}
        \\test "tests are not read" {
        \\    _ = 1 +% 1;
        \\    const x: u8 = @intCast(@as(u16, 1));
        \\    _ = x;
        \\}
        \\
    );
    defer findings.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

test "the exempt files may do what they are exempt for, and only that" {
    const source =
        \\fn f(x: u16) u8 {
        \\    return @intCast(x +% 1);
        \\}
        \\
    ;
    var in_checked = try findingsOf("checked.zig", source);
    defer in_checked.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), in_checked.items.len);
    var elsewhere = try findingsOf("core.zig", source);
    defer elsewhere.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), elsewhere.items.len);

    const builds =
        \\fn f() Input {
        \\    return .{ .seal = .validated, .body = undefined };
        \\}
        \\
    ;
    var in_input = try findingsOf("input.zig", builds);
    defer in_input.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), in_input.items.len);
    var outside = try findingsOf("core.zig", builds);
    defer outside.deinit(testing.allocator);
    try testing.expectEqual(Rule.input_built_outside, outside.items[0].rule);
}
