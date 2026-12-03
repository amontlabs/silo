const std = @import("std");
/// The package: its version is the one `silo --version` and `silo --llms` give.
const package = @import("build.zig.zon");

/// A module of the engine: the name it is imported by, its root, the modules it imports, and
/// whether `zig build test` runs its tests (`every-check-runs`). The source check reads this
/// table: every file that holds a test must be a root here whose tests run, or be named by
/// `_ = ...` in a test of one.
const Mod = struct {
    name: []const u8,
    root: []const u8,
    imports: []const []const u8,
    /// Whether it links libc, as everything that reaches the system does.
    libc: bool = true,
    /// Whether `zig build test` runs its tests. A module that is not is listed with its reason.
    tested: bool = true,
    /// Whether `zig build test -Dlimits_profile=tiny` runs this module's tests. Modules that never
    /// touch `core/limits.zig` compile and run the same code under both profiles.
    tiny: bool = true,
    /// Whether it imports the C header as C reads it, as `silo_client_h`.
    header: bool = false,
    /// Whether it imports the path of the `silo` program this build makes, as `silo_bin`.
    silo_bin: bool = false,
    /// Whether it links the boundary's C: its TLS and decoders' glue, and the libraries under them.
    native: bool = false,
    /// A step of its own that runs its tests, and what the step says.
    step: ?[]const u8 = null,
    about: []const u8 = "",
};

