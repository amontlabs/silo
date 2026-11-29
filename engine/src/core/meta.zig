//! What the core asks of a type when it walks a value field by field: whether it is a bounded
//! list or a bounded text of the protocol.

const api = @import("../protocol/api.zig");

/// Whether `T` is an `api.List`.
pub fn isList(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "Item") and @hasDecl(T, "capacity"),
        .void, .bool, .int, .@"enum", .@"union", .optional, .array => false,
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => false,
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => false,
        .enum_literal, .spirv => false,
    };
}

/// Whether `T` is an `api.Text`.
pub fn isText(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "text_kind"),
        .void, .bool, .int, .@"enum", .@"union", .optional, .array => false,
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => false,
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => false,
        .enum_literal, .spirv => false,
    };
}

/// Makes the list `to` equal `from`, copying only the items in use.
pub fn copyList(to: anytype, from: anytype) void {
    to.len = from.len;
    @memcpy(to.items[0..from.len], from.items[0..from.len]);
}

/// Makes the row `to` equal `from`. A list inside the row is copied only up to its length, so
/// a row with a long list of hosts costs what it holds.
pub fn copyRow(comptime Row: type, to: *Row, from: *const Row) void {
    inline for (@typeInfo(Row).@"struct".field_names, @typeInfo(Row).@"struct".field_types) |name, F| {
        if (comptime isList(F)) {
            copyList(&@field(to, name), &@field(from, name));
        } else {
            @field(to, name) = @field(from, name);
        }
    }
}

test "a row is copied whole, its lists up to their length" {
    const std = @import("std");
    var from: api.SecretRow = .{ .id = @fromBackingInt(3), .name = try api.SecretName.init("s"), .hosts = .{} };
    try from.hosts.append(try api.Host.init("pypi.org"));
    var to: api.SecretRow = undefined;
    copyRow(api.SecretRow, &to, &from);
    try std.testing.expectEqual(from.id, to.id);
    try std.testing.expectEqualStrings("s", to.name.slice());
    try std.testing.expectEqual(@as(u16, 1), to.hosts.len);
    try std.testing.expectEqualStrings("pypi.org", to.hosts.items[0].slice());
}
