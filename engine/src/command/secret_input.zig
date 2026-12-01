//! A secret's value, read for `silo secrets add` (`secret-entry`, `secret-never-written-down`).
//! You type it at a prompt with the terminal's echo off, or it is read to its end from standard
//! input or another file descriptor; never from an argument, which `ps` and the shell's history
//! show. The bytes go into one buffer the caller holds and wipes, read with `read` and never
//! through memory that grows and leaves copies behind. One newline at the end is not part of
//! the value: the one that ends a typed line, or the one `echo` adds.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const api = engine.api;
const sys = io.sys;
const c = std.c;

/// The most bytes a value holds.
pub const max = api.SecretValue.capacity;

/// What a value is read into: a value, its newline, and one byte more to tell a value too long.
pub const Buffer = [max + 3]u8;

pub const Error = error{
    /// Nothing, or only a newline, was read.
    Empty,
    /// More bytes than a value holds.
    TooLong,
    /// More than one line was typed or pasted at the prompt, where a value is one line.
    MoreThanOneLine,
    /// The prompt needs a terminal, and standard input is none.
    NotATerminal,
    /// The descriptor could not be read, or its terminal could not be set.
    ReadFailed,
};

/// Where a value comes from.
pub const Source = union(enum) {
    /// A prompt on standard input, which must be a terminal.
    prompt: sys.Fd,
    /// A descriptor, read to its end; a terminal is read as at the prompt.
    fd: sys.Fd,
};

/// The terminal settings a signal puts back while a prompt reads. Written only while
/// `restore_fd` is -1, so a handler never reads them half written.
var restore_settings: c.termios = undefined;
/// The terminal a prompt changed, or -1 when none: stored after `restore_settings`, with release,
/// and read by a handler with acquire, so a handler that sees it sees the settings whole.
var restore_fd: std.atomic.Value(sys.Fd) = .init(-1);

/// Puts the terminal back as it was, if a prompt changed it, and throws away what was typed and
/// not read: for a signal handler, which then ends the process, so that nothing typed reaches
/// the program that reads the terminal next. Safe in a handler: it reads an atomic and calls only
/// `tcsetattr`.
pub fn restoreEcho() void {
    const fd = restore_fd.load(.acquire);
    if (fd >= 0) _ = c.tcsetattr(fd, .FLUSH, &restore_settings);
}

/// Whether `fd` is a terminal, where a value can be typed.
pub fn isTerminal(fd: sys.Fd) bool {
    return c.isatty(fd) == 1;
}

/// Reads a value from `source` into `buf`, and returns it, without its last newline. `prompt`
/// is where the question is asked when a terminal is read. The caller wipes `buf` whatever
/// this returns.
pub fn read(buf: *Buffer, source: Source, prompt: *std.Io.Writer, name: []const u8) (Error || error{WriteFailed})![]u8 {
    const fd = switch (source) {
        .prompt => |fd| blk: {
            if (!isTerminal(fd)) return error.NotATerminal;
            break :blk fd;
        },
        .fd => |fd| fd,
    };
    const got = if (isTerminal(fd)) try readTyped(buf, fd, prompt, name) else try readToEnd(buf, fd);
    return trimmed(buf[0..got]);
}

/// The value without the one newline that ends it, `\n` or `\r\n`; refused when nothing is
/// left, or when more than a value holds is left.
fn trimmed(bytes: []u8) Error![]u8 {
    var v = bytes;
    if (std.mem.endsWith(u8, v, "\r\n")) v = v[0 .. v.len - 2] else if (std.mem.endsWith(u8, v, "\n")) v = v[0 .. v.len - 1];
    if (v.len == 0) return error.Empty;
    if (v.len > max) return error.TooLong;
    return v;
}

/// Reads `fd` to its end into `buf`. More bytes than `buf` holds is a value too long.
fn readToEnd(buf: *Buffer, fd: sys.Fd) Error!usize {
    const got = try readSome(fd, buf, .full);
    if (got < buf.len) return got;
    // The buffer is full: one byte more says whether the value is too long.
    var one: [1]u8 = undefined;
    defer std.crypto.secureZero(u8, &one);
    if (try readSome(fd, &one, .once) == 0) return got;
    return error.TooLong;
}

/// Reads into `into`, once or until it is full or the file ends.
fn readSome(fd: sys.Fd, into: []u8, how: enum { once, full }) Error!usize {
    const got = switch (how) {
        .once => sys.readSome(fd, into),
        .full => sys.readFull(fd, into),
    };
    return got catch |err| switch (err) {
        error.ReadFailed => error.ReadFailed,
    };
}

/// How long the prompt waits, after Enter, for more of a paste: a value is one line.
const paste_wait_ms = 50;

