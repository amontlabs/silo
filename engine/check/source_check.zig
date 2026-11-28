//! The source check of the core (`engine-states-and-failures`, `tigerstyle-by-place`). It reads
//! every file under `src/core/`, in every folder, with Zig's own parser, so that comments and
//! strings never count as code, and refuses the ways of writing that the compiler lets through:
//!
//! - an `else` or `_` prong in a `switch`: a state or a failure is read by a `switch` that names
//!   every case;
//! - comparing a value with an enum tag (`== .running`, `== State.running`), which forgets the
//!   cases added later;
//! - `catch unreachable`, and any `catch` that does not name its failure and `switch` on it;
//! - a function whose failures are inferred (`!T`) rather than a set it names;
//! - a bare `unreachable`, `@panic` and `@setRuntimeSafety`: every stop is a defined stop;
//! - `@truncate`, `@ptrCast`, `@bitCast`, `@intCast` and `+%`, `-%`, `*%` outside `checked.zig`;
//! - a print or a log;
//! - the parts of `std` that reach the disk, the network, the clock, threads, the process or
//!   the heap;
//! - `TODO` and `FIXME`;
//! - an `@import` of anything but `std`, a file of the core, or the protocol;
//! - building an `Input`, or holding one that can be changed, anywhere but in `input.zig`.
//!
//! Test blocks are not read: they are not part of what ships. `check/planted/` holds files of
//! refused forms, each named for its rule, and this check's own test fails unless it refuses
//! every one of them, and unless every rule has one (`check-must-catch-a-fault`).

const std = @import("std");
const Ast = std.zig.Ast;

pub const Rule = enum {
    parse_error,
    else_prong,
    underscore_prong,
    tag_comparison,
    catch_unreachable,
    catch_wildcard,
    inferred_error_set,
    bare_unreachable,
    panic,
    set_runtime_safety,
    unchecked_cast,
    wrapping_arithmetic,
    print_or_log,
    io_import,
    todo_marker,
    foreign_import,
    input_built_outside,
    input_mutable,
};

pub const Finding = struct {
    rule: Rule,
    line: usize,
    column: usize,
};

/// The file that may narrow and wrap, by its path under `src/core/`.
const checked_file = "checked.zig";
/// The file that may build an `Input`, by its path under `src/core/`.
const input_file = "input.zig";
/// The protocol, the one file outside the core it may import, relative to `src/core/`.
const protocol_file = "../protocol/api.zig";
/// The parts of `std` the core never reaches: disk, network, clock, threads, process, heap.
const io_parts = [_][]const u8{ "Io", "fs", "net", "Thread", "os", "posix", "heap", "process", "time", "c", "Progress", "Random", "Build", "http", "child_process" };