const modules = [_]Mod{
    // The core and the protocol: no libc, no system.
    .{ .name = "engine", .root = "src/engine.zig", .imports = &.{}, .libc = false },
    .{ .name = "io", .root = "src/io/io.zig", .imports = &.{"engine"}, .tiny = false },
    // How a Mac reaches a computer over SSH: the managed entries, the include line, and the check `silo proxy` makes.
    .{ .name = "ssh", .root = "src/ssh/ssh.zig", .imports = &.{"io"}, .tiny = false, .step = "test-ssh", .about = "SSH access: the entries file, the include line, the proxy's check of ssh -G, descriptor passing and the relay" },
    // The sign-in's helper side (`sign-in-from-a-computer`): link reading, the one-shot callback port on the Mac, the opener and the guest's `BROWSER` command. It reaches the system and imports no other module.
    .{ .name = "signin", .root = "src/helper/signin/signin.zig", .imports = &.{}, .tiny = false, .step = "test-signin", .about = "The sign-in's strict link reading, its one-shot loopback callback port, its opener and the guest's BROWSER command, live on loopback" },
    // The helper of a computer on a Mac: its lease and lock, its launchd job, gvproxy, and its
    // readers of the computer's report rings and console.
    .{ .name = "helper_daemon", .root = "src/helper/daemon/daemon.zig", .imports = &.{"io"}, .tiny = false, .step = "test-helper-daemon", .about = "The helper: lease, lock, launchd job, gvproxy, report rings, console, sign-in ports and secrets" },
    .{ .name = "matcher", .root = "src/receipts/matcher/matcher.zig", .imports = &.{}, .libc = false, .tiny = false, .step = "test-matcher", .about = "The report-to-fact matcher: the audit's synthetic runs and the trial MatcherRing's cases" },
    .{ .name = "storage", .root = "src/helper/storage/storage.zig", .imports = &.{"matcher"}, .tiny = false, .step = "test-storage", .about = "The helper's storage: deltas, restores, forks, thinning, the journal's observer and their fuzz targets" },
    // The drivers: the local one, the mock of the tests, and the helper driver, which carries
    // effects out with the helpers, their storage, the SSH entries and the sign-in's opener.
    .{ .name = "drivers", .root = "src/drivers/driver.zig", .imports = &.{ "engine", "io", "helper_daemon", "storage", "ssh", "signin" }, .step = "test-drivers", .about = "The drivers: the sink, the local and mock drivers, and the helper driver against fake helpers" },
    .{ .name = "recorder", .root = "src/recorder/recorder.zig", .imports = &.{ "engine", "io" }, .tiny = false },
    .{ .name = "receipts", .root = "src/receipts/export.zig", .imports = &.{"io"}, .tiny = false },
    .{ .name = "loop", .root = "src/loop/server.zig", .imports = &.{ "engine", "io", "drivers", "recorder", "receipts" }, .step = "test-loop", .about = "The engine's loop: its server, the store, the record and its server, the vault, and its reads" },
    .{ .name = "client", .root = "src/client/client.zig", .imports = &.{ "engine", "io" } },
    .{ .name = "silo_client", .root = "src/client/c.zig", .imports = &.{ "engine", "io", "client" } },
    .{ .name = "main_engine", .root = "src/main_engine.zig", .imports = &.{ "io", "loop", "drivers" } },
    // `silo`, the command, on the client.
    .{ .name = "command", .root = "src/command/command.zig", .imports = &.{ "engine", "io", "client", "ssh" } },
    // The helper's decoders of model calls: no libc, no system, no other module.
    .{ .name = "decoders", .root = "src/helper/decoders/decoders.zig", .imports = &.{}, .libc = false, .tiny = false, .step = "test-decoders", .about = "The decoders of model calls: their facts, the program's account, the tools the provider runs, and their fuzz targets" },
    // The helper's network boundary: TLS, HTTP/1.1, WebSocket, the secret swap and the search of
    // replies. It links OpenSSL, zstd, brotli and zlib (`linkBoundary`).
    .{ .name = "boundary", .root = "src/helper/boundary/boundary.zig", .imports = &.{}, .tiny = false, .native = true, .step = "test-boundary", .about = "The network boundary: TLS, HTTP/1.1, WebSocket, the secret swap, the search of replies, the policy's epochs, and the audits' exploits" },
    // The checks.
    .{ .name = "source_check", .root = "check/source_check.zig", .imports = &.{}, .libc = false, .tiny = false },
    .{ .name = "sim", .root = "sim/sim.zig", .imports = &.{"engine"}, .libc = false },
    .{ .name = "matcher_sim", .root = "sim/matcher_sim.zig", .imports = &.{"matcher"}, .libc = false, .tiny = false, .step = "test-matcher-sim", .about = "The matcher's simulator's fixed seeds, scripted traces and planted faults" },
    // The helper's adapters: the decoders as the boundary reaches them, the report rings and
    // the journal's observer fed to the matcher, and the write hook over the delta store. It
    // links no C of its own: the boundary's comes with its module.
    .{ .name = "helper_adapters", .root = "src/helper/adapters/adapters.zig", .imports = &.{ "decoders", "boundary", "helper_daemon", "matcher", "storage", "io" }, .tiny = false, .step = "test-helper-adapters", .about = "The helper's adapters: decoders for the boundary, report rings and the observer into the matcher, and the write hook over the delta store" },
    // `silo-helper`'s runs: the prep boot, a computer's managed helper, the control socket served
    // to every connection, and the process's own path, libkrun, signals and pty.
    .{ .name = "helper_runner", .root = "src/helper/runner.zig", .imports = &.{ "io", "helper_daemon", "helper_adapters", "boundary", "decoders", "storage", "matcher", "signin" }, .tiny = false, .step = "test-helper-runner", .about = "silo-helper's runs: the prep boot, the managed helper against a stand-in libkrun, its control socket, boundary, storage and gvproxy" },
    // `silo-helper`, the helper's program: its command line and its three ways of running.
    .{ .name = "main_helper", .root = "src/main_helper.zig", .imports = &.{ "io", "helper_daemon", "helper_runner" }, .tiny = false, .step = "test-main-helper", .about = "silo-helper's command line: the guard, the prep boot and run" },
    .{ .name = "storage_sim", .root = "sim/storage_sim.zig", .imports = &.{"storage"}, .tiny = false, .step = "test-storage-sim", .about = "The storage's simulator's fixed seeds and planted faults" },
    .{ .name = "loop_sim", .root = "sim/loop_sim.zig", .imports = &.{ "engine", "io", "recorder", "receipts", "loop" }, .step = "test-loop-sim", .about = "The loop's simulator's fixed seeds and planted faults" },
    .{ .name = "helper_sim", .root = "sim/helper_sim.zig", .imports = &.{"helper_daemon"}, .tiny = false, .step = "test-helper-sim", .about = "The helper world's simulator: fixed seeds, every action fired, every planted fault caught" },
    // What the suites share; its own code is tested through them, and it holds no test.
    .{ .name = "support", .root = "test/support.zig", .imports = &.{ "engine", "io", "loop", "drivers", "client" }, .tested = false },
    .{ .name = "test_auth", .root = "test/auth_hostile.zig", .imports = &suite_imports, .header = true, .step = "test-auth", .about = "Every call is authenticated: hostile peers, frames and secrets" },
    .{ .name = "test_record_version", .root = "test/record_version_test.zig", .imports = &suite_imports, .header = true, .step = "test-record-version", .about = "Old records stay readable" },
    .{ .name = "test_record_reads", .root = "test/record_reads_test.zig", .imports = &suite_imports, .step = "test-record-reads", .about = "Reads of a record, its checkpoints and receipts, against a reading of the whole record" },
    .{ .name = "test_c_api", .root = "test/c_api_test.zig", .imports = &suite_imports, .header = true, .step = "test-c-api", .about = "The C interface: handles, buffers, leaks and clients in lockstep" },
    .{ .name = "test_engine", .root = "test/engine_test.zig", .imports = &suite_imports, .header = true, .step = "test-engine", .about = "The engine's loop: durability, replay, restart and the record" },
    .{ .name = "test_oom", .root = "test/oom_test.zig", .imports = &suite_imports, .step = "test-oom", .about = "Every allocation of every entry point that allocates, failed" },
    .{ .name = "test_server_oom", .root = "test/server_oom_test.zig", .imports = &suite_imports, .step = "test-server-oom", .about = "The server on its socket: every allocation of every step it takes, failed" },
    .{ .name = "test_fuzz", .root = "test/fuzz_test.zig", .imports = &suite_imports, .step = "test-fuzz", .about = "Every parser on its corpus, its limits and its round trips; with --fuzz, fuzzed" },
    .{ .name = "test_command", .root = "test/command_test.zig", .imports = &suite_imports, .silo_bin = true, .step = "test-command", .about = "The silo command against a live engine: every group, its JSON lines, its exit codes and its secrets" },
    .{ .name = "test_persistence", .root = "test/persistence_test.zig", .imports = &suite_imports, .step = "test-persistence", .about = "Secrets, the record and the data directory in the cases the simulators do not generate" },
    .{ .name = "test_record_stream", .root = "test/record_stream_test.zig", .imports = &(suite_imports ++ [_][]const u8{ "helper_runner", "helper_daemon", "storage", "matcher" }), .step = "test-record-stream", .about = "A helper's lines sent over record.sock to a live engine, and read back through its reads" },
    .{ .name = "e2e_engine", .root = "test/e2e_engine.zig", .imports = &.{ "engine", "io", "drivers", "recorder", "loop", "client", "support" }, .step = "test-e2e-engine", .about = "The test-only E2E engine harness: its command line, its commands and its lifecycle" },
    // What reads of a large record cost the engine: a program that measures, and holds no test.
    .{ .name = "bench", .root = "test/read_bench.zig", .imports = &suite_imports, .tested = false },
};

