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
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("check"), b.path("sim") },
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

    // Tests.
    const test_step = b.step("test", "Run every test: the engine, the source check and the simulator's fixed seeds");
    for ([_]*std.Build.Module{ engine, check_mod, sim_mod }) |mod| {
        const t = b.addTest(.{ .root_module = mod });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