const Checker = struct {
    tree: *const Ast,
    gpa: std.mem.Allocator,
    findings: *std.ArrayList(Finding),
    /// The file's path under `src/core/`.
    path: []const u8,
    may_cast: bool,
    may_build_input: bool,
    /// The names of the enum, tagged union and error set types of the core and the protocol.
    enums: *const Names,
    /// Names bound to an `Input` in this file: constants made by `validate` or `fromLog`, and
    /// parameters of type `Input`.
    inputs: Names = .empty,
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

    fn unwrap(c: *const Checker, node: Ast.Node.Index) Ast.Node.Index {
        var n = node;
        var depth: usize = 0;
        while (c.tree.nodeTag(n) == .grouped_expression and depth < 64) : (depth += 1) {
            n = c.tree.nodeData(n).node_and_token[0];
        }
        return n;
    }

    fn isIdentifier(c: *const Checker, node: Ast.Node.Index, name: []const u8) bool {
        return c.tree.nodeTag(node) == .identifier and std.mem.eql(u8, c.slice(c.tree.nodeMainToken(node)), name);
    }

    /// The last name of an identifier or a field access.
    fn lastName(c: *const Checker, node: Ast.Node.Index) ?[]const u8 {
        return switch (c.tree.nodeTag(node)) {
            .identifier => c.slice(c.tree.nodeMainToken(node)),
            .field_access => c.slice(c.tree.nodeData(node).node_and_token[1]),
            else => null,
        };
    }

    /// Whether `node` names a type `Input` or `ValidatedInput`, bare or through a field access.
    fn namesInput(c: *const Checker, node: Ast.Node.Index) bool {
        const name = c.lastName(node) orelse return false;
        return std.mem.eql(u8, name, "Input") or std.mem.eql(u8, name, "ValidatedInput");
    }

    /// Whether `node` reads a tag: `.running`, `State.running` where `State` is an enum, tagged
    /// union or error set of the core or the protocol, `error.Name`, or the tag of a value
    /// (`std.meta.activeTag`, `@intFromEnum`, `@tagName`). A constant such as `Limits.max` is
    /// not a tag.
    fn isTag(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        switch (tree.nodeTag(n)) {
            .enum_literal, .error_value => return true,
            .field_access => {
                const lhs = c.unwrap(tree.nodeData(n).node_and_token[0]);
                const owner = c.lastName(lhs) orelse return false;
                return c.enums.contains(owner);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                const name = c.slice(tree.nodeMainToken(n));
                for ([_][]const u8{ "@intFromEnum", "@backingInt", "@tagName", "@intFromError", "@errorName" }) |reads_tag| {
                    if (std.mem.eql(u8, name, reads_tag)) return true;
                }
                return false;
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buf, n).?;
                const callee = c.lastName(call.ast.fn_expr) orelse return false;
                return std.mem.eql(u8, callee, "activeTag");
            },
            else => return false,
        }
    }

    /// Whether `node` is `std`, by its name or as `@import("std")`.
    fn isStd(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        const n = c.unwrap(node);
        if (c.isIdentifier(n, "std")) return true;
        switch (tree.nodeTag(n)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => return false,
        }
        if (!std.mem.eql(u8, c.slice(tree.nodeMainToken(n)), "@import")) return false;
        var buf: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, n).?;
        if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return false;
        const path = std.zig.string_literal.parseAlloc(c.gpa, c.slice(tree.nodeMainToken(params[0]))) catch return false;
        defer c.gpa.free(path);
        return std.mem.eql(u8, path, "std");
    }

    /// Whether `node` is a name bound to an `Input`, or such a name dereferenced.
    fn namesBoundInput(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        if (tree.nodeTag(n) == .deref) n = c.unwrap(tree.nodeData(n).node);
        if (tree.nodeTag(n) != .identifier) return false;
        return c.inputs.contains(c.slice(tree.nodeMainToken(n)));
    }

    /// The root name of an assignment's target: `in` for `in.body.x = ...`.
    fn rootName(c: *const Checker, node: Ast.Node.Index) ?[]const u8 {
        const tree = c.tree;
        var n = c.unwrap(node);
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            switch (tree.nodeTag(n)) {
                .field_access => n = c.unwrap(tree.nodeData(n).node_and_token[0]),
                .deref, .unwrap_optional => n = c.unwrap(tree.nodeData(n).node),
                .array_access => n = c.unwrap(tree.nodeData(n).node_and_node[0]),
                .identifier => return c.slice(tree.nodeMainToken(n)),
                else => return null,
            }
        }
        return null;
    }

    /// Collects the names bound to an `Input`, before the nodes are checked.
    fn collectInputs(c: *Checker) !void {
        const tree = c.tree;
        if (c.may_build_input) return;
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            switch (tree.nodeTag(node)) {
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                    const decl = tree.fullVarDecl(node).?;
                    const by_type = if (decl.ast.type_node.unwrap()) |t| c.namesInput(t) else false;
                    const by_init = if (decl.ast.init_node.unwrap()) |init| c.makesInput(init) else false;
                    if (by_type or by_init) try c.inputs.put(c.gpa, c.slice(decl.ast.mut_token + 1), {});
                },
                .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                    var buf: [1]Ast.Node.Index = undefined;
                    const proto = tree.fullFnProto(&buf, node).?;
                    var it = proto.iterate(tree);
                    while (it.next()) |param| {
                        const type_expr = param.type_expr orelse continue;
                        const name = param.name_token orelse continue;
                        var t = type_expr;
                        if (tree.fullPtrType(t)) |ptr| t = ptr.ast.child_type;
                        if (c.namesInput(t)) try c.inputs.put(c.gpa, c.slice(name), {});
                    }
                },
                else => {},
            }
        }
    }

    fn checkNode(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        switch (tree.nodeTag(node)) {
            .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
                const case = tree.fullSwitchCase(node).?;
                if (case.ast.values.len == 0) try c.report(.else_prong, tree.firstToken(node));
                for (case.ast.values) |value| {
                    if (c.isIdentifier(value, "_")) try c.report(.underscore_prong, tree.nodeMainToken(value));
                }
            },
            .equal_equal, .bang_equal => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (c.isTag(lhs) or c.isTag(rhs)) try c.report(.tag_comparison, main_token);
            },
            .@"catch" => try c.checkCatch(node),
            .unreachable_literal => try c.report(.bare_unreachable, main_token),
            .add_wrap, .sub_wrap, .mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap, .negation_wrap => {
                if (!c.may_cast) try c.report(.wrapping_arithmetic, main_token);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => try c.checkBuiltin(node),
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const raw_name = c.slice(field);
                const name = if (raw_name.len >= 3 and std.mem.startsWith(u8, raw_name, "@\"") and raw_name[raw_name.len - 1] == '"')
                    raw_name[2 .. raw_name.len - 1]
                else
                    raw_name;
                if (c.isStd(lhs)) {
                    if (std.mem.eql(u8, name, "log")) try c.report(.print_or_log, field);
                    for (io_parts) |part| {
                        if (std.mem.eql(u8, name, part)) try c.report(.io_import, field);
                    }
                }
                if (std.mem.eql(u8, name, "print") and tree.nodeTag(lhs) == .field_access and
                    std.mem.eql(u8, c.slice(tree.nodeData(lhs).node_and_token[1]), "debug"))
                {
                    try c.report(.print_or_log, field);
                }
            },
            .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                var buf: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buf, node).?;
                if (proto.ast.return_type.unwrap()) |return_type| {
                    const first = tree.firstToken(return_type);
                    if (first > 0 and tree.tokenTag(first - 1) == .bang) try c.report(.inferred_error_set, first - 1);
                }
            },
            .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
                var buf: [2]Ast.Node.Index = undefined;
                const init = tree.fullStructInit(&buf, node).?;
                if (init.ast.type_expr.unwrap()) |type_expr| {
                    if (!c.may_build_input and c.namesInput(type_expr)) try c.report(.input_built_outside, main_token);
                }
            },
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => try c.checkVarDecl(node),
            .assign, .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shr, .assign_bit_and, .assign_bit_xor, .assign_bit_or => {
                if (c.may_build_input) return;
                const target = tree.nodeData(node).node_and_node[0];
                if (c.rootName(target)) |root| {
                    if (c.inputs.contains(root)) try c.report(.input_mutable, main_token);
                }
            },
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                if (c.may_build_input) return;
                const ptr = tree.fullPtrType(node).?;
                if (ptr.const_token == null and c.namesInput(ptr.ast.child_type)) try c.report(.input_mutable, main_token);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buf: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buf, node).?;
                if (c.may_build_input) return;
                const callee = c.lastName(call.ast.fn_expr) orelse return;
                if (!std.mem.eql(u8, callee, "zeroes")) return;
                for (call.ast.params) |param| {
                    if (c.namesInput(param)) try c.report(.input_built_outside, main_token);
                }
            },
            else => {},
        }
    }

    /// A `catch` names its failure and is a `switch` on that name.
    fn checkCatch(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        const rhs = tree.nodeData(node).node_and_node[1];
        if (tree.nodeTag(rhs) == .unreachable_literal) return c.report(.catch_unreachable, main_token);
        if (tree.tokenTag(main_token + 1) != .pipe) return c.report(.catch_wildcard, main_token);
        const capture = c.slice(main_token + 2);
        const sw = tree.fullSwitch(rhs) orelse return c.report(.catch_wildcard, main_token);
        if (!c.isIdentifier(sw.ast.condition, capture)) return c.report(.catch_wildcard, main_token);
    }

    fn checkVarDecl(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        const decl = tree.fullVarDecl(node).?;
        if (c.may_build_input) return;
        const type_node = decl.ast.type_node.unwrap();
        const init_node = decl.ast.init_node.unwrap();
        if (type_node) |t| {
            if (c.namesInput(t)) {
                if (init_node) |i| {
                    if (c.isIdentifier(i, "undefined")) return c.report(.input_built_outside, main_token);
                }
            }
        }
        if (tree.tokenTag(main_token) != .keyword_var) return;
        // An `Input` is held in a constant, so nothing changes it after validation.
        if (type_node) |t| {
            if (c.namesInput(t)) return c.report(.input_mutable, main_token);
        }
        if (init_node) |i| {
            if (c.makesInput(i) or c.namesBoundInput(i)) return c.report(.input_mutable, main_token);
        }
    }

    /// Whether `node` is a call of `validate` or `fromLog`, through `try` or not.
    fn makesInput(c: *const Checker, node: Ast.Node.Index) bool {
        const tree = c.tree;
        var n = c.unwrap(node);
        if (tree.nodeTag(n) == .@"try") n = c.unwrap(tree.nodeData(n).node);
        var buf: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buf, n) orelse return false;
        const callee = c.lastName(call.ast.fn_expr) orelse return false;
        return std.mem.eql(u8, callee, "validate") or std.mem.eql(u8, callee, "fromLog");
    }

    fn checkBuiltin(c: *Checker, node: Ast.Node.Index) !void {
        const tree = c.tree;
        const main_token = tree.nodeMainToken(node);
        const name = c.slice(main_token);
        const casts = [_][]const u8{ "@truncate", "@ptrCast", "@bitCast", "@intCast" };
        if (std.mem.eql(u8, name, "@setRuntimeSafety")) return c.report(.set_runtime_safety, main_token);
        if (std.mem.eql(u8, name, "@panic")) return c.report(.panic, main_token);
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
        // The path as the compiler reads it, escapes undone.
        const target = std.zig.string_literal.parseAlloc(c.gpa, c.slice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return c.report(.foreign_import, main_token),
        };
        defer c.gpa.free(target);
        if (std.mem.eql(u8, target, "std")) return;
        if (!try allowedImport(c.gpa, c.path, target)) try c.report(.foreign_import, main_token);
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

/// Whether a file at `path` under `src/core/` may import `target`: a `.zig` file that stays
/// under `src/core/`, or the protocol.
fn allowedImport(gpa: std.mem.Allocator, path: []const u8, target: []const u8) !bool {
    if (!std.mem.endsWith(u8, target, ".zig")) return false;
    if (std.mem.startsWith(u8, target, "/")) return false;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);
    // The parts of the importing file's folder, under `src/core/`.
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |end| {
        var it = std.mem.splitScalar(u8, path[0..end], '/');
        while (it.next()) |part| try parts.append(gpa, part);
    }
    var up: usize = 0;
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) {
                _ = parts.pop();
            } else {
                up += 1;
            }
        } else if (up > 0 and parts.items.len == 0 and up == 1 and std.mem.eql(u8, part, "protocol")) {
            try parts.append(gpa, "\x00protocol");
        } else {
            try parts.append(gpa, part);
        }
    }
    if (up == 0) return true;
    // Out of `src/core/`: only to the protocol itself.
    return up == 1 and parts.items.len == 2 and std.mem.eql(u8, parts.items[0], "\x00protocol") and
        std.mem.eql(u8, parts.items[1], "api.zig");
}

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