/// What the suites of `test/` import: every module of the engine.
const suite_imports = [_][]const u8{ "engine", "io", "drivers", "recorder", "receipts", "loop", "client", "silo_client", "command", "support" };

const LimitsProfile = enum { prod, tiny };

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
    // The limits the core's tables are built with: `prod`, or `tiny` so that a short run fills
    // every table, wraps the ring and evicts sessions.
    const limits_profile = b.option(LimitsProfile, "limits_profile", "Limits of the core's tables: prod (default) or tiny") orelse .prod;
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name holds this text") orelse &.{};
    // A step whose result is cached says no count: the check runs every step again, so that each
    // says how many tests it ran (`every-check-runs`).
    const rerun = b.option(bool, "rerun", "Run every test step again, even when its result is cached") orelse false;

    // The source check reads the tree where it is: its paths, for its own test.
    const paths = b.addOptions();
    paths.addOptionPathDirectory("src_dir", b.path("src"));
    paths.addOptionPathUntracked("engine_dir", b.path("."));
    paths.addOptionPathDirectory("planted_dir", b.path("check/planted"));
    // The C header as C reads it, so a test can hold its numbers and layouts against the library's.
    const header_mod = b.addTranslateC(.{
        .root_source_file = b.path("include/silo_client.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();

    // Where the boundary's libraries are: on macOS, Homebrew's, linked statically.
    const native: Native = .{
        .homebrew = b.option([]const u8, "homebrew", "Prefix that holds zstd and brotli on macOS (default /opt/homebrew)") orelse "/opt/homebrew",
        .tls = b.option([]const u8, "tls", "Prefix of OpenSSL on macOS (default <homebrew>/opt/openssl@3.6)"),
    };

    const made = makeModules(b, target, optimize, limits_profile, paths, header_mod, native);

    // `gvguard`, gvproxy's guard as a program of its own, and its path for the helper's tests.
    // Its module is gvproxy's file alone, so that the helper's module, which the tests import
    // with the path, is not part of it.
    const guard_mod = b.createModule(.{ .root_source_file = b.path("src/helper/daemon/gvproxy.zig"), .target = target, .optimize = optimize, .link_libc = true });
    guard_mod.addImport("io", moduleOf(made, "io"));
    const guard_main = b.createModule(.{ .root_source_file = b.path("src/helper/daemon/gvguard_main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    guard_main.addImport("helper_guard", guard_mod);
    const gvguard_exe = b.addExecutable(.{ .name = "gvguard", .root_module = guard_main });
    const gvguard = b.addOptions();
    gvguard.addOptionPath("path", gvguard_exe.getEmittedBin());
    moduleOf(made, "helper_daemon").addOptions("gvguard", gvguard);

    // The runner's tests start gvproxy under `gvguard` too. Its options hold the path under a
    // name of their own: two modules of one file would not build.
    const runner_guard = b.addOptions();
    runner_guard.addOptionPath("gvguard_path", gvguard_exe.getEmittedBin());
    moduleOf(made, "helper_runner").addOptions("runner_guard", runner_guard);

    // `silo`, the command, and its path for the suite that runs it as a program.
    const silo_exe = b.addExecutable(.{ .name = "silo", .root_module = moduleOf(made, "command") });
    const silo_bin = b.addOptions();
    silo_bin.addOptionPath("path", silo_exe.getEmittedBin());
    for (modules, made) |m, mod| {
        if (m.silo_bin) mod.addOptions("silo_bin", silo_bin);
    }

    // Tests: every module the table says runs its tests, each also a step of its own when it
    // has one.
    const test_step = b.step("test", "Run every test: the engine, its checks, the simulators' fixed seeds, OOM and fuzz corpora");
    for (modules, made) |m, mod| {
        if (!m.tested) continue;
        // A module with the boundary's C is tested as a module of its own, which also links
        // the compressors its tests make replies with: none of them ships.
        const root = if (m.native) tested: {
            const t_mod = b.createModule(.{ .root_source_file = b.path(m.root), .target = target, .optimize = optimize, .link_libc = m.libc });
            linkBoundary(b, t_mod, target, native, true);
            break :tested t_mod;
        } else mod;
        const t = b.addTest(.{ .root_module = root, .filters = test_filters });
        const run = b.addRunArtifact(t);
        run.has_side_effects = rerun;
        if (limits_profile == .prod or m.tiny) {
            test_step.dependOn(&run.step);
        }
        if (m.step) |name| b.step(name, m.about).dependOn(&run.step);
    }

    // The source check, over every file of `src/`, the planted files and the tree's tests.
    const check_exe = b.addExecutable(.{ .name = "source-check", .root_module = moduleOf(made, "source_check") });
    const run_check = b.addRunArtifact(check_exe);
    run_check.addDirectoryArg(b.path("src"));
    run_check.addDirectoryArg(b.path("."));
    run_check.addDirectoryArg(b.path("check/planted"));
    // It reads files a directory argument does not hash, `build.zig` and `test/` among them:
    // it runs every time.
    run_check.has_side_effects = true;
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("check"), b.path("sim"), b.path("test") },
        .check = true,
    });
    const check_step = b.step("check-source", "Read every file of src for refused forms, check every test runs, and check formatting");
    check_step.dependOn(&run_check.step);
    check_step.dependOn(&fmt.step);

    // The simulator of the core, over a range of seeds, with the limits of the build or `tiny`.
    const seed = b.option(u64, "seed", "First seed of the simulator (default 1)") orelse 1;
    const seeds = b.option(u64, "seeds", "Number of seeds the simulator runs (default 16)") orelse 16;
    const steps = b.option(u64, "steps", "Steps of each simulated history (default 20000)") orelse 20000;
    const sim_args = [_][]const u8{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{seeds}), b.fmt("{d}", .{steps}) };
    const sim_exe = b.addExecutable(.{ .name = "sim", .root_module = moduleOf(made, "sim") });
    const run_sim = b.addRunArtifact(sim_exe);
    run_sim.addArgs(&sim_args);
    b.step("sim", "Run the simulator over a range of seeds").dependOn(&run_sim.step);
    const engine_tiny = engineModule(b, target, optimize, .tiny);
    const sim_tiny_mod = b.createModule(.{
        .root_source_file = b.path("sim/sim.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "engine", .module = engine_tiny }},
    });
    const sim_tiny_exe = b.addExecutable(.{ .name = "sim-tiny", .root_module = sim_tiny_mod });
    const run_sim_tiny = b.addRunArtifact(sim_tiny_exe);
    run_sim_tiny.addArgs(&sim_args);
    b.step("sim-tiny", "Run the simulator with the tiny limits, which fill every table").dependOn(&run_sim_tiny.step);

    // The loop's simulator: every call of the scripted history, then random histories and the
    // secret's two values, over a range of seeds.
    const loop_sim_exe = b.addExecutable(.{ .name = "loop-sim", .root_module = moduleOf(made, "loop_sim") });
    const run_loop_sim = b.addRunArtifact(loop_sim_exe);
    const loop_steps = b.option(u64, "loop_steps", "Steps of each random history of the loop's simulator (default 2000)") orelse 2000;
    const stride = b.option(u64, "stride", "The loop's simulator strikes every stride-th call of its scripted history (default 1)") orelse 1;
    run_loop_sim.addArgs(&.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{@min(seeds, 4)}), b.fmt("{d}", .{loop_steps}), b.fmt("{d}", .{stride}) });
    b.step("loop-sim", "Run the loop's simulator: every call of its history struck, random histories, the secret's two values").dependOn(&run_loop_sim.step);

    // The matcher's simulator: the kernel ring, the disk source, the boundary and the matcher,
    // with two runs, one hostile, over a range of seeds, then every planted fault caught.
    const matcher_sim_exe = b.addExecutable(.{ .name = "matcher-sim", .root_module = moduleOf(made, "matcher_sim") });
    const run_matcher_sim = b.addRunArtifact(matcher_sim_exe);
    const matcher_steps = b.option(u64, "matcher_steps", "Steps of each history of the matcher's simulator (default 400)") orelse 400;
    run_matcher_sim.addArgs(&.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{@max(seeds, 64)}), b.fmt("{d}", .{matcher_steps}) });
    b.step("matcher-sim", "Run the matcher's simulator: MatcherRing's laws over a range of seeds, and every planted fault caught").dependOn(&run_matcher_sim.step);

    // The storage's simulator: the delta store, restores, forks and thinning on a simulated
    // machine, struck at every call by each crash and by a full volume, then every planted
    // fault caught.
    const storage_sim_exe = b.addExecutable(.{ .name = "storage-sim", .root_module = moduleOf(made, "storage_sim") });
    const run_storage_sim = b.addRunArtifact(storage_sim_exe);
    const storage_steps = b.option(u64, "storage_steps", "Steps of each random history of the storage's simulator (default 300)") orelse 300;
    run_storage_sim.addArgs(&.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{@max(seeds, 32)}), b.fmt("{d}", .{storage_steps}) });
    b.step("storage-sim", "Run the storage's simulator: every call struck by every crash and a full volume, random histories, and every planted fault caught").dependOn(&run_storage_sim.step);

    // The helper world's simulator: random histories with faults, each settled within its
    // number of steps and probed when it had no fault, then every planted fault caught.
    const helper_sim_exe = b.addExecutable(.{ .name = "helper-sim", .root_module = moduleOf(made, "helper_sim") });
    const run_helper_sim = b.addRunArtifact(helper_sim_exe);
    const helper_seeds = b.option(u64, "helper_seeds", "Seeds of the helper world's simulator (default 300)") orelse 300;
    const helper_steps = b.option(u64, "helper_steps", "Steps of each history of the helper world's simulator (default 400)") orelse 400;
    run_helper_sim.addArgs(&.{ b.fmt("{d}", .{seed}), b.fmt("{d}", .{helper_seeds}), b.fmt("{d}", .{helper_steps}) });
    b.step("helper-sim", "Run the helper world's simulator: random histories, settles, probes and planted faults").dependOn(&run_helper_sim.step);

    // Every simulator concurrently in one build graph.
    const sims_step = b.step("sims", "Run every simulator concurrently: core (prod and tiny), loop, matcher, storage and helper");
    sims_step.dependOn(&run_sim.step);
    sims_step.dependOn(&run_sim_tiny.step);
    sims_step.dependOn(&run_loop_sim.step);
    sims_step.dependOn(&run_matcher_sim.step);
    sims_step.dependOn(&run_storage_sim.step);
    sims_step.dependOn(&run_helper_sim.step);

    // `silo-engine`, the engine's program.
    const engine_exe = b.addExecutable(.{ .name = "silo-engine", .root_module = moduleOf(made, "main_engine") });
    b.installArtifact(engine_exe);

    // `silo-helper`, the helper of a computer, and gvproxy's guard as `--gvproxy-guard`.
    const helper_exe = b.addExecutable(.{ .name = "silo-helper", .root_module = moduleOf(made, "main_helper") });
    b.installArtifact(helper_exe);

    // `silo`, the command.
    b.installArtifact(silo_exe);

    // `libsilo_client`, the client's C interface, and its header.
    const lib = b.addLibrary(.{ .linkage = .static, .name = "silo_client", .root_module = moduleOf(made, "silo_client") });
    lib.installHeader(b.path("include/silo_client.h"), "silo_client.h");
    b.installArtifact(lib);

    // `silo-e2e-engine`, the engine with a mock driver for the Mac app's end-to-end tests. Only
    // its own step installs it: it is not a product, and `zig build` never installs it.
    const e2e_exe = b.addExecutable(.{ .name = "silo-e2e-engine", .root_module = moduleOf(made, "e2e_engine") });
    const install_e2e = b.addInstallArtifact(e2e_exe, .{});
    // `zig build test` compiles it, its `main` among it, and installs nothing.
    test_step.dependOn(&e2e_exe.step);
    b.step("e2e-engine", "Build the test-only E2E engine harness, the engine with a mock driver").dependOn(&install_e2e.step);

    // `bench`, which measures what reads of a large record cost the engine. `zig build test`
    // compiles it and runs nothing; `zig build bench -Dbench=reads -Dbench_n=20000` runs it.
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = moduleOf(made, "bench") });
    test_step.dependOn(&bench_exe.step);
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_mode = b.option([]const u8, "bench", "What `zig build bench` measures: reads, startup or vault (default reads)") orelse "reads";
    const bench_n = b.option(u64, "bench_n", "Lines of the record, scopes, or secrets `zig build bench` measures with (default 20000)") orelse 20000;
    run_bench.addArgs(&.{ bench_mode, b.fmt("{d}", .{bench_n}) });
    run_bench.has_side_effects = true;
    b.step("bench", "Measure what reads of a large record cost the engine: -Dbench=reads|startup|vault -Dbench_n=<lines|scopes|secrets>").dependOn(&run_bench.step);
}