/// Asks for the value on the terminal `fd` with its echo off, and reads one line, a key at a time:
/// what you type is never shown, and a value of up to `max` bytes is taken whole, past the line
/// a terminal edits itself. Backspace takes back a character, Ctrl-U the whole line, and Enter or
/// Ctrl-D ends it. The echo is off before the question is asked, and the terminal is put back,
/// with what was typed and not read thrown away, however the read ends.
fn readTyped(buf: *Buffer, fd: sys.Fd, prompt: *std.Io.Writer, name: []const u8) (Error || error{WriteFailed})!usize {
    var settings: c.termios = undefined;
    if (c.tcgetattr(fd, &settings) != 0) return error.ReadFailed;
    var quiet = settings;
    quiet.lflag.ECHO = false;
    quiet.lflag.ECHONL = false;
    quiet.lflag.ICANON = false;
    quiet.cc[@backingInt(c.V.MIN)] = 1;
    quiet.cc[@backingInt(c.V.TIME)] = 0;
    // A signal from here on puts the terminal back: armed before the echo goes off, and disarmed
    // only once the terminal is back.
    restore_settings = settings;
    restore_fd.store(fd, .release);
    defer {
        _ = c.tcsetattr(fd, .FLUSH, &settings);
        restore_fd.store(-1, .release);
    }
    if (c.tcsetattr(fd, .FLUSH, &quiet) != 0) return error.ReadFailed;
    // The name is escaped, as any text the command prints: the terminal is never sent a command.
    try prompt.writeAll("Value of the secret ");
    try io.printable.writeEscaped(prompt, name);
    try prompt.writeAll(" (what you type is not shown): ");
    try prompt.flush();

    var got: usize = 0;
    var too_long = false;
    var more_lines = false;
    var chunk: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &chunk);
    read: while (true) {
        const n = try readSome(fd, &chunk, .once);
        if (n == 0) break;
        for (chunk[0..n], 0..) |b, i| {
            switch (b) {
                // Enter, as the terminal sends it, and Ctrl-D: the line ends. A byte after it is
                // another line.
                '\r', '\n', 0x04 => {
                    if (i + 1 < n) more_lines = true;
                    break :read;
                },
                // Backspace takes back the last character, every byte of it.
                0x7f, 0x08 => while (got > 0) {
                    got -= 1;
                    if (buf[got] & 0xc0 != 0x80) break;
                },
                // Ctrl-U takes back the whole line.
                0x15 => got = 0,
                0...0x03, 0x05...0x07, 0x09, 0x0b, 0x0c, 0x0e...0x14, 0x16...0x7e, 0x80...0xff => {
                    if (got == buf.len) {
                        too_long = true;
                        continue;
                    }
                    buf[got] = b;
                    got += 1;
                },
            }
        }
    }
    // A paste of several lines sends the next ones at once: they are not taken for this value,
    // and are thrown away with the rest when the terminal is put back.
    if (!more_lines) more_lines = io.socket.pollReadable(fd, paste_wait_ms) catch |err| switch (err) {
        error.PollFailed => false,
        // `paste_wait_ms` is a time a wait has: never refused.
        error.InvalidTimeout => false,
    };
    // The newline you typed was not shown either.
    try prompt.writeAll("\n");
    try prompt.flush();
    if (more_lines) return error.MoreThanOneLine;
    if (too_long) return error.TooLong;
    return got;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn pipeWith(bytes: []const u8) ![2]sys.Fd {
    var fds: [2]sys.Fd = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    try sys.writeAll(fds[1], bytes);
    sys.close(fds[1]);
    return fds;
}

test "a value read to its end, without the one newline that ends it" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    for ([_][2][]const u8{
        .{ "ghp_value", "ghp_value" },
        .{ "ghp_value\n", "ghp_value" },
        .{ "ghp_value\r\n", "ghp_value" },
        .{ "two\nlines\n", "two\nlines" },
        .{ "ends with two\n\n", "ends with two\n" },
    }) |case| {
        const fds = try pipeWith(case[0]);
        defer sys.close(fds[0]);
        var buf: Buffer = undefined;
        defer std.crypto.secureZero(u8, &buf);
        try testing.expectEqualStrings(case[1], try read(&buf, .{ .fd = fds[0] }, &out, "gh"));
    }
    // Nothing was asked: a descriptor that is no terminal is read without a prompt.
    try testing.expectEqual(@as(usize, 0), out.end);
}

test "a value empty, or longer than a value holds, is refused" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var buf: Buffer = undefined;
    defer std.crypto.secureZero(u8, &buf);
    for ([_][]const u8{ "", "\n", "\r\n" }) |empty| {
        const fds = try pipeWith(empty);
        defer sys.close(fds[0]);
        try testing.expectError(error.Empty, read(&buf, .{ .fd = fds[0] }, &out, "gh"));
    }
    const longest: [max]u8 = @splat('v');
    {
        const fds = try pipeWith(&longest);
        defer sys.close(fds[0]);
        try testing.expectEqual(@as(usize, max), (try read(&buf, .{ .fd = fds[0] }, &out, "gh")).len);
    }
    const too_long: [max + 1]u8 = @splat('v');
    {
        const fds = try pipeWith(&too_long);
        defer sys.close(fds[0]);
        try testing.expectError(error.TooLong, read(&buf, .{ .fd = fds[0] }, &out, "gh"));
    }
    // Far more than the buffer holds: refused once the buffer is full, never written past it.
    const far: [3 * max]u8 = @splat('v');
    {
        const fds = try pipeWith(&far);
        defer sys.close(fds[0]);
        try testing.expectError(error.TooLong, read(&buf, .{ .fd = fds[0] }, &out, "gh"));
    }
    // A descriptor that is not open does not read.
    try testing.expectError(error.ReadFailed, read(&buf, .{ .fd = 999 }, &out, "gh"));
    // The prompt needs a terminal.
    const fds = try pipeWith("x\n");
    defer sys.close(fds[0]);
    try testing.expectError(error.NotATerminal, read(&buf, .{ .prompt = fds[0] }, &out, "gh"));
}
