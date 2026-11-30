//! Builds bench-helper against libkrun's C header and dylib.
//! `zig build -Dlibkrun=/tmp/sb1/lib`: that folder holds `libkrun.h` and `libkrun.dylib`
//! (install name `@rpath/libkrun.2.dylib`), from libkrun's `main` at 715c1c98 with the three patches.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const libdir = b.option([]const u8, "libkrun", "Folder with libkrun.h and libkrun.dylib") orelse "/tmp/sb1/lib";

    const header = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = b.fmt("{s}/libkrun.h", .{libdir}) },
        .target = target,
        .optimize = optimize,
    });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("krun", header.createModule());
    mod.addLibraryPath(.{ .cwd_relative = libdir });
    mod.addRPath(.{ .cwd_relative = libdir });
    mod.linkSystemLibrary("krun", .{});
    const exe = b.addExecutable(.{ .name = "bench-helper", .root_module = mod });
    b.installArtifact(exe);
}
