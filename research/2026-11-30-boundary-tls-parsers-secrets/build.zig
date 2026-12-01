const std = @import("std");

/// Where Homebrew keeps zstd, brotli and OpenSSL. zlib comes with the system.
const homebrew_default = "/opt/homebrew";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const homebrew = b.option([]const u8, "homebrew", "Prefix that holds zstd and brotli (default /opt/homebrew)") orelse homebrew_default;
    const tls_prefix = b.option([]const u8, "tls", "Prefix of the TLS library: its include and lib directories (default Homebrew's openssl@3.6)") orelse b.pathJoin(&.{ homebrew, "opt", "openssl@3.6" });
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name holds this text") orelse &.{};

    // The decoders' glue, a library of its own, built without the fuzzer's instrumentation:
    // Zig's fuzzer instruments the C it compiles, and does not provide the comparison hooks that
    // instrumentation calls, so a test that holds C source does not link under `--fuzz`.
    const glue = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .fuzz = false });
    glue.addCSourceFile(.{ .file = b.path("src/c/codec.c"), .flags = &.{ "-std=c11", "-O2", "-Wall", "-Wextra" } });
    glue.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "include" }) });
    const codec = b.addLibrary(.{ .linkage = .static, .name = "silo_codec", .root_module = glue });

    // Every module, with its unit tests.
    const core = b.createModule(.{ .root_source_file = b.path("src/core.zig"), .target = target, .optimize = optimize, .link_libc = true });
    addCodecs(b, core, codec, homebrew);
    const tests = b.addTest(.{ .root_module = core, .filters = test_filters });
    const test_step = b.step("test", "Run the unit tests of every module, and every fuzz target on its seeds");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // The fuzz targets: on their seeds here, and under Zig's fuzzer with `--fuzz`.
    const fuzz_mod = b.createModule(.{ .root_source_file = b.path("src/fuzz_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    addCodecs(b, fuzz_mod, codec, homebrew);
    const run_fuzz = b.addRunArtifact(b.addTest(.{ .root_module = fuzz_mod, .filters = test_filters }));
    test_step.dependOn(&run_fuzz.step);
    b.step("fuzz", "Run the fuzz targets on their seeds; with --fuzz=N, fuzz each").dependOn(&run_fuzz.step);

    // The mutating driver, which runs the same targets by the million.
    const soak_mod = b.createModule(.{ .root_source_file = b.path("src/fuzz_soak.zig"), .target = target, .optimize = optimize, .link_libc = true });
    addCodecs(b, soak_mod, codec, homebrew);
    b.installArtifact(b.addExecutable(.{ .name = "fuzz-soak", .root_module = soak_mod }));

    // What the boundary's own work costs.
    const bench_mod = b.createModule(.{ .root_source_file = b.path("src/bench.zig"), .target = target, .optimize = optimize, .link_libc = true });
    addCodecs(b, bench_mod, codec, homebrew);
    bench_mod.addCSourceFile(.{ .file = b.path("src/c/bench_codec.c"), .flags = &.{ "-std=c11", "-O2", "-Wall", "-Wextra" } });
    bench_mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "lib", "libbrotlienc.a" }) });
    b.installArtifact(b.addExecutable(.{ .name = "boundary-bench", .root_module = bench_mod }));

    // The boundary as a program, with the TLS library the build names.
    const exe_mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    addCodecs(b, exe_mod, codec, homebrew);
    exe_mod.addCSourceFile(.{ .file = b.path("src/c/tlsglue.c"), .flags = &.{ "-std=c11", "-O2", "-Wall", "-Wextra", b.fmt("-I{s}/include", .{tls_prefix}) } });
    exe_mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ tls_prefix, "lib", "libssl.a" }) });
    exe_mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ tls_prefix, "lib", "libcrypto.a" }) });
    b.installArtifact(b.addExecutable(.{ .name = "silo-boundary-proto", .root_module = exe_mod }));
}

/// Links the three decoders and their glue into `mod`.
fn addCodecs(b: *std.Build, mod: *std.Build.Module, codec: *std.Build.Step.Compile, homebrew: []const u8) void {
    mod.linkLibrary(codec);
    mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "include" }) });
    mod.linkSystemLibrary("z", .{});
    mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "lib", "libzstd.a" }) });
    mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "lib", "libbrotlidec.a" }) });
    mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ homebrew, "lib", "libbrotlicommon.a" }) });
}
