const builtin = @import("builtin");
const std = @import("std");
const ConnectionType = @import("connection.zig").ConnectionType;
const MonitorType = @import("monitor.zig").MonitorType;
const SamplerType = @import("sampler.zig").SamplerType;
const TerminalType = @import("terminal.zig").TerminalType;

comptime {
    _ = @import("cli.zig");
    _ = @import("cpu.zig");
    _ = @import("format.zig");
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
    _ = @import("screen.zig");
    _ = @import("service.zig");
    _ = @import("simulation_tests.zig");
    _ = @import("stdx.zig");
    _ = @import("terminal.zig");
    _ = @import("triedb.zig");
}

comptime {
    // The simulation tests use the sampler, the connection, the monitor and the terminal only with
    // the fake IO.
    // These lines make a Linux build compile them with `io_linux.IO` too.
    if (builtin.os.tag == .linux) {
        std.testing.refAllDecls(ConnectionType(@import("io_linux.zig").IO));
        std.testing.refAllDecls(MonitorType(@import("io_linux.zig").IO));
        std.testing.refAllDecls(SamplerType(@import("io_linux.zig").IO));
        std.testing.refAllDecls(TerminalType(@import("io_linux.zig").IO));
    }
}

comptime {
    // Only `zig build simulator` runs the simulator's `main`.
    // This line makes the tests compile it.
    std.testing.refAllDecls(@import("simulator.zig"));
}
