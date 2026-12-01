//! Every module of the study, so that one build runs every test.

pub const forms = @import("forms.zig");
pub const scan = @import("scan.zig");
pub const match = @import("match.zig");
pub const redact = @import("redact.zig");
pub const http1 = @import("http1.zig");
pub const swap = @import("swap.zig");
pub const json = @import("json.zig");
pub const walk = @import("walk.zig");
pub const facts = @import("facts.zig");
pub const anthropic = @import("anthropic.zig");
pub const responses = @import("responses.zig");
pub const chat = @import("chat.zig");
pub const gemini = @import("gemini.zig");
pub const sse = @import("sse.zig");
pub const ws = @import("ws.zig");
pub const decode = @import("decode.zig");
pub const stored = @import("stored.zig");
pub const guard = @import("guard.zig");
pub const call = @import("call.zig");
pub const mint = @import("mint.zig");
pub const clienthello = @import("clienthello.zig");
pub const record = @import("record.zig");
pub const config = @import("config.zig");
pub const quic = @import("quic.zig");

test {
    _ = forms;
    _ = scan;
    _ = match;
    _ = redact;
    _ = http1;
    _ = swap;
    _ = json;
    _ = walk;
    _ = facts;
    _ = anthropic;
    _ = responses;
    _ = chat;
    _ = gemini;
    _ = sse;
    _ = ws;
    _ = decode;
    _ = stored;
    _ = guard;
    _ = call;
    _ = mint;
    _ = clienthello;
    _ = record;
    _ = config;
    _ = quic;
}
