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
        }),
    });
    addBuildZon(b, unit_tests.root_module);
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const @"test" = b.step("test", "Run all tests");
    @"test".dependOn(&run_tidy.step);
    @"test".dependOn(&run_unit_tests.step);
}

/// This lets the code read the version in `build.zig.zon`, so `src/` has no copy of it.
fn addBuildZon(b: *std.Build, module: *std.Build.Module) void {
    module.addAnonymousImport("build_zon", .{ .root_source_file = b.path("build.zig.zon") });
}