/// Checks one file of the core. `path` is its path under `src/core/`, which decides the files
/// allowed to cast and to build an `Input`, and where its imports lead.
pub const Names = std.StringHashMapUnmanaged(void);

/// Adds to `names` the enum, tagged union and error set types `source` declares.
pub fn collectEnums(gpa: std.mem.Allocator, source: [:0]const u8, names: *Names) !void {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        const decl = tree.fullVarDecl(node).?;
        const init = decl.ast.init_node.unwrap() orelse continue;
        const is_enum = switch (tree.nodeTag(init)) {
            .error_set_decl, .merge_error_sets => true,
            .tagged_union, .tagged_union_trailing, .tagged_union_two, .tagged_union_two_trailing => true,
            .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => true,
            .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing, .container_decl_arg, .container_decl_arg_trailing => tree.tokenTag(tree.nodeMainToken(init)) == .keyword_enum,
            else => false,
        };
        if (!is_enum) continue;
        // The names are kept past the tree: copy them.
        const name = try gpa.dupe(u8, tree.tokenSlice(decl.ast.mut_token + 1));
        const entry = try names.getOrPut(gpa, name);
        if (entry.found_existing) gpa.free(name);
    }
}

pub fn freeNames(gpa: std.mem.Allocator, names: *Names) void {
    var it = names.keyIterator();
    while (it.next()) |key| gpa.free(key.*);
    names.deinit(gpa);
}

