//! Who runs each tool a model call names (`tools-the-provider-runs`).
//!
//! Some tools run at the model provider, not in the computer: a web search, a page fetched by
//! URL, code run in the provider's container, a remote MCP server the provider connects to
//! itself. They reach the internet from the provider, past the computer's boundary. A limited or
//! closed computer's request that turns on one is refused before it is sent; that is the
//! boundary's to do, and this file gives it what it needs: each tool's `Runner`, read from the
//! request itself.
//!
//! A tool the program runs is defined in the request by its name and the shape of its input
//! (Anthropic's custom tools, OpenAI's `function`, Google's `functionDeclarations`), or is one of
//! the provider's tools whose every action comes back to the program to perform in the computer
//! (a shell, a text editor, a computer driven by clicks and keys, a patch to apply): what that
//! tool does crosses the boundary as the program's own traffic. A tool the provider runs has a
//! kind of its own. Each format's lists below name the kinds Silo knows; a kind on neither list
//! is `unknown`, and is refused as the provider's would be until Silo knows it. A kind written
//! twice in one tool, written as anything but a string, or too long to keep is `unknown` too:
//! two readers could take different ones.
//!
//! The lists for the program are exact, so a kind that only looks like one of them is not taken
//! for it. The lists for the provider match a prefix: a new version of a kind the provider runs
//! is still the provider's.

const std = @import("std");
const json = @import("json.zig");
const facts = @import("facts.zig");

pub const Runner = enum {
    /// The program runs it, in the computer.
    program,
    /// The provider runs it, past the computer's boundary.
    provider,
    /// A kind Silo does not know, or one written so that two readers could read it differently.
    unknown,
};

/// How many tools of each runner a request turns on.
pub const Count = struct {
    program: u32 = 0,
    provider: u32 = 0,
    unknown: u32 = 0,

    pub fn add(c: *Count, r: Runner) void {
        switch (r) {
            .program => c.program +|= 1,
            .provider => c.provider +|= 1,
            .unknown => c.unknown +|= 1,
        }
    }

    /// Whether the request turns on a tool that may run past the computer's boundary: one the
    /// provider runs, or one of a kind Silo does not know. A limited or closed computer refuses
    /// such a request before it is sent.
    pub fn pastBoundary(c: Count) bool {
        return c.provider > 0 or c.unknown > 0;
    }

    pub fn total(c: Count) u64 {
        return @as(u64, c.program) + c.provider + c.unknown;
    }
};

/// A tool's kind as the request writes it.
pub const Kind = union(enum) {
    /// No kind is written.
    absent,
    /// One kind, written as a string and kept whole.
    written: []const u8,
    /// Written twice, written as something else than a string, or too long to keep.
    unclear,
};

/// The tool being read in a request: its kind and its name, from the pieces the decoder hands.
pub const Tool = struct {
    kind: facts.Text(64) = .{},
    name: facts.Text(128) = .{},
    /// How many values the kind was given in this tool, strings or not.
    kinds: u8 = 0,
    kind_not_string: bool = false,

    pub fn reset(t: *Tool) void {
        t.* = .{};
    }

    /// A piece of the kind's string.
    pub fn kindPiece(t: *Tool, piece: json.Piece) void {
        // Two values of the kind are never joined into one: the second makes it unclear.
        if (t.kinds == 0) t.kind.add(piece.bytes);
        if (piece.last) t.kinds +|= 1;
    }

    /// The kind was given a value that is not a string.
    pub fn kindOther(t: *Tool) void {
        t.kinds +|= 1;
        t.kind_not_string = true;
    }

    pub fn namePiece(t: *Tool, piece: json.Piece) void {
        t.name.add(piece.bytes);
    }

    pub fn written(t: *const Tool) Kind {
        if (t.kinds == 0) return .absent;
        if (t.kinds > 1 or t.kind_not_string or t.kind.cut) return .unclear;
        return .{ .written = t.kind.slice() };
    }
};

