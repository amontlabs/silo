//! `silo-boundary-proto`: the prototype's boundary as a program.
//!
//! ```
//! silo-boundary-proto authority <dir>
//!     Makes an authority: its secret seed in <dir>/authority.seed, its certificate in
//!     <dir>/authority.pem.
//! silo-boundary-proto leaf <dir> <host> <out.pem> [<seconds since 1970>]
//!     Writes the certificate the boundary would present for <host>, with its key, for checks:
//!     made now, or at the time given.
//! silo-boundary-proto serve --config <file> --authority <dir> --record <file>
//!                           [--handoff <port>] [--connect <port>]
//!     Runs the boundary. `--handoff` takes connections as the network stack hands them over,
//!     each with a PROXY protocol header. `--connect` takes them from programs told to use a
//!     proxy. Prints the ports it listens on, one per line, then `ready`.
//! ```

const std = @import("std");
const c = std.c;
const net = @import("net.zig");
const tls = @import("tls.zig");
const mint = @import("mint.zig");
const config = @import("config.zig");
const boundary = @import("boundary.zig");
const rec = @import("record.zig");
const decode = @import("decode.zig");

const gpa = std.heap.c_allocator;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = c.write(1, text.ptr, text.len);
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "silo-boundary-proto: " ++ fmt ++ "\n", args) catch return 1;
    _ = c.write(2, text.ptr, text.len);
    return 1;
}

fn readFile(path: []const u8, max: usize) ![]u8 {
    var path_z: [1024]u8 = undefined;
    if (path.len >= path_z.len) return error.NameTooLong;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const fd = c.open(@ptrCast(&path_z), .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.NotFound;
    defer _ = c.close(fd);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try list.appendSlice(gpa, buf[0..@intCast(n)]);
        if (list.items.len > max) return error.TooLarge;
    }
    return list.toOwnedSlice(gpa);
}

fn writeFile(path: []const u8, bytes: []const u8, mode: c.mode_t) !void {
    var path_z: [1024]u8 = undefined;
    if (path.len >= path_z.len) return error.NameTooLong;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const fd = c.open(@ptrCast(&path_z), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, mode);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var done: usize = 0;
    while (done < bytes.len) {
        const n = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (n <= 0) return error.WriteFailed;
        done += @intCast(n);
    }
}

fn pathIn(buf: []u8, dir: []const u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch "";
}

fn loadSeed(dir: []const u8) ![32]u8 {
    var path_buf: [1024]u8 = undefined;
    const bytes = try readFile(pathIn(&path_buf, dir, "authority.seed"), 64);
    defer {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
    if (bytes.len != 32) return error.BadSeed;
    return bytes[0..32].*;
}

fn makeAuthority(dir: []const u8) u8 {
    var seed: [32]u8 = undefined;
    net.entropy(&seed);
    defer std.crypto.secureZero(u8, &seed);
    var path_buf: [1024]u8 = undefined;
    writeFile(pathIn(&path_buf, dir, "authority.seed"), &seed, 0o600) catch return fail("cannot write the seed in {s}", .{dir});
    const now = @divTrunc(net.nowMs(), 1000);
    var authority = mint.Authority.create(gpa, seed, "Silo authority (prototype)", now, 3650) catch return fail("cannot make the authority", .{});
    defer authority.deinit(gpa);
    const pem = mint.pem(gpa, "CERTIFICATE", authority.cert) catch return fail("out of memory", .{});
    defer gpa.free(pem);
    writeFile(pathIn(&path_buf, dir, "authority.pem"), pem, 0o644) catch return fail("cannot write the certificate in {s}", .{dir});
    say("authority made in {s}", .{dir});
    return 0;
}

fn makeLeaf(dir: []const u8, host: []const u8, out: []const u8, at: ?i64) u8 {
    var seed = loadSeed(dir) catch return fail("no authority in {s}", .{dir});
    defer std.crypto.secureZero(u8, &seed);
    // The time the certificate is made at: now, or the one given, for a certificate out of date.
    const now = at orelse @divTrunc(net.nowMs(), 1000);
    var authority = mint.Authority.create(gpa, seed, "Silo authority (prototype)", now, 3650) catch return fail("cannot make the authority", .{});
    defer authority.deinit(gpa);
    var key_seed: [32]u8 = undefined;
    net.entropy(&key_seed);
    const key = mint.KeyPair.generateDeterministic(key_seed) catch return fail("cannot make a key", .{});
    var serial: [16]u8 = undefined;
    net.entropy(&serial);
    const der = mint.leafCertificate(gpa, &authority, key.public_key, host, serial, now, 30) catch |err| return fail("cannot make a certificate for {s}: {t}", .{ host, err });
    defer gpa.free(der);
    var key_buf: [160]u8 = undefined;
    const key_der = mint.privateKeyDer(key, &key_buf);
    const cert_pem = mint.pem(gpa, "CERTIFICATE", der) catch return fail("out of memory", .{});
    defer gpa.free(cert_pem);
    const key_pem = mint.pem(gpa, "PRIVATE KEY", key_der) catch return fail("out of memory", .{});
    defer gpa.free(key_pem);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(gpa);
    all.appendSlice(gpa, cert_pem) catch return fail("out of memory", .{});
    all.appendSlice(gpa, key_pem) catch return fail("out of memory", .{});
    writeFile(out, all.items, 0o600) catch return fail("cannot write {s}", .{out});
    return 0;
}

const Listener = struct {
    shared: *boundary.Shared,
    fd: net.Fd,
    way: boundary.Way,
};

fn acceptLoop(l: Listener) void {
    while (true) {
        const fd = net.accept(l.fd) orelse continue;
        const t = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, boundary.serve, .{ l.shared, fd, l.way }) catch {
            net.close(fd);
            continue;
        };
        t.detach();
    }
}

