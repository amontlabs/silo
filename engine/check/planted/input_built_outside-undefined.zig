//! Planted: an input built from `undefined` outside `input.zig`.

const input = @import("input.zig");

pub fn forge(body: input.Body) input.Input {
    var in: input.Input = undefined;
    in.body = body;
    return in;
}