/// Checks one file, knowing only the enum types it declares itself.
pub fn checkSource(
    gpa: std.mem.Allocator,
    path: []const u8,
    source: [:0]const u8,
    findings: *std.ArrayList(Finding),
) !void {
    var enums: Names = .empty;
    defer freeNames(gpa, &enums);
    try collectEnums(gpa, source, &enums);
    try checkSourceWith(gpa, path, source, &enums, findings);
}

pub fn checkSourceWith(
    gpa: std.mem.Allocator,
    path: []const u8,
    source: [:0]const u8,
    enums: *const Names,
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
        .path = path,
        .may_cast = std.mem.eql(u8, path, checked_file),
        .may_build_input = std.mem.eql(u8, path, input_file),
        .enums = enums,
    };
    defer c.tests.deinit(gpa);
    defer c.inputs.deinit(gpa);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) == .test_decl) {
            try c.tests.append(gpa, .{ tree.firstToken(decl), tree.lastToken(decl) });
        }
    }
    try c.collectInputs();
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
    /// Refused forms found in the core.
    core_findings: usize = 0,
    /// Planted files the check did not refuse for their rule.
    planted_missed: usize = 0,
    planted_count: usize = 0,
    core_files: usize = 0,
    /// The rules some planted file is planted for.
    planted_rules: std.EnumSet(Rule) = .empty,
};

