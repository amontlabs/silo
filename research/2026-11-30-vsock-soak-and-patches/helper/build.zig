//! Builds soak-helper against libkrun's C header and dylib.
//! `zig build -Dlibkrun=DIR`: DIR holds `libkrun.h` and `libkrun.dylib` (install name
//! `@rpath/libkrun.2.dylib`). `-Dsilo=true` also compiles the calls of Silo's patches
//! (`libkrun-patches/`), which a header of stock libkrun does not declare.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const libdir = b.option([]const u8, "libkrun", "Folder with libkrun.h and libkrun.dylib") orelse "/tmp/silo-r1-vsock/lib-base";
    const silo = b.option(bool, "silo", "Compile the calls of Silo's libkrun patches") orelse false;

    const header = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = b.fmt("{s}/libkrun.h", .{libdir}) },
        .target = target,
        .optimize = optimize,
    });
    const options = b.addOptions();
    options.addOption(bool, "silo", silo);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("krun", header.createModule());
    mod.addOptions("build_options", options);
    mod.addLibraryPath(.{ .cwd_relative = libdir });
    mod.addRPath(.{ .cwd_relative = libdir });
    mod.linkSystemLibrary("krun", .{});
    const exe = b.addExecutable(.{ .name = "soak-helper", .root_module = mod });
    b.installArtifact(exe);
}
