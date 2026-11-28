//! Planted: an input built by an anonymous literal outside `input.zig`.

const input = @import("input.zig");

pub fn forge(body: input.Body) input.Input {
    return .{ .seal = .validated, .body = body };
}
