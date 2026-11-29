//! The engine's code: the protocol and the core. The root of the `engine` module.

pub const api = @import("protocol/api.zig");
pub const core = @import("core/core.zig");
/// What holds of every state between two inputs, and of every state a client shows.
pub const invariants = core.invariants;

/// Whether `T` holds a `Needle` anywhere in its fields.
fn holds(comptime T: type, comptime Needle: type) bool {
    @setEvalBranchQuota(1_000_000);
    if (T == Needle) return true;
    return switch (@typeInfo(T)) {
        .@"struct" => |s| for (s.field_types) |F| {
            if (holds(F, Needle)) break true;
        } else false,
        .@"union" => |u| for (u.field_types) |F| {
            if (holds(F, Needle)) break true;
        } else false,
        .optional => |o| holds(o.child, Needle),
        .array => |a| holds(a.child, Needle),
        .void, .bool, .int, .@"enum" => false,
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => true,
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => true,
        .enum_literal, .spirv => true,
    };
}

comptime {
    // A secret's value never enters the core: no input, state, event or effect can hold one
    // (`mvp-api`). Pointers are refused too, so nothing can point at one. The source check
    // refuses the core's code naming the types that carry one.
    for ([_]type{ core.Input, core.input.Body, core.State, api.Event, core.Effect, api.Reply, api.SealedRequest, api.Read, core.projection.Projection }) |T| {
        if (holds(T, api.SecretValue)) @compileError("a secret's value could enter the core through " ++ @typeName(T));
        if (holds(T, api.SecretAdd)) @compileError("a secret's value could enter the core through " ++ @typeName(T));
    }
}

test {
    _ = api;
    _ = core;
    _ = @import("core_test.zig");
}