/// The rule a planted file is planted for: its name up to the first `-` or `.`.
pub fn plantedRule(file_name: []const u8) ?Rule {
    const end = std.mem.indexOfAny(u8, file_name, "-.") orelse return null;
    return std.meta.stringToEnum(Rule, file_name[0..end]);
}

/// Checks every `.zig` file under `core_path`, in every folder, and that every file of
/// `planted_path` is refused for the rule its name gives.
pub fn run(gpa: std.mem.Allocator, io: std.Io, core_path: []const u8, planted_path: []const u8) !Report {
    var report: Report = .{};
    var findings: std.ArrayList(Finding) = .empty;
    defer findings.deinit(gpa);

    const cwd = std.Io.Dir.cwd();
    var core_dir = try cwd.openDir(io, core_path, .{ .iterate = true });
    defer core_dir.close(io);

    // The enum types of the core and of the protocol, so a comparison with one of their tags
    // is known as one wherever it is written.
    var enums: Names = .empty;
    defer freeNames(gpa, &enums);
    {
        const protocol = try core_dir.readFileAllocOptions(io, protocol_file, gpa, .limited(1 << 22), .of(u8), 0);
        defer gpa.free(protocol);
        try collectEnums(gpa, protocol, &enums);
        var walker = try core_dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            const source = try core_dir.readFileAllocOptions(io, entry.path, gpa, .limited(1 << 22), .of(u8), 0);
            defer gpa.free(source);
            try collectEnums(gpa, source, &enums);
        }
    }

    var walker = try core_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try core_dir.readFileAllocOptions(io, entry.path, gpa, .limited(1 << 22), .of(u8), 0);
        defer gpa.free(source);
        findings.clearRetainingCapacity();
        try checkSourceWith(gpa, entry.path, source, &enums, &findings);
        report.core_files += 1;
        for (findings.items) |f| {
            report.core_findings += 1;
            std.debug.print("{s}/{s}:{d}:{d}: refused: {s}\n", .{ core_path, entry.path, f.line, f.column, @tagName(f.rule) });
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
        report.planted_rules.insert(rule);
        const source = try planted_dir.readFileAllocOptions(io, entry.name, gpa, .limited(1 << 20), .of(u8), 0);
        defer gpa.free(source);
        findings.clearRetainingCapacity();
        // A planted file is checked as an ordinary file at the top of the core.
        try checkSource(gpa, "planted.zig", source, &findings);
        var caught = false;
        for (findings.items) |f| {
            if (f.rule == rule) caught = true;
        }
        if (!caught) {
            report.planted_missed += 1;
            std.debug.print("{s}/{s}: not refused for {s}\n", .{ planted_path, entry.name, @tagName(rule) });
        }
    }
    return report;
}

