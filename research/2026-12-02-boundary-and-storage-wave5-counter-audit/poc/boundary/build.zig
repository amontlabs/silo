//! Builds Wave 5F's tests against a copy of the boundary prototype with Wave 3D's sixteen
//! patches applied, and Wave 5F's patches after them when the run wants them:
//!
//!   cp -R ../../../2026-11-30-boundary-tls-parsers-secrets $COPY
//!   (cd $COPY && git apply -p3 <Wave 3D's patches> [<this folder's patches>])
//!   zig build test -Dproto=$COPY --cache-dir <dir>
//!   zig build --release=safe -Dproto=$COPY --prefix <dir>       `view-bench`

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const homebrew = b.option([]const u8, "homebrew", "Prefix that holds zstd and brotli (default /opt/homebrew)") orelse "/opt/homebrew";
    const proto = b.option([]const u8, "proto", "The patched copy of the prototype") orelse "../../../2026-11-30-boundary-tls-parsers-secrets";
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name holds this text") orelse &.{};

    const glue = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .fuzz = false });
    const flags: []const []const u8 = &.{ "-std=c11", "-O2", "-Wall", "-Wextra" };
    glue.addCSourceFile(.{ .file = .{ .cwd_relative = b.pathJoin(&.{ proto, "src", "c", "codec.c" }) }, .flags = flags });
    glue.addCSourceFile(.{ .file = .{ .cwd_relative = b.pathJoin(&.{ proto, "src", "c", "bench_codec.c" }) }, .flags = flags });
    glue.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "include" }) });
    const codec = b.addLibrary(.{ .linkage = .static, .name = "wave5f_codec", .root_module = glue });

    const core = b.createModule(.{ .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ proto, "src", "core.zig" }) }, .target = target, .optimize = optimize, .link_libc = true });

    const test_step = b.step("test", "Run Wave 5F's reproducers");
    const m = b.createModule(.{ .root_source_file = b.path("wave5f_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    m.addImport("proto", core);
    addCodecs(b, m, codec, homebrew);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m, .filters = test_filters })).step);

    const bench_mod = b.createModule(.{ .root_source_file = b.path("view_bench.zig"), .target = target, .optimize = optimize, .link_libc = true });
    bench_mod.addImport("proto", core);
    addCodecs(b, bench_mod, codec, homebrew);
    b.installArtifact(b.addExecutable(.{ .name = "view-bench", .root_module = bench_mod }));
}

fn addCodecs(b: *std.Build, mod: *std.Build.Module, codec: *std.Build.Step.Compile, homebrew: []const u8) void {
    mod.linkLibrary(codec);
    mod.linkSystemLibrary("z", .{});
    for ([_][]const u8{ "libzstd.a", "libbrotlidec.a", "libbrotlienc.a", "libbrotlicommon.a" }) |lib| {
        mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "lib", lib }) });
    }
}
