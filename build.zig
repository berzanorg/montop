const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = resolveTarget(b);
    addMontopSteps(b, target);
    addTestStep(b);
    addInstallTestsStep(b, target);
    addSimulatorStep(b);
}

fn resolveTarget(b: *std.Build) std.Build.ResolvedTarget {
    const cpu = b.option(
        enum { x86_64, aarch64 },
        "target",
        "Build for this CPU (default: x86_64)",
    ) orelse .x86_64;
    return b.resolveTargetQuery(.{
        .cpu_arch = switch (cpu) {
            .x86_64 => .x86_64,
            .aarch64 => .aarch64,
        },
        .cpu_model = switch (cpu) {
            // This matches the CPU Monad targets (`scripts/build-binaries` in monad-bft).
            .x86_64 => .{ .explicit = &std.Target.x86.cpu.haswell },
            .aarch64 => .baseline,
        },
        // This is the only system Monad ships for (`debian/` in monad-bft).
        .os_tag = .linux,
        // This is the kernel of Ubuntu 24.04, which Monad supports (`a816ed0d6` in monad-services).
        .os_version_min = .{ .semver = .{ .major = 6, .minor = 8, .patch = 0 } },
        // This means no libc.
        .abi = .none,
    });
}

fn addMontopSteps(b: *std.Build, target: std.Build.ResolvedTarget) void {
    const montop = b.addExecutable(.{
        .name = "montop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            // This keeps assertions and safety checks on.
            .optimize = .ReleaseSafe,
            // This removes thread-safety overhead.
            .single_threaded = true,
        }),
    });
    addBuildZon(b, montop.root_module);
    // This compresses the debug info to save space.
    montop.compress_debug_sections = .zlib;
    b.installArtifact(montop);

    b.step("run", "Run montop").dependOn(&b.addRunArtifact(montop).step);
}

fn addTestStep(b: *std.Build) void {
    const tidy = b.addTest(.{
        .name = "tidy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tidy.zig"),
            // This makes tidy run where the build runs.
            .target = b.graph.host,
        }),
    });
    const run_tidy = b.addRunArtifact(tidy);
    run_tidy.setCwd(b.path("."));
    // This ignores the cache on every tidy run.
    run_tidy.has_side_effects = true;

    const step = b.step("test", "Run unit tests, simulations, and tidy");
    step.dependOn(&run_tidy.step);
    step.dependOn(&b.addRunArtifact(addUnitTests(b, b.graph.host)).step);
}

fn addInstallTestsStep(b: *std.Build, target: std.Build.ResolvedTarget) void {
    const integration_tests = b.addTest(.{
        .name = "integration_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/integration_tests.zig"),
            .target = target,
        }),
    });

    const step = b.step("install-tests", "Install all the tests and montop");
    step.dependOn(b.getInstallStep());
    step.dependOn(&b.addInstallArtifact(addUnitTests(b, target), .{}).step);
    step.dependOn(&b.addInstallArtifact(integration_tests, .{}).step);
}

fn addSimulatorStep(b: *std.Build) void {
    const simulator = b.addExecutable(.{
        .name = "simulator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/simulator.zig"),
            .target = b.graph.host,
            // This keeps assertions on and speeds up long runs.
            .optimize = .ReleaseSafe,
            // This removes thread-safety overhead.
            .single_threaded = true,
        }),
    });
    addBuildZon(b, simulator.root_module);
    const run_simulator = b.addRunArtifact(simulator);
    run_simulator.addPassthruArgs();

    b.step("simulator", "Run the simulator").dependOn(&run_simulator.step);
}

fn addUnitTests(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const unit_tests = b.addTest(.{
        .name = "unit_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/unit_tests.zig"),
            .target = target,
            // This keeps the tests on one thread, so on Linux another thread is an io_uring worker.
            .single_threaded = true,
        }),
    });
    addBuildZon(b, unit_tests.root_module);
    return unit_tests;
}

/// This lets the code read the version in `build.zig.zon`, so `src/` has no copy of it.
fn addBuildZon(b: *std.Build, module: *std.Build.Module) void {
    module.addAnonymousImport("build_zon", .{ .root_source_file = b.path("build.zig.zon") });
}
