const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        // This matches the CPU Monad targets (`scripts/build-binaries` in monad-bft).
        .cpu_arch = .x86_64,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.haswell },
        // This is the only system Monad ships for (`debian/` in monad-bft).
        .os_tag = .linux,
        // This is the kernel of Ubuntu 24.04, which Monad supports (`a816ed0d6` in monad-services).
        .os_version_min = .{ .semver = .{ .major = 6, .minor = 8, .patch = 0 } },
        // This means no libc.
        .abi = .none,
    });

    const montop = b.addExecutable(.{
        .name = "montop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            // This keeps assertions and safety checks on.
            .optimize = .ReleaseSafe,
            // This removes thread-safety overhead.
            .single_threaded = true,
            .link_libc = false,
        }),
    });
    addBuildZon(b, montop.root_module);
    // This compresses the debug info to save space.
    montop.compress_debug_sections = .zlib;
    b.installArtifact(montop);

    const run = b.step("run", "Run montop");
    run.dependOn(&b.addRunArtifact(montop).step);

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

    const unit_tests = b.addTest(.{
        .name = "unit_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/unit_tests.zig"),
            // This makes the tests run where the build runs.
            .target = b.graph.host,
            // This keeps the tests on one thread, so on Linux another thread is an io_uring worker.
            .single_threaded = true,
        }),
    });
    addBuildZon(b, unit_tests.root_module);
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // This builds the same tests for Linux, where the tests in `src/io_linux.zig` run.
    // It installs `zig-out/test/unit_tests_linux` and does not run it.
    const linux_test_arch = b.option(
        enum { x86_64, aarch64 },
        "linux-test-arch",
        "Build the Linux tests for this CPU, like aarch64 for an Arm container (default x86_64)",
    ) orelse .x86_64;
    const linux_tests = b.addTest(.{
        .name = "unit_tests_linux",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/unit_tests.zig"),
            .target = switch (linux_test_arch) {
                .x86_64 => target,
                .aarch64 => b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux }),
            },
            // This keeps the tests on one thread, as above.
            .single_threaded = true,
        }),
    });
    addBuildZon(b, linux_tests.root_module);
    const install_linux_tests = b.addInstallArtifact(linux_tests, .{
        .dest_dir = .{ .override = .{ .custom = "test" } },
    });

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
    b.step("simulator", "Run the simulator on one seed").dependOn(&run_simulator.step);

    const @"test" = b.step("test", "Run the tests and build them for Linux");
    @"test".dependOn(&run_tidy.step);
    @"test".dependOn(&run_unit_tests.step);
    @"test".dependOn(&install_linux_tests.step);
}

/// This lets the code read the version in `build.zig.zon`, so `src/` has no copy of it.
fn addBuildZon(b: *std.Build, module: *std.Build.Module) void {
    module.addAnonymousImport("build_zon", .{ .root_source_file = b.path("build.zig.zon") });
}
