//! The guest's `BROWSER` command (`sign-in-from-a-computer`).
//!
//! A program that signs in runs `$BROWSER <link>`, as `xdg-open` does. This command, named by
//! `BROWSER` in the computer's environment, takes the link as its one argument, checks it, and
//! writes it as one frame to the descriptor that leads to the helper on the Mac. The Mac reads the
//! link again before anything is opened: what is checked here saves a round trip and gives the
//! program an exit code, and nothing depends on it.
//!
//! A frame is the four bytes `SILK`, the link's length in two bytes, most significant first, and
//! the link. A link is at most `url.link_len_max` bytes and is `https` to a public host.

const std = @import("std");
const url = @import("url.zig");
const c = std.c;

pub const magic = "SILK";
pub const header_len = magic.len + 2;
pub const frame_max = header_len + url.link_len_max;

pub const EncodeError = url.Error || error{BufferTooSmall};

pub const DecodeError = url.Error || error{
    BadMagic,
    /// The bytes end before the frame does: read more.
    Incomplete,
};

/// Writes the frame of `link` into `dst`; the frame is a prefix of `dst`.
pub fn encode(dst: []u8, link: []const u8) EncodeError![]u8 {
    _ = try url.checkOuter(link);
    if (dst.len < header_len + link.len) return error.BufferTooSmall;
    @memcpy(dst[0..magic.len], magic);
    std.mem.writeInt(u16, dst[magic.len..][0..2], @intCast(link.len), .big);
    @memcpy(dst[header_len..][0..link.len], link);
    return dst[0 .. header_len + link.len];
}

pub const Decoded = struct {
    /// A slice of the bytes given.
    link: []const u8,
    /// How many bytes the frame took.
    used: usize,
};

/// Reads the first frame of `src`, and checks its link as the Mac must before it opens it.
pub fn decode(src: []const u8) DecodeError!Decoded {
    const available = @min(src.len, magic.len);
    if (!std.mem.eql(u8, src[0..available], magic[0..available])) return error.BadMagic;
    if (src.len < header_len) return error.Incomplete;
    const len = std.mem.readInt(u16, src[magic.len..][0..2], .big);
    if (len > url.link_len_max) return error.TooLong;
    if (src.len < header_len + len) return error.Incomplete;
    const link = src[header_len..][0..len];
    _ = try url.checkOuter(link);
    return .{ .link = link, .used = header_len + len };
}

pub const Outcome = enum {
    sent,
    /// Not exactly one argument.
    usage,
    /// The link is not one the Mac would open.
    refused,
    /// The descriptor could not take the frame.
    send_failed,
};

/// The exit code of the command for each outcome.
pub fn exitCode(outcome: Outcome) u8 {
    return switch (outcome) {
        .sent => 0,
        .usage => 2,
        .refused => 3,
        .send_failed => 4,
    };
}

/// What the command does with the arguments it was given, after its own name.
pub fn run(args: []const []const u8, out_fd: c.fd_t) Outcome {
    if (args.len != 1) return .usage;
    var buf: [frame_max]u8 = undefined;
    const frame = encode(&buf, args[0]) catch |err| switch (err) {
        error.BufferTooSmall => return .send_failed,
        else => return .refused,
    };
    // A write to a descriptor whose other end has gone raises SIGPIPE, which ends the command
    // with no exit code of ours. It is ignored while the frame is written, and put back after.
    var ignore = std.mem.zeroes(c.Sigaction);
    ignore.handler = .{ .handler = c.SIG.IGN };
    var previous = std.mem.zeroes(c.Sigaction);
    if (c.sigaction(c.SIG.PIPE, &ignore, &previous) != 0) return .send_failed;
    defer _ = c.sigaction(c.SIG.PIPE, &previous, null);
    var done: usize = 0;
    while (done < frame.len) {
        const rc = c.write(out_fd, frame[done..].ptr, frame.len - done);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return .send_failed,
        };
        if (rc == 0) return .send_failed;
        done += @intCast(rc);
    }
    return .sent;
}

test {
    _ = @import("browser_test.zig");
}