/// The rules with no planted file, but `parse_error`.
fn rulesWithoutPlant(report: *const Report) usize {
    var missing: usize = 0;
    for (std.enums.values(Rule)) |rule| {
        switch (rule) {
            .parse_error => {},
            else => if (!report.planted_rules.contains(rule)) {
                std.debug.print("no planted file for {s}\n", .{@tagName(rule)});
                missing += 1;
            },
        }
    }
    return missing;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: source-check <core dir> <planted dir>\n", .{});
        std.process.exit(2);
    }
    const report = try run(init.gpa, init.io, args[1], args[2]);
    const missing = rulesWithoutPlant(&report);
    std.debug.print("source check: {d} files of the core, {d} refused forms; {d} planted files, {d} missed; {d} rules without a planted file\n", .{
        report.core_files, report.core_findings, report.planted_count, report.planted_missed, missing,
    });
    if (report.core_files == 0 or report.core_findings != 0 or report.planted_missed != 0 or missing != 0) {
        std.process.exit(1);
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const paths = @import("paths");

fn findingsOf(path: []const u8, source: [:0]const u8) !std.ArrayList(Finding) {
    var findings: std.ArrayList(Finding) = .empty;
    try checkSource(testing.allocator, path, source, &findings);
    return findings;
}

test "the core passes, and every planted file is refused for its rule" {
    const report = try run(testing.allocator, testing.io, paths.core_dir, paths.planted_dir);
    try testing.expect(report.core_files > 0);
    try testing.expectEqual(@as(usize, 0), report.core_findings);
    try testing.expectEqual(@as(usize, 0), report.planted_missed);
    try testing.expectEqual(@as(usize, 0), rulesWithoutPlant(&report));
}

test "words in comments and strings are not code, and allowed forms pass" {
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
        \\fn g(x: error{A}!u8) error{B}!u8 {
        \\    return x catch |err| switch (err) {
        \\        error.A => error.B,
        \\    };
        \\}
        \\fn h(a: E, b: E, r: *const Row) bool {
        \\    return a == b and r.id == r.other;
        \\}
        \\fn k(in: *const Input) void {
        \\    const copy = in.*;
        \\    _ = copy;
        \\    std.debug.assert(true);
        \\}
        \\test "tests are not read" {
        \\    _ = 1 +% 1;
        \\    const x: u8 = @intCast(@as(u16, 1));
        \\    _ = x;
        \\}
        \\
    );
    defer findings.deinit(testing.allocator);
    for (findings.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

test "a comparison with a constant is not a tag comparison" {
    var findings = try findingsOf("core.zig",
        \\const Limits = struct {
        \\    pub const max = 64;
        \\};
        \\const State = enum { running, paused };
        \\fn full(n: usize, limits: Limits) bool {
        \\    _ = limits;
        \\    return n == Limits.max and n != std.math.maxInt(u8);
        \\}
        \\const std = @import("std");
        \\
    );
    defer findings.deinit(testing.allocator);
    for (findings.items) |f| std.debug.print("unexpected: {s} at {d}\n", .{ @tagName(f.rule), f.line });
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

test "the exempt files are exempt by their path under the core, and only for what they do" {
    const source =
        \\fn f(x: u16) u8 {
        \\    return @intCast(x +% 1);
        \\}
        \\
    ;
    var in_checked = try findingsOf("checked.zig", source);
    defer in_checked.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), in_checked.items.len);
    var nested = try findingsOf("sub/checked.zig", source);
    defer nested.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), nested.items.len);

    const builds =
        \\fn f() Input {
        \\    return .{ .seal = .validated, .body = undefined };
        \\}
        \\
    ;
    var in_input = try findingsOf("input.zig", builds);
    defer in_input.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), in_input.items.len);
    var outside = try findingsOf("sub/input.zig", builds);
    defer outside.deinit(testing.allocator);
    try testing.expectEqual(Rule.input_built_outside, outside.items[0].rule);
}

test "imports stay in the core, but for the protocol" {
    const gpa = testing.allocator;
    try testing.expect(try allowedImport(gpa, "core.zig", "ids.zig"));
    try testing.expect(try allowedImport(gpa, "core.zig", "../protocol/api.zig"));
    try testing.expect(try allowedImport(gpa, "sub/x.zig", "../ids.zig"));
    try testing.expect(try allowedImport(gpa, "sub/x.zig", "../../protocol/api.zig"));
    try testing.expect(try allowedImport(gpa, "core.zig", "sub/x.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "../loop/net.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "../protocol/../loop/net.zig"));
    try testing.expect(!try allowedImport(gpa, "sub/x.zig", "../../loop/net.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "/etc/x.zig"));
    try testing.expect(!try allowedImport(gpa, "core.zig", "../../engine.zig"));
}
