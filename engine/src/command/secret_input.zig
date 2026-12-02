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
    /// The prompt was cancelled with Ctrl-C outside a paste.
    Interrupted,
    /// The prompt was cancelled with Ctrl-\ outside a paste.
    Quit,
    /// The prompt needs a terminal, and standard input is none.
    NotATerminal,
    /// The descriptor could not be read, or its terminal could not be set, or the terminal went
    /// away before the line ended.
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
var restore_settings: sys.Termios = undefined;
/// The terminal a prompt changed, or -1 when none: stored after `restore_settings`, with release,
/// and read by a handler with acquire, so a handler that sees it sees the settings whole.
var restore_fd: std.atomic.Value(sys.Fd) = .init(-1);
/// Whether the prompt asked the terminal to mark pastes, which a signal then turns off.
var restore_bracketed: std.atomic.Value(bool) = .init(false);

/// Puts the terminal back as it was, if a prompt changed it, and throws away what was typed and
/// not read, and stops the terminal marking pastes: for a signal handler, which then ends the
/// process, so that nothing typed reaches the program that reads the terminal next. Safe in a
/// handler: it reads atomics and calls only `write` and `tcsetattr`.
pub fn restoreEcho() void {
    const fd = restore_fd.load(.acquire);
    if (fd < 0) return;
    if (restore_bracketed.load(.acquire)) _ = c.write(fd, bracketed_off, bracketed_off.len);
    _ = sys.tcsetattr(fd, .FLUSH, &restore_settings);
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

/// The marks a terminal in bracketed paste mode sends around what is pasted, whatever its timing.
const paste_start = "\x1b[200~";
const paste_end = "\x1b[201~";
/// Asks the terminal to mark what is pasted, and to stop.
const bracketed_on = "\x1b[?2004h";
const bracketed_off = "\x1b[?2004l";

/// After the line ends, the terminal is read, with its echo still off, until it has been quiet
/// this long: the rest of a paste is read and thrown away rather than shown and left for the
/// shell. Inside a paste, the read waits for its end mark instead.
const quiet_ms = 100;
/// How long, and how many bytes, the terminal is read after the line ends at most: a terminal
/// that never goes quiet does not hold the command.
const drain_ms_max = 2000;
const drain_bytes_max = 1 << 20;

/// One line read a key at a time, and what came after it. Paste marks are taken out of what is
/// read wherever they come.
const Line = struct {
    buf: *Buffer,
    got: usize = 0,
    too_long: bool = false,
    in_paste: bool = false,
    phase: enum {
        /// The line is being typed.
        typing,
        /// A newline came inside a paste: the line ends there if the paste ends next, as a
        /// copied line ends with its newline.
        newline_in_paste,
        /// The line ended, and nothing came after it.
        ended,
        /// Ctrl-C came outside a paste, and nothing came after it.
        interrupted,
        /// Ctrl-\ came outside a paste, and nothing came after it.
        quit,
        /// Something came after the line ended, or a control byte came inside a paste.
        more,
    } = .typing,
    /// The newline in a paste was `\r`, which a `\n` may follow.
    after_cr: bool = false,
    /// The bytes of what may be a paste mark, not yet taken as one or as typed.
    mark: [paste_start.len]u8 = undefined,
    mark_len: u8 = 0,

    fn wipe(self: *Line) void {
        std.crypto.secureZero(u8, &self.mark);
    }

    /// Whether the line is still being read, rather than what comes after it.
    fn open(self: *const Line) bool {
        return switch (self.phase) {
            .typing, .newline_in_paste => true,
            .ended, .interrupted, .quit, .more => false,
        };
    }

    fn feed(self: *Line, b: u8) void {
        if (self.mark_len == 0 and b != 0x1b) return self.typed(b);
        self.mark[self.mark_len] = b;
        self.mark_len += 1;
        const m = self.mark[0..self.mark_len];
        if (std.mem.eql(u8, m, paste_start)) {
            self.mark_len = 0;
            self.in_paste = true;
            return;
        }
        if (std.mem.eql(u8, m, paste_end)) {
            self.mark_len = 0;
            self.in_paste = false;
            switch (self.phase) {
                .newline_in_paste => self.phase = .ended,
                .typing, .ended, .interrupted, .quit, .more => {},
            }
            return;
        }
        if (std.mem.startsWith(u8, paste_start, m) or std.mem.startsWith(u8, paste_end, m)) return;
        // No mark: its bytes were typed. An escape that broke it may start the next one.
        const pending = self.mark_len;
        self.mark_len = 0;
        const again = b == 0x1b and pending > 1;
        for (self.mark[0..if (again) pending - 1 else pending]) |x| self.typed(x);
        if (again) {
            self.mark[0] = 0x1b;
            self.mark_len = 1;
        }
    }

    fn typed(self: *Line, b: u8) void {
        switch (self.phase) {
            .more => {},
            .ended, .interrupted, .quit => self.phase = .more,
            .newline_in_paste => if (b == '\n' and self.after_cr) {
                self.after_cr = false;
            } else {
                self.phase = .more;
            },
            .typing => switch (b) {
                // Enter, as the terminal sends it: the line ends. Inside a paste it ends only if
                // the paste ends next.
                '\r', '\n' => if (self.in_paste) {
                    self.phase = .newline_in_paste;
                    self.after_cr = b == '\r';
                } else {
                    self.phase = .ended;
                },
                // Ctrl-D ends a typed line; inside a paste it is refused.
                0x04 => self.phase = if (self.in_paste) .more else .ended,
                // With ISIG off, Ctrl-C and Ctrl-\ arrive as bytes: outside a paste they cancel
                // once the terminal is quiet; inside a paste they keep draining so nothing after
                // them reaches the shell.
                0x03 => self.phase = if (self.in_paste) .more else .interrupted,
                0x1c => self.phase = if (self.in_paste) .more else .quit,
                // Ctrl-Z never stops the prompt (a resumed shell would turn echo back on); inside
                // a paste it refuses and drains.
                0x1a => if (self.in_paste) {
                    self.phase = .more;
                },
                // Backspace takes back the last character when typed; inside a paste it refuses
                // rather than silently editing what was pasted.
                0x7f, 0x08 => if (self.in_paste) {
                    self.phase = .more;
                } else while (self.got > 0) {
                    self.got -= 1;
                    if (self.buf[self.got] & 0xc0 != 0x80) break;
                },
                // Ctrl-U takes back the whole line when typed; inside a paste it refuses.
                0x15 => if (self.in_paste) {
                    self.phase = .more;
                } else {
                    self.got = 0;
                },
                0...0x02, 0x05...0x07, 0x09, 0x0b, 0x0c, 0x0e...0x14, 0x16...0x19, 0x1b, 0x1d...0x7e, 0x80...0xff => {
                    if (self.got == self.buf.len) {
                        self.too_long = true;
                        return;
                    }
                    self.buf[self.got] = b;
                    self.got += 1;
                },
            },
        }
    }
};

/// Asks for the value on the terminal `fd` with its echo off, and reads one line, a key at a time:
/// what you type is never shown, and a value of up to `max` bytes is taken whole, past the line
/// a terminal edits itself. Backspace takes back a character, Ctrl-U the whole line, and Enter or
/// Ctrl-D ends it. The echo is off before the question is asked, and the terminal is put back,
/// with what was typed and not read thrown away, however the read ends.
///
/// A value is one line. Terminal signals (`ISIG`, `IEXTEN`) and flow control (`IXON`) are off
/// while the prompt reads, so a control byte in a paste cannot end or stop the process and leave
/// the rest for the shell; Ctrl-C and Ctrl-\ outside a paste still cancel once the terminal is
/// quiet. The terminal is asked to mark a paste, so a paste of several lines is told from one
/// line however it arrives; and after the line ends, what still comes is read with the echo off
/// and thrown away, until the terminal is quiet, so no line of a paste is shown or left for the
/// shell. Anything that came after the line refuses it.
fn readTyped(buf: *Buffer, fd: sys.Fd, prompt: *std.Io.Writer, name: []const u8) (Error || error{WriteFailed})!usize {
    errdefer std.crypto.secureZero(u8, buf);
    var settings: sys.Termios = undefined;
    if (sys.tcgetattr(fd, &settings) != 0) return error.ReadFailed;
    var quiet = settings;
    quiet.lflag.ECHO = false;
    quiet.lflag.ECHONL = false;
    quiet.lflag.ICANON = false;
    quiet.lflag.ISIG = false;
    quiet.lflag.IEXTEN = false;
    // Enter arrives as `\r`, so a pasted `\r\n` stays one newline; IXON off stops Ctrl-S wedging output.
    quiet.iflag.ICRNL = false;
    quiet.iflag.IXON = false;
    quiet.cc[@backingInt(c.V.MIN)] = 1;
    quiet.cc[@backingInt(c.V.TIME)] = 0;
    // A signal from here on puts the terminal back: armed before the echo goes off, and disarmed
    // only once the terminal is back.
    restore_settings = settings;
    restore_fd.store(fd, .release);
    var bracketed = false;
    defer {
        if (bracketed) {
            sys.writeAll(fd, bracketed_off) catch |err| switch (err) {
                // It was written once, to turn the marks on: the terminal is put back anyway.
                error.WriteFailed => {},
            };
            restore_bracketed.store(false, .release);
        }
        _ = sys.tcsetattr(fd, .FLUSH, &settings);
        restore_fd.store(-1, .release);
    }
    if (sys.tcsetattr(fd, .FLUSH, &quiet) != 0) return error.ReadFailed;
    // Armed before the first write and cleared after the last, so a signal in either window still
    // turns paste marking off (a second off sequence is harmless). A terminal that cannot be
    // written to is read without paste marks.
    restore_bracketed.store(true, .release);
    if (sys.writeAll(fd, bracketed_on)) |_| {
        bracketed = true;
    } else |_| {
        restore_bracketed.store(false, .release);
    }
    // The name is escaped, as any text the command prints: the terminal is never sent a command.
    try prompt.writeAll("Value of the secret ");
    try io.printable.writeEscaped(prompt, name);
    try prompt.writeAll(" (what you type is not shown): ");
    try prompt.flush();

    var line: Line = .{ .buf = buf };
    defer line.wipe();
    var chunk: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &chunk);
    var hung_up = false;
    while (line.open()) {
        const n = try readSome(fd, &chunk, .once);
        if (n == 0) {
            hung_up = true;
            break;
        }
        for (chunk[0..n]) |b| line.feed(b);
    }
    if (!hung_up) drain(fd, &line, &chunk);
    // The newline you typed was not shown either.
    try prompt.writeAll("\n");
    try prompt.flush();
    switch (line.phase) {
        .more => return error.MoreThanOneLine,
        // A paste whose end never came holds a newline and more.
        .newline_in_paste => return error.MoreThanOneLine,
        .interrupted => return error.Interrupted,
        .quit => return error.Quit,
        // The terminal went away before the line ended: what was typed so far is no value
        // anyone confirmed.
        .typing => return error.ReadFailed,
        .ended => {},
    }
    if (line.too_long) return error.TooLong;
    return line.got;
}

