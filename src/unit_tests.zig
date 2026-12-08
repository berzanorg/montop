const builtin = @import("builtin");
const std = @import("std");
const SamplerType = @import("sampler.zig").SamplerType;

comptime {
    _ = @import("cli.zig");
    _ = @import("cpu.zig");
    _ = @import("history.zig");
    _ = @import("io.zig");
    _ = @import("io_linux.zig");
    _ = @import("io_simulated.zig");
    _ = @import("json.zig");
    _ = @import("memory.zig");
    _ = @import("metrics.zig");
    _ = @import("network.zig");
    _ = @import("node.zig");
    _ = @import("report.zig");
    _ = @import("service.zig");
    _ = @import("stdx.zig");
    _ = @import("triedb.zig");
}

comptime {
    // Zig analyzes only the code that something uses.
    // So these lines compile the sampler and the simulator.
    std.testing.refAllDecls(SamplerType(@import("io_simulated.zig").IO));
    std.testing.refAllDecls(@import("simulator.zig"));
    std.testing.refAllDecls(@import("simulator.zig").Simulator);
    // Only a Linux build analyzes the bodies in `io_linux.zig`.
    if (builtin.os.tag == .linux) std.testing.refAllDecls(SamplerType(@import("io_linux.zig").IO));
}
