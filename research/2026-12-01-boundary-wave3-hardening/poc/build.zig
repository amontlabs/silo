//! Builds the tests and the fuzzer of Wave 3D against a copy of the prototype with the patch
//! series of `../patches/` applied. The dated folder itself stays as it was:
//!
//!   cp -R ../../2026-11-30-boundary-tls-parsers-secrets $COPY && (cd $COPY && git apply -p3 <the patches>)
//!   zig build test -Dproto=$COPY --cache-dir <dir>          the ported and new in-process tests
//!   zig build --release=safe -Dproto=$COPY --prefix <dir>   `relay-fuzz`

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const homebrew = b.option([]const u8, "homebrew", "Prefix that holds zstd and brotli (default /opt/homebrew)") orelse "/opt/homebrew";
    const proto = b.option([]const u8, "proto", "The patched copy of the prototype") orelse "../../2026-11-30-boundary-tls-parsers-secrets";
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name holds this text") orelse &.{};

    const glue = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .fuzz = false });
    const flags: []const []const u8 = &.{ "-std=c11", "-O2", "-Wall", "-Wextra" };
    glue.addCSourceFile(.{ .file = .{ .cwd_relative = b.pathJoin(&.{ proto, "src", "c", "codec.c" }) }, .flags = flags });
    glue.addCSourceFile(.{ .file = .{ .cwd_relative = b.pathJoin(&.{ proto, "src", "c", "bench_codec.c" }) }, .flags = flags });
    glue.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "include" }) });
    const codec = b.addLibrary(.{ .linkage = .static, .name = "wave3d_codec", .root_module = glue });

    const core = b.createModule(.{ .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ proto, "src", "core.zig" }) }, .target = target, .optimize = optimize, .link_libc = true });

    const test_step = b.step("test", "Run the ported and new tests");
    for ([_][]const u8{ "track5_ported_test.zig", "wave3d_test.zig" }) |file| {
        const m = b.createModule(.{ .root_source_file = b.path(file), .target = target, .optimize = optimize, .link_libc = true });
        m.addImport("proto", core);
        addCodecs(b, m, codec, homebrew);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m, .filters = test_filters })).step);
    }

    const fuzz_mod = b.createModule(.{ .root_source_file = b.path("relay_fuzz.zig"), .target = target, .optimize = optimize, .link_libc = true });
    fuzz_mod.addImport("proto", core);
    addCodecs(b, fuzz_mod, codec, homebrew);
    b.installArtifact(b.addExecutable(.{ .name = "relay-fuzz", .root_module = fuzz_mod }));
}

fn addCodecs(b: *std.Build, mod: *std.Build.Module, codec: *std.Build.Step.Compile, homebrew: []const u8) void {
    mod.linkLibrary(codec);
    mod.linkSystemLibrary("z", .{});
    for ([_][]const u8{ "libzstd.a", "libbrotlidec.a", "libbrotlienc.a", "libbrotlicommon.a" }) |lib| {
        mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "lib", lib }) });
    }
}
