const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        // This matches the CPU Monad targets.
        .cpu_arch = .x86_64,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.haswell },
        // This is the only system Monad runs on.
        .os_tag = .linux,
        // This is the oldest kernel Monad supports.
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
            // This removes the libc dependency.
            .link_libc = false,
        }),
    });
    // This compresses the debug info to save space.
    montop.compress_debug_sections = .zlib;
    b.installArtifact(montop);

    const run = b.step("run", "Run montop");
    run.dependOn(&b.addRunArtifact(montop).step);
}