fn serve(config_path: []const u8, authority_dir: []const u8, record_path: []const u8, handoff_port: ?u16, connect_port: ?u16) u8 {
    const text = readFile(config_path, 4 << 20) catch return fail("cannot read {s}", .{config_path});
    const cfg = gpa.create(config.Config) catch return fail("out of memory", .{});
    cfg.* = config.parse(gpa, text) catch |err| return fail("{s}: {t}", .{ config_path, err });
    var seed = loadSeed(authority_dir) catch return fail("no authority in {s}", .{authority_dir});
    defer std.crypto.secureZero(u8, &seed);

    var record_z: [1024]u8 = undefined;
    if (record_path.len >= record_z.len) return fail("the record's path is too long", .{});
    @memcpy(record_z[0..record_path.len], record_path);
    record_z[record_path.len] = 0;
    const record = gpa.create(rec.Record) catch return fail("out of memory", .{});
    record.* = rec.Record.open(gpa, record_z[0..record_path.len :0], cfg.computer) catch return fail("cannot open {s}", .{record_path});

    const shared = boundary.Shared.init(gpa, cfg, record, seed) catch |err| return fail("cannot start: {t}", .{err});
    // The authority's certificate as it is now, for the programs that must trust it.
    {
        var path_buf: [1024]u8 = undefined;
        const pem = mint.pem(gpa, "CERTIFICATE", shared.authority.cert) catch return fail("out of memory", .{});
        writeFile(pathIn(&path_buf, authority_dir, "authority.pem"), pem, 0o644) catch return fail("cannot write the authority's certificate", .{});
    }
    var esc_buf: [800]u8 = undefined;
    record.write("\"kind\":\"started\",\"tls\":\"{s}\",\"codecs\":\"{s}\",\"settings\":\"{s}\",\"mode\":\"{t}\",\"removal\":\"{t}\",\"window\":{d}", .{
        std.mem.span(tls.stls_library()), decode.versions(), rec.esc(&esc_buf, std.mem.span(tls.stls_settings())), cfg.mode, cfg.removal, cfg.window,
    });

    var act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &act, null);

    var threads: [2]?std.Thread = .{ null, null };
    if (handoff_port) |port| {
        const fd = net.listenTcp(net.Address.loopback(port)) catch return fail("cannot listen on {d}", .{port});
        say("handoff {d}", .{net.boundPort(fd)});
        threads[0] = std.Thread.spawn(.{}, acceptLoop, .{Listener{ .shared = shared, .fd = fd, .way = .handoff }}) catch return fail("cannot start a thread", .{});
    }
    if (connect_port) |port| {
        const fd = net.listenTcp(net.Address.loopback(port)) catch return fail("cannot listen on {d}", .{port});
        say("connect {d}", .{net.boundPort(fd)});
        threads[1] = std.Thread.spawn(.{}, acceptLoop, .{Listener{ .shared = shared, .fd = fd, .way = .connect }}) catch return fail("cannot start a thread", .{});
    }
    say("ready", .{});
    for (threads) |t| {
        if (t) |thread| thread.join();
    }
    return 0;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var it = init.args.iterate();
    _ = it.next();
    const command = it.next() orelse return fail("a command is needed: authority, leaf or serve", .{});
    if (std.mem.eql(u8, command, "authority")) {
        const dir = it.next() orelse return fail("authority <dir>", .{});
        return makeAuthority(dir);
    }
    if (std.mem.eql(u8, command, "leaf")) {
        const dir = it.next() orelse return fail("leaf <dir> <host> <out.pem>", .{});
        const host = it.next() orelse return fail("leaf <dir> <host> <out.pem>", .{});
        const out = it.next() orelse return fail("leaf <dir> <host> <out.pem>", .{});
        const at: ?i64 = if (it.next()) |text| std.fmt.parseInt(i64, text, 10) catch return fail("the time is in seconds since 1970", .{}) else null;
        return makeLeaf(dir, host, out, at);
    }
    if (std.mem.eql(u8, command, "serve")) {
        var config_path: ?[]const u8 = null;
        var authority_dir: ?[]const u8 = null;
        var record_path: ?[]const u8 = null;
        var handoff: ?u16 = null;
        var connect: ?u16 = null;
        while (it.next()) |arg| {
            const value = it.next() orelse return fail("{s} needs a value", .{arg});
            if (std.mem.eql(u8, arg, "--config")) {
                config_path = value;
            } else if (std.mem.eql(u8, arg, "--authority")) {
                authority_dir = value;
            } else if (std.mem.eql(u8, arg, "--record")) {
                record_path = value;
            } else if (std.mem.eql(u8, arg, "--handoff")) {
                handoff = std.fmt.parseInt(u16, value, 10) catch return fail("--handoff takes a port", .{});
            } else if (std.mem.eql(u8, arg, "--connect")) {
                connect = std.fmt.parseInt(u16, value, 10) catch return fail("--connect takes a port", .{});
            } else {
                return fail("unknown argument {s}", .{arg});
            }
        }
        return serve(config_path orelse return fail("--config is needed", .{}), authority_dir orelse return fail("--authority is needed", .{}), record_path orelse return fail("--record is needed", .{}), handoff, connect);
    }
    return fail("unknown command {s}", .{command});
}