/// The module of every row of `modules`, in its order.
fn makeModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    profile: LimitsProfile,
    paths: *std.Build.Step.Options,
    header: *std.Build.Module,
    native: Native,
) [modules.len]*std.Build.Module {
    var made: [modules.len]*std.Build.Module = undefined;
    for (modules, 0..) |m, i| {
        if (std.mem.eql(u8, m.name, "engine")) {
            made[i] = engineModule(b, target, optimize, profile);
            continue;
        }
        const mod = b.createModule(.{
            .root_source_file = b.path(m.root),
            .target = target,
            .optimize = optimize,
            .link_libc = m.libc,
        });
        for (m.imports) |name| {
            // A module imports only modules listed before it.
            const index = for (modules[0..i], 0..) |earlier, j| {
                if (std.mem.eql(u8, earlier.name, name)) break j;
            } else std.process.fatal("module {s} imports {s}, which the table does not list before it", .{ m.name, name });
            mod.addImport(name, made[index]);
        }
        if (m.header) mod.addImport("silo_client_h", header);
        if (m.native) linkBoundary(b, mod, target, native, false);
        if (std.mem.eql(u8, m.name, "source_check")) mod.addOptions("paths", paths);
        if (std.mem.eql(u8, m.name, "command")) {
            const info = b.addOptions();
            info.addOption([]const u8, "version", package.version);
            mod.addOptions("build_info", info);
        }
        made[i] = mod;
    }
    return made;
}

