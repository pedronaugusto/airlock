const std = @import("std");

/// What a project that depends on airlock builds: the `airlock` module, pure Zig
/// over `std` and aegis, with nothing to link and no build options, so nothing
/// a consumer has to match.
/// The seam in front of its raw calls is a module of its own that only airlock
/// and `airlock.testing` import, so neither exports it. `airlock.testing` is
/// made by `testing`, on the shakedown the project's build gives it.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The module a dependent imports as `airlock`, declared where every reader of this file
    // finds it.
    wire(b, b.addModule("airlock", .{ .root_source_file = b.path("src/airlock.zig"), .target = target, .optimize = optimize }), target, optimize);
}

/// airlock's development: its tests, example and benchmarks under preflight's
/// gate. The tests run on `airlock.testing` over shakedown, a dev dependency,
/// as a project's tests are. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency("airlock", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const module = package.module("airlock");
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    const seam = testing(package, shakedown.module("shakedown"));

    //=====================================================================
    // Tests, on `airlock.testing`. Production airlock imports nothing of
    // ours; shakedown is the seam's, which the build that asks for it gives.
    //=====================================================================

    const tests = b.addTest(.{
        .name = "airlock-tests",
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "seam", .module = module.import_table.get("seam").? }},
        }),
    });
    tests.root_module.addImport("aegis", aegisModule(p, target, optimize));
    tests.root_module.addImport("airlock.testing", seam);
    tests.root_module.addImport("shakedown", shakedown.module("shakedown"));

    const test_step = b.step("test", "Run the tests, the example and benchmark startup");
    const unit_run = b.addRunArtifact(tests);
    test_step.dependOn(&unit_run.step);
    // The suite alone: what the hardened profile fuzzes and runs under
    // ThreadSanitizer.
    b.step("unit", "Run the airlock suite alone").dependOn(&unit_run.step);

    const check_step = b.step("check", "Compile the tests and the example without running them");
    check_step.dependOn(&tests.step);

    //=====================================================================
    // Example: built AND run against the module a consumer gets.
    // examples/usage.zig is also README.md's Usage block (zig build docs --
    // usage), so the snippet a reader copies is code CI executes.
    //=====================================================================

    const example = b.addExecutable(.{
        .name = "usage",
        .root_module = b.createModule(.{
            .root_source_file = p.path("examples/usage.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "airlock", .module = module }},
        }),
    });
    const example_run = b.addRunArtifact(example);
    example_run.setCwd(p.path("."));
    const examples_step = b.step("examples", "Build and run the examples");
    examples_step.dependOn(&example_run.step);
    test_step.dependOn(examples_step);
    check_step.dependOn(&example.step);
    const quickstart = b.addExecutable(.{
        .name = "quickstart",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/quickstart.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "airlock", .module = module }} }),
    });
    const run_quickstart = b.addRunArtifact(quickstart);
    run_quickstart.setCwd(b.tmpPath());
    run_quickstart.expectExitCode(0);
    examples_step.dependOn(&run_quickstart.step);
    check_step.dependOn(&quickstart.step);

    // A project's test of its own code over the seam, built as its build makes it.
    const seam_example = b.addTest(.{
        .name = "seam-example",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/seam.zig"), .target = target, .optimize = optimize, .imports = &.{
            .{ .name = "airlock", .module = module },
            .{ .name = "airlock.testing", .module = seam },
            .{ .name = "shakedown", .module = shakedown.module("shakedown") },
        } }),
    });
    examples_step.dependOn(&b.addRunArtifact(seam_example).step);
    check_step.dependOn(&seam_example.step);

    b.getInstallStep().dependOn(check_step);

    //=====================================================================
    // The gate and the benchmarks. `bay bench` times bench/main.zig in ReleaseFast
    // by hand; CI invokes `--smoke`, which returns without measuring rows.
    //=====================================================================

    // A project that depends on airlock by path, with the packages its
    // manifest names: the build a consumer gets.
    tools.preflight.addConsumerCheck(b, p, .{
        .package = "airlock",
        .program = p.path("ci/consumer.zig"),
    });
    tools.preflight.addCi(b, p, .{
        .tests = test_step,
        // The release tier runs the suite with safety on, fuzzes its
        // properties and runs it under ThreadSanitizer.
        .hardened = .{ .fuzz_step = "unit", .tsan_step = "unit" },
        .bench = .{
            .programs = &.{
                .{ .name = "airlock-bench", .source = "bench/main.zig" },
                .{ .name = "airlock-macos-batch", .source = "bench/macos_batch.zig" },
            },
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
        },
    });
}

/// The test seam for a project's tests: the module `airlock.testing`, for
/// `airlock`'s dependency in that project's build, on `shakedown`, the
/// project's own, so that a test binary links one shakedown.
///
///     const airlock_build = @import("airlock"); // at the top of the build.zig
///
///     const airlock = b.dependency("airlock", .{ .target = target, .optimize = optimize });
///     const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
///     const seam = airlock_build.testing(airlock, shakedown.module("shakedown"));
///     tests.root_module.addImport("airlock.testing", seam);
///     tests.root_module.addImport("shakedown", shakedown.module("shakedown"));
pub fn testing(airlock: *std.Build.Dependency, shakedown: *std.Build.Module) *std.Build.Module {
    return seamModule(airlock.builder, airlock.module("airlock"), shakedown);
}

/// `airlock` and the seam module it imports, built for `target` and
/// `optimize`.
fn airlockModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = b.path("src/airlock.zig"), .target = target, .optimize = optimize });
    wire(b, module, target, optimize);
    return module;
}

/// The airlock module's imports: its seam, a module of its own, and aegis.
fn wire(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    const seam = b.createModule(.{
        .root_source_file = b.path("src/seam.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("seam", seam);
    module.addImport("aegis", aegisModule(b, target, optimize));
}

/// aegis, from which airlock takes ids for the volume and device numbers, typed
/// indices for a batch's slots, owners for what it opens, units of time and the
/// always-on contracts.
fn aegisModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    return b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
}

/// `airlock.testing` over `airlock`'s own seam: the hook it builds is the
/// one that `airlock`'s raw calls look for.
fn seamModule(b: *std.Build, airlock: *std.Build.Module, shakedown: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/testing.zig"),
        .target = airlock.resolved_target,
        .optimize = airlock.optimize,
        .imports = &.{
            .{ .name = "seam", .module = airlock.import_table.get("seam").? },
            .{ .name = "aegis", .module = airlock.import_table.get("aegis").? },
            .{ .name = "shakedown", .module = shakedown },
        },
    });
}

/// airlock and its seam again, in the mode a benchmark builds in: an
/// imported module keeps its own mode, so a ReleaseFast benchmark over the
/// Debug module would time the Debug module. `b` is the development build.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const p = b.dependency("airlock", .{ .target = target, .optimize = optimize }).builder;
    const airlock = airlockModule(p, target, optimize);
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "airlock", .module = airlock },
        .{ .name = "airlock.testing", .module = seamModule(p, airlock, shakedown.module("shakedown")) },
    }) catch @panic("OOM");
}
