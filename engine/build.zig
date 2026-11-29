const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The engine ships with runtime safety checks on (`tigerstyle-by-place`).
    const optimize = b.option(std.builtin.Optimize, "optimize", "Optimization mode: safe (default) or debug") orelse .safe;
    switch (optimize) {
        .debug, .safe => {},
        // Every build of the engine keeps its runtime safety checks.
        .fast, .small => std.process.fatal("the engine is built only with runtime safety checks on: -Doptimize=safe or debug, not {t}", .{optimize}),
    }
    switch (b.graph.release_mode) {
        .off, .any, .safe => {},
        .fast, .small => std.process.fatal("the engine is built only with runtime safety checks on: --release=safe, not {t}", .{b.graph.release_mode}),
    }

    const engine = b.addModule("engine", .{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The limits the core's tables are built with: `prod`, or `tiny` so that a short run fills
    // every table, wraps the ring and evicts sessions.
    const limits_profile = b.option(LimitsProfile, "limits_profile", "Limits of the core's tables: prod (default) or tiny") orelse .prod;
    const engine_options = b.addOptions();
    engine_options.addOption(LimitsProfile, "limits_profile", limits_profile);
    engine.addOptions("build_options", engine_options);

    // The source check.
    const paths = b.addOptions();
    paths.addOptionPathDirectory("core_dir", b.path("src/core"));
    paths.addOptionPathDirectory("planted_dir", b.path("check/planted"));
    const check_mod = b.createModule(.{
        .root_source_file = b.path("check/source_check.zig"),
        .target = target,
        .optimize = optimize,
    });
    check_mod.addOptions("paths", paths);
    const check_exe = b.addExecutable(.{ .name = "source-check", .root_module = check_mod });
    const run_check = b.addRunArtifact(check_exe);
    run_check.addDirectoryArg(b.path("src/core"));
    run_check.addDirectoryArg(b.path("check/planted"));
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("check"), b.path("sim"), b.path("test") },
        .check = true,
    });
    const check_step = b.step("check-source", "Read the core's source for refused forms, and check formatting");
    check_step.dependOn(&run_check.step);
    check_step.dependOn(&fmt.step);

    // The simulator.
    const sim_mod = b.createModule(.{
        .root_source_file = b.path("sim/sim.zig"),
        .target = target,
        .optimize = optimize,
    });
    sim_mod.addImport("engine", engine);
    const sim_exe = b.addExecutable(.{ .name = "sim", .root_module = sim_mod });
    const run_sim = b.addRunArtifact(sim_exe);
    const seed = b.option(u64, "seed", "First seed of the simulator (default 1)") orelse 1;
    const seeds = b.option(u64, "seeds", "Number of seeds the simulator runs (default 16)") orelse 16;
    const steps = b.option(u64, "steps", "Steps of each simulated history (default 20000)") orelse 20000;
    run_sim.addArgs(&.{
        b.fmt("{d}", .{seed}),
        b.fmt("{d}", .{seeds}),
        b.fmt("{d}", .{steps}),
    });
    const sim_step = b.step("sim", "Run the simulator over a range of seeds");
    sim_step.dependOn(&run_sim.step);

    // The engine's program and the client.
    const io = b.createModule(.{
        .root_source_file = b.path("src/io/io.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    io.addImport("engine", engine);
    const drivers = libModule(b, "src/drivers/driver.zig", target, optimize, &.{
        .{ .name = "engine", .module = engine },
        .{ .name = "io", .module = io },
    });
    const recorder = libModule(b, "src/recorder/recorder.zig", target, optimize, &.{
        .{ .name = "engine", .module = engine },
        .{ .name = "io", .module = io },
    });
    const receipts = libModule(b, "src/receipts/export.zig", target, optimize, &.{.{ .name = "io", .module = io }});
    const loop = libModule(b, "src/loop/server.zig", target, optimize, &.{
        .{ .name = "engine", .module = engine },
        .{ .name = "io", .module = io },
        .{ .name = "drivers", .module = drivers },
        .{ .name = "recorder", .module = recorder },
        .{ .name = "receipts", .module = receipts },
    });
    const client = libModule(b, "src/client/client.zig", target, optimize, &.{
        .{ .name = "engine", .module = engine },
        .{ .name = "io", .module = io },
    });
    const client_c = libModule(b, "src/client/c.zig", target, optimize, &.{
        .{ .name = "engine", .module = engine },
        .{ .name = "io", .module = io },
        .{ .name = "client", .module = client },
    });

    // `silo-engine`, the engine's program.
    const main_mod = libModule(b, "src/main_engine.zig", target, optimize, &.{
        .{ .name = "io", .module = io },
        .{ .name = "loop", .module = loop },
        .{ .name = "drivers", .module = drivers },
    });
    const engine_exe = b.addExecutable(.{ .name = "silo-engine", .root_module = main_mod });
    b.installArtifact(engine_exe);

    // `libsilo_client`, the client's C interface, and its header.
    const lib = b.addLibrary(.{ .linkage = .static, .name = "silo_client", .root_module = client_c });
    lib.installHeader(b.path("include/silo_client.h"), "silo_client.h");
    b.installArtifact(lib);

    // The header as C reads it, so a test can hold its numbers and layouts against the library's.
    const header_c = b.addTranslateC(.{
        .root_source_file = b.path("include/silo_client.h"),
        .target = target,
        .optimize = optimize,
    });
    const header_mod = header_c.createModule();

    // Tests.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name holds this text") orelse &.{};
    const test_step = b.step("test", "Run every test: the engine, the source check and the simulator's fixed seeds");
    for ([_]*std.Build.Module{ engine, check_mod, sim_mod, io, drivers, recorder, receipts, loop, client, client_c, main_mod }) |mod| {
        const t = b.addTest(.{ .root_module = mod, .filters = test_filters });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // The engine's tests through real sockets and files, each also a step of its own.
    const support = libModule(b, "test/support.zig", target, optimize, &.{
        .{ .name = "engine", .module = engine },
        .{ .name = "io", .module = io },
        .{ .name = "loop", .module = loop },
        .{ .name = "drivers", .module = drivers },
        .{ .name = "client", .module = client },
    });
    const suites = [_]struct { name: []const u8, path: []const u8, about: []const u8 }{
        .{ .name = "test-auth", .path = "test/auth_hostile.zig", .about = "Every call is authenticated: hostile peers, frames and secrets" },
        .{ .name = "test-record-version", .path = "test/record_version_test.zig", .about = "Old records stay readable" },
        .{ .name = "test-c-api", .path = "test/c_api_test.zig", .about = "The C interface: handles, buffers, leaks and clients in lockstep" },
        .{ .name = "test-engine", .path = "test/engine_test.zig", .about = "The engine's loop: durability, replay, restart and the record" },
    };
    for (suites) |suite| {
        const mod = libModule(b, suite.path, target, optimize, &.{
            .{ .name = "engine", .module = engine },
            .{ .name = "io", .module = io },
            .{ .name = "drivers", .module = drivers },
            .{ .name = "recorder", .module = recorder },
            .{ .name = "receipts", .module = receipts },
            .{ .name = "loop", .module = loop },
            .{ .name = "client", .module = client },
            .{ .name = "silo_client", .module = client_c },
            .{ .name = "silo_client_h", .module = header_mod },
            .{ .name = "support", .module = support },
        });
        const t = b.addTest(.{ .root_module = mod, .filters = test_filters });
        const run = b.addRunArtifact(t);
        test_step.dependOn(&run.step);
        b.step(suite.name, suite.about).dependOn(&run.step);
    }
}

const LimitsProfile = enum { prod, tiny };

fn libModule(
    b: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = imports,
    });
}