fn isOneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, word, w)) return true;
    }
    return false;
}

fn startsOneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |w| {
        if (std.mem.startsWith(u8, word, w)) return true;
    }
    return false;
}

/// Whether `word` is `prefix` and a version of digits, such as `bash_20250124`.
fn versioned(word: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, word, prefix) or word.len == prefix.len) return false;
    for (word[prefix.len..]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

// Anthropic's Messages.

/// The tools Anthropic defines whose actions the program performs, each by its kind and a
/// version: `bash_20250124`, `text_editor_20250728`, `computer_20250124`, `memory_20250818`.
const anthropic_program_versioned = [_][]const u8{ "bash_", "text_editor_", "computer_", "memory_" };
/// The kinds of tool Anthropic runs: its web search and fetch, its code execution, the MCP
/// servers it connects to, and its search of the tools themselves.
const anthropic_provider = [_][]const u8{ "web_search_", "web_fetch_", "code_execution_", "mcp_toolset", "tool_search_tool_" };

/// A tool of an Anthropic request, by its `type`. A tool with no `type`, or `custom`, is one the
/// program defines.
pub fn anthropicTool(kind: Kind) Runner {
    const word = switch (kind) {
        .absent => return .program,
        .unclear => return .unknown,
        .written => |w| w,
    };
    if (std.mem.eql(u8, word, "custom")) return .program;
    for (anthropic_program_versioned) |prefix| {
        if (versioned(word, prefix)) return .program;
    }
    if (startsOneOf(word, &anthropic_provider)) return .provider;
    return .unknown;
}

/// A call in an Anthropic reply, by its block's `type`.
pub fn anthropicCall(kind: []const u8) Runner {
    if (std.mem.eql(u8, kind, "tool_use")) return .program;
    if (isOneOf(kind, &.{ "server_tool_use", "mcp_tool_use" })) return .provider;
    return .unknown;
}

// OpenAI's Responses.

/// The tools OpenAI defines whose actions the program performs.
const responses_program = [_][]const u8{ "function", "custom", "local_shell", "shell", "apply_patch", "computer_use_preview" };
const responses_provider = [_][]const u8{ "web_search", "file_search", "mcp", "code_interpreter", "image_generation" };

/// A tool of a Responses request, by its `type`. Every tool of this format has one.
pub fn responsesTool(kind: Kind) Runner {
    const word = switch (kind) {
        .absent, .unclear => return .unknown,
        .written => |w| w,
    };
    if (isOneOf(word, &responses_program)) return .program;
    if (startsOneOf(word, &responses_provider)) return .provider;
    return .unknown;
}

const responses_program_calls = [_][]const u8{ "function_call", "custom_tool_call", "local_shell_call", "shell_call", "apply_patch_call", "computer_call" };
const responses_provider_calls = [_][]const u8{ "web_search_call", "file_search_call", "mcp_call", "code_interpreter_call", "image_generation_call" };

/// A call in a Responses reply, by its item's `type`.
pub fn responsesCall(kind: []const u8) Runner {
    if (isOneOf(kind, &responses_program_calls)) return .program;
    if (isOneOf(kind, &responses_provider_calls)) return .provider;
    return .unknown;
}

// OpenAI's Chat Completions.

/// A tool of a Chat Completions request, by its `type`. Every tool of this format has one.
pub fn chatTool(kind: Kind) Runner {
    const word = switch (kind) {
        .absent, .unclear => return .unknown,
        .written => |w| w,
    };
    if (isOneOf(word, &.{ "function", "custom" })) return .program;
    return .unknown;
}

// Google's generateContent.

/// The keys of a tool of Google's format whose actions the program performs, as Google writes
/// them and in the snake case its readers take too.
const gemini_program = [_][]const u8{ "functionDeclarations", "function_declarations", "computerUse", "computer_use" };
const gemini_provider = [_][]const u8{
    "googleSearch",          "google_search",
    "googleSearchRetrieval", "google_search_retrieval",
    "codeExecution",         "code_execution",
    "urlContext",            "url_context",
    "fileSearch",            "file_search",
    "googleMaps",            "google_maps",
    "enterpriseWebSearch",   "enterprise_web_search",
    "mcpServers",            "mcp_servers",
    "retrieval",
};

/// A tool of a Google request: each key of an element of `tools` turns on one kind.
pub fn geminiTool(kind: Kind) Runner {
    const word = switch (kind) {
        .absent, .unclear => return .unknown,
        .written => |w| w,
    };
    if (isOneOf(word, &gemini_program)) return .program;
    if (isOneOf(word, &gemini_provider)) return .provider;
    return .unknown;
}

const testing = std.testing;

test "each format's kinds, and a kind that only looks like the program's" {
    const Case = struct { Runner, Runner };
    const cases = [_]Case{
        .{ anthropicTool(.absent), .program },
        .{ anthropicTool(.{ .written = "custom" }), .program },
        .{ anthropicTool(.{ .written = "bash_20250124" }), .program },
        .{ anthropicTool(.{ .written = "computer_20251124" }), .program },
        .{ anthropicTool(.{ .written = "bash_20250124x" }), .unknown },
        .{ anthropicTool(.{ .written = "bash_" }), .unknown },
        .{ anthropicTool(.{ .written = "web_search_20250305" }), .provider },
        .{ anthropicTool(.{ .written = "web_fetch_20250910" }), .provider },
        .{ anthropicTool(.{ .written = "code_execution_20250825" }), .provider },
        .{ anthropicTool(.{ .written = "mcp_toolset" }), .provider },
        .{ anthropicTool(.{ .written = "a_new_kind_20270101" }), .unknown },
        .{ anthropicTool(.unclear), .unknown },
        .{ anthropicCall("tool_use"), .program },
        .{ anthropicCall("server_tool_use"), .provider },
        .{ anthropicCall("mcp_tool_use"), .provider },
        .{ anthropicCall("new_tool_use"), .unknown },
        .{ responsesTool(.{ .written = "function" }), .program },
        .{ responsesTool(.{ .written = "web_search_preview_2025_03_11" }), .provider },
        .{ responsesTool(.{ .written = "mcp" }), .provider },
        .{ responsesTool(.absent), .unknown },
        .{ responsesTool(.{ .written = "functions" }), .unknown },
        .{ responsesCall("function_call"), .program },
        .{ responsesCall("web_search_call"), .provider },
        .{ responsesCall("new_call"), .unknown },
        .{ chatTool(.{ .written = "function" }), .program },
        .{ chatTool(.{ .written = "web_search" }), .unknown },
        .{ chatTool(.absent), .unknown },
        .{ geminiTool(.{ .written = "functionDeclarations" }), .program },
        .{ geminiTool(.{ .written = "google_search" }), .provider },
        .{ geminiTool(.{ .written = "urlContext" }), .provider },
        .{ geminiTool(.{ .written = "somethingNew" }), .unknown },
    };
    for (cases, 0..) |case, i| {
        errdefer std.log.err("case {d}", .{i});
        try testing.expectEqual(case[1], case[0]);
    }
}

test "a kind written twice or as another value is unclear, and two values are never joined" {
    var t: Tool = .{};
    t.kindPiece(.{ .bytes = "cus", .last = false });
    t.kindPiece(.{ .bytes = "tom", .last = true });
    try testing.expectEqual(Runner.program, anthropicTool(t.written()));
    t.kindPiece(.{ .bytes = "web_search_20250305", .last = true });
    try testing.expectEqual(Runner.unknown, anthropicTool(t.written()));
    try testing.expectEqualStrings("custom", t.kind.slice());
    t.reset();
    t.kindOther();
    try testing.expectEqual(Runner.unknown, anthropicTool(t.written()));
    t.reset();
    const long: [80]u8 = @splat('a');
    t.kindPiece(.{ .bytes = &long, .last = true });
    try testing.expectEqual(Runner.unknown, responsesTool(t.written()));
}