/// Where the boundary's C libraries are found.
const Native = struct {
    homebrew: []const u8,
    /// OpenSSL's prefix; null for Homebrew's `openssl@3.6`.
    tls: ?[]const u8,
};

/// Links the boundary's C into `mod`: its TLS glue over OpenSSL 3 and its decoders' glue over
/// zlib, zstd and brotli; with `tests`, also the compressors its tests make replies with, and
/// brotli's encoder they use. On macOS, OpenSSL, zstd and brotli are Homebrew's static archives
/// (`brew install openssl@3.6 zstd brotli`) and zlib the system's; elsewhere every one is the
/// system's (`libssl-dev libzstd-dev libbrotli-dev zlib1g-dev` on Debian and Ubuntu, which CI
/// installs).
fn linkBoundary(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, native: Native, tests: bool) void {
    const flags: []const []const u8 = &.{ "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror" };
    const shipped = [_][]const u8{ "src/helper/boundary/c/tlsglue.c", "src/helper/boundary/c/codec.c" };
    const glue: []const []const u8 = if (tests) &(shipped ++ [_][]const u8{"src/helper/boundary/c/test_codec.c"}) else &shipped;
    const brotli: []const []const u8 = if (tests) &.{ "brotlidec", "brotlienc", "brotlicommon" } else &.{ "brotlidec", "brotlicommon" };
    if (target.result.os.tag == .macos) {
        const tls = native.tls orelse b.pathJoin(&.{ native.homebrew, "opt", "openssl@3.6" });
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ tls, "include" }) });
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ native.homebrew, "include" }) });
        for (glue) |file| mod.addCSourceFile(.{ .file = b.path(file), .flags = flags });
        for ([_][]const u8{ "libssl.a", "libcrypto.a" }) |lib| mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ tls, "lib", lib }) });
        mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ native.homebrew, "lib", "libzstd.a" }) });
        for (brotli) |lib| {
            mod.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/lib{s}.a", .{ native.homebrew, lib }) });
        }
        // zlib is the SDK's. Zig searches the SDK on its own only for this Mac's own version: a
        // build for another, as the app's for its oldest macOS, is pointed at it here.
        if (!target.query.isNativeOs() and b.graph.host.result.os.tag == .macos) {
            if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
                mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "lib" }) });
            }
        }
        mod.linkSystemLibrary("z", .{});
    } else {
        for (glue) |file| mod.addCSourceFile(.{ .file = b.path(file), .flags = flags });
        for ([_][]const u8{ "ssl", "crypto", "zstd", "z" }) |lib| mod.linkSystemLibrary(lib, .{});
        for (brotli) |lib| mod.linkSystemLibrary(lib, .{});
    }
}

/// The engine's module, built with the limits of `profile`.
fn engineModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, profile: LimitsProfile) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(LimitsProfile, "limits_profile", profile);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addOptions("build_options", options);
    return mod;
}

fn moduleOf(made: [modules.len]*std.Build.Module, name: []const u8) *std.Build.Module {
    for (modules, made) |m, mod| {
        if (std.mem.eql(u8, m.name, name)) return mod;
    }
    std.process.fatal("no module {s} in the table", .{name});
}