/// Reads what comes after the line, with the echo still off, until the terminal has been quiet
/// for `quiet_ms` outside a paste, or for as long as a drain lasts.
fn drain(fd: sys.Fd, line: *Line, chunk: []u8) void {
    const start = sys.tryAwakeNs() catch return;
    var drained: usize = 0;
    while (drained < drain_bytes_max) {
        const now = sys.tryAwakeNs() catch return;
        const spent_ms = (now -| start) / std.time.ns_per_ms;
        if (spent_ms >= drain_ms_max) return;
        const left_ms: u64 = drain_ms_max - spent_ms;
        const in_paste = line.in_paste or switch (line.phase) {
            .newline_in_paste => true,
            .typing, .ended, .interrupted, .quit, .more => false,
        };
        const wait_ms: u64 = if (in_paste) left_ms else @min(quiet_ms, left_ms);
        const readable = io.socket.pollReadable(fd, @intCast(wait_ms)) catch return;
        if (!readable) return;
        const n = readSome(fd, chunk, .once) catch return;
        if (n == 0) return;
        for (chunk[0..n]) |b| line.feed(b);
        drained += n;
    }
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

fn lineOf(buf: *Buffer, bytes: []const u8) Line {
    var line: Line = .{ .buf = buf };
    for (bytes) |b| line.feed(b);
    return line;
}

test "a line typed or pasted: paste marks are taken out, and one line only is a value" {
    var buf: Buffer = undefined;
    defer std.crypto.secureZero(u8, &buf);
    for ([_]struct { bytes: []const u8, value: ?[]const u8 }{
        .{ .bytes = "key\r", .value = "key" },
        .{ .bytes = "\x1b[200~key\x1b[201~\r", .value = "key" },
        .{ .bytes = "\x1b[200~key\n\x1b[201~", .value = "key" },
        .{ .bytes = "\x1b[200~key\r\n\x1b[201~", .value = "key" },
        // An escape that starts no mark is typed, and so is a mark cut short.
        .{ .bytes = "a\x1bb\r", .value = "a\x1bb" },
        .{ .bytes = "\x1b[20x\r", .value = "\x1b[20x" },
        .{ .bytes = "\x1b\x1b[200~k\x1b[201~\r", .value = "\x1bk" },
        // More than one line, or control/edit bytes inside a paste.
        .{ .bytes = "one\rtwo", .value = null },
        .{ .bytes = "\x1b[200~one\ntwo\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~one\n\ntwo\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~key\x1b[201~\r\x1b[200~x\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~tok\r\x03echo x\r\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~tok\x03x\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~tok\x1ax\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~tok\x1cx\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~tok\x04\x1b[201~", .value = null },
        .{ .bytes = "\x1b[200~long\x15x\x1b[201~\r", .value = null },
        .{ .bytes = "\x1b[200~ab\x7fc\x1b[201~\r", .value = null },
        .{ .bytes = "\x1b[200~ab\x08c\x1b[201~\r", .value = null },
        // Ctrl-C followed by more bytes (an unbracketed paste) keeps draining and refuses.
        .{ .bytes = "tok\x03echo x\r", .value = null },
        // Ctrl-Z outside a paste is ignored rather than stored or stopping the prompt.
        .{ .bytes = "ab\x1acd\r", .value = "abcd" },
    }) |case| {
        const line = lineOf(&buf, case.bytes);
        if (case.value) |v| {
            try testing.expect(line.phase == .ended);
            try testing.expectEqualStrings(v, buf[0..line.got]);
        } else try testing.expect(line.phase == .more);
    }
    // A newline in a paste whose end has not come yet keeps the line open.
    try testing.expect(lineOf(&buf, "\x1b[200~one\n").open());
    // Ctrl-C and Ctrl-\ outside a paste cancel the line cleanly when nothing follows.
    try testing.expect(lineOf(&buf, "tok\x03").phase == .interrupted);
    try testing.expect(lineOf(&buf, "tok\x1c").phase == .quit);
    // A control byte inside a paste keeps `in_paste` set so drain waits for the paste end mark.
    const mid = lineOf(&buf, "\x1b[200~tok\r\x03");
    try testing.expect(mid.phase == .more and mid.in_paste);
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
