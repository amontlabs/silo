//! The TLS glue as Zig sees it: `c/tlsglue.c`, which compiles against OpenSSL 3 and 4, BoringSSL
//! and LibreSSL. The boundary uses nothing of a TLS library but these calls.

const std = @import("std");

pub const Ctx = opaque {};
pub const Conn = opaque {};

pub const Fail = extern struct {
    ssl_error: c_int,
    alert_received: c_int,
    alert_sent: c_int,
    verify: c_long,
    cert_sent: c_int,
    hello_seen: c_int,
    eof: c_int,
    detail: [200]u8,

    pub fn text(f: *const Fail) []const u8 {
        return std.mem.sliceTo(&f.detail, 0);
    }
};

pub const done = 1;
pub const want_read = 0;
pub const want_write = -1;
pub const failed = -2;

pub const io_end = 0;
pub const io_want_read = -1;
pub const io_want_write = -2;
pub const io_failed = -3;

pub extern fn stls_library() [*:0]const u8;
pub extern fn stls_settings() [*:0]const u8;
pub extern fn stls_ctx_new(server: c_int, roots_pem: ?[*:0]const u8, min_tls13: c_int, err: [*]u8, err_len: usize) ?*Ctx;
pub extern fn stls_ctx_free(ctx: ?*Ctx) void;
pub extern fn stls_server_new(ctx: *Ctx, fd: c_int, leaf: [*]const u8, leaf_len: usize, chain: [*]const u8, chain_len: usize, key: [*]const u8, key_len: usize, alpn: ?[*:0]const u8) ?*Conn;
pub extern fn stls_client_new(ctx: *Ctx, fd: c_int, host: [*:0]const u8, alpn_wire: [*]const u8, alpn_wire_len: usize) ?*Conn;
pub extern fn stls_handshake(c: *Conn) c_int;
pub extern fn stls_read(c: *Conn, buf: [*]u8, len: c_int) c_int;
pub extern fn stls_write(c: *Conn, buf: [*]const u8, len: c_int) c_int;
pub extern fn stls_pending(c: *Conn) c_int;
pub extern fn stls_shutdown(c: *Conn) void;
pub extern fn stls_free(c: ?*Conn) void;
pub extern fn stls_failure(c: *Conn, out: *Fail) void;
pub extern fn stls_version(c: *Conn) [*:0]const u8;
pub extern fn stls_cipher(c: *Conn) [*:0]const u8;
pub extern fn stls_alpn(c: *Conn, protocol: *?[*]const u8) usize;
pub extern fn stls_server_name(c: *Conn) ?[*:0]const u8;
pub extern fn stls_verify_text(verify: c_long) [*:0]const u8;

/// The name of a TLS alert, as RFC 8446 gives it.
pub fn alertName(description: c_int) []const u8 {
    return switch (description) {
        0 => "close_notify",
        10 => "unexpected_message",
        20 => "bad_record_mac",
        22 => "record_overflow",
        40 => "handshake_failure",
        42 => "bad_certificate",
        43 => "unsupported_certificate",
        44 => "certificate_revoked",
        45 => "certificate_expired",
        46 => "certificate_unknown",
        47 => "illegal_parameter",
        48 => "unknown_ca",
        49 => "access_denied",
        50 => "decode_error",
        51 => "decrypt_error",
        70 => "protocol_version",
        71 => "insufficient_security",
        80 => "internal_error",
        86 => "inappropriate_fallback",
        90 => "user_canceled",
        109 => "missing_extension",
        110 => "unsupported_extension",
        112 => "unrecognized_name",
        113 => "bad_certificate_status_response",
        115 => "unknown_psk_identity",
        116 => "certificate_required",
        120 => "no_application_protocol",
        121 => "ech_required",
        else => "other",
    };
}

/// Why the handshake with the program failed, from what was seen of it. Each is one fact.
pub fn whyComputerSide(f: *const Fail) []const u8 {
    if (f.alert_received >= 0) {
        return switch (f.alert_received) {
            // The program read Silo's certificate and said no.
            42, 43, 44, 45, 46, 48 => "certificate-refused",
            70, 71, 40 => "no-common-tls",
            121 => "encrypted-name-required",
            120 => "no-common-protocol",
            else => "program-alert",
        };
    }
    // A program that hangs up says nothing in TLS. The library may answer the cut with an alert
    // of its own, which is then no reason: the hang-up is.
    if (f.eof != 0) return if (f.cert_sent != 0) "closed-after-certificate" else "closed-before-certificate";
    if (f.alert_sent >= 0) {
        return switch (f.alert_sent) {
            70, 40, 71 => "no-common-tls",
            120 => "no-common-protocol",
            else => "boundary-alert",
        };
    }
    return "handshake-failed";
}

/// Why the handshake with the host failed.
pub fn whyHostSide(f: *const Fail) []const u8 {
    if (f.verify != 0) {
        return switch (f.verify) {
            // X509_V_ERR_HOSTNAME_MISMATCH
            62 => "certificate-for-another-name",
            // X509_V_ERR_CERT_HAS_EXPIRED, X509_V_ERR_CERT_NOT_YET_VALID
            10, 9 => "certificate-out-of-date",
            // No issuer in the roots, or one that signed itself.
            18, 19, 20, 21, 2 => "certificate-from-an-unknown-authority",
            else => "certificate-refused",
        };
    }
    if (f.alert_received >= 0) {
        return switch (f.alert_received) {
            70, 40, 71 => "no-common-tls",
            112 => "host-does-not-know-the-name",
            120 => "no-common-protocol",
            else => "host-alert",
        };
    }
    if (f.alert_sent >= 0 and (f.alert_sent == 70 or f.alert_sent == 40)) return "no-common-tls";
    if (f.eof != 0) return "host-closed";
    return "handshake-failed";
}
