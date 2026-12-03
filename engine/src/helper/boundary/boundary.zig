//! The helper's network boundary (`open-limited-or-closed`, `secrets-held-outside`,
//! `model-traffic-read`): what is done with each connection a computer opens.
//!
//! It ends the encrypted connection to each host Silo reads, reads HTTP/1.1 and WebSocket
//! strictly, swaps a secret's placeholder for its value in the secret's declared places, and
//! searches every byte a host sends back for the values that went to it, raw, decoded and in
//! the forms the readers of text undo, before any of it reaches the computer. A computer's
//! network setting and its attached secrets are one numbered policy (`policy.zig`): a request
//! is held to the policy in force when it is read, and a narrowing is acknowledged only once
//! every connection it no longer allows is cut and every detached value wiped.
//!
//! The format decoders of model calls are not here: `model.zig` is how the boundary reaches
//! them (`src/helper/decoders/`).

pub const forms = @import("forms.zig");
pub const scan = @import("scan.zig");
pub const match = @import("match.zig");
pub const redact = @import("redact.zig");
pub const http1 = @import("http1.zig");
pub const swap = @import("swap.zig");
pub const ws = @import("ws.zig");
pub const decode = @import("decode.zig");
pub const stored = @import("stored.zig");
pub const guard = @import("guard.zig");
pub const mint = @import("mint.zig");
pub const clienthello = @import("clienthello.zig");
pub const record = @import("record.zig");
pub const config = @import("config.zig");
pub const quic = @import("quic.zig");
pub const zstd_blocks = @import("zstd_blocks.zig");
pub const net = @import("net.zig");
pub const tls = @import("tls.zig");
pub const escaped = @import("escaped.zig");
pub const unescape = @import("unescape.zig");
pub const model = @import("model.zig");
pub const policy = @import("policy.zig");
pub const relay = @import("relay.zig");
pub const egress = @import("egress.zig");
pub const dns = @import("dns.zig");

test {
    _ = forms;
    _ = scan;
    _ = match;
    _ = redact;
    _ = http1;
    _ = swap;
    _ = ws;
    _ = decode;
    _ = stored;
    _ = guard;
    _ = mint;
    _ = clienthello;
    _ = record;
    _ = config;
    _ = quic;
    _ = zstd_blocks;
    _ = net;
    _ = tls;
    _ = escaped;
    _ = unescape;
    _ = model;
    _ = policy;
    _ = relay;
    _ = egress;
    _ = dns;
    _ = @import("fuzz_test.zig");
    _ = @import("test/track5_ported_test.zig");
    _ = @import("test/wave3d_test.zig");
    _ = @import("test/wave5f_test.zig");
    _ = @import("test/relay_fuzz.zig");
    _ = @import("test/guard_fuzz.zig");
    _ = @import("test/hex_and_braces_test.zig");
}
