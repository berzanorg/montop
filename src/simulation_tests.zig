//! This holds the simulation tests.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const triedb = @import("triedb.zig");
const network = @import("network.zig");
const io_simulated = @import("io_simulated.zig");
const IO = io_simulated.IO;
const FakeFile = io_simulated.FakeFile;
const FakeCpuidLeaf = io_simulated.FakeCpuidLeaf;
const FakeServer = io_simulated.FakeServer;
const FakeTerminal = io_simulated.FakeTerminal;
const TerminalCall = io_simulated.TerminalCall;
const DeviceNumber = @import("io.zig").DeviceNumber;
const Dimensions = @import("io.zig").Dimensions;
const Operation = @import("io.zig").Operation;
const hwmon_count_max = @import("sampler.zig").hwmon_count_max;
const cgroup_cpuset_cpus_size_max = @import("sampler.zig").cgroup_cpuset_cpus_size_max;
const cgroup_memory_stat_size_max = @import("sampler.zig").cgroup_memory_stat_size_max;
const cgroup_open_try_count_max = @import("sampler.zig").cgroup_open_try_count_max;
const cgroup_system_slice_path = @import("sampler.zig").cgroup_system_slice_path;
const CgroupFileKind = @import("sampler.zig").CgroupFileKind;
const service = @import("service.zig");
const Unit = service.Unit;
const Sample = @import("history.zig").Sample;
const UnitReading = @import("history.zig").UnitReading;
const metrics = @import("metrics.zig");
const json = @import("json.zig");
const Report = @import("report.zig").Report;
const Exit = @import("monitor.zig").Exit;
const Monitor = @import("monitor.zig").MonitorType(IO);
const Screen = @import("screen.zig").Screen;
const frame_size_max = @import("screen.zig").frame_size_max;
const Sampler = @import("sampler.zig").SamplerType(IO);
const Connection = @import("connection.zig").ConnectionType(IO);
const receive_count_max = @import("connection.zig").receive_count_max;
const Terminal = @import("terminal.zig").TerminalType(IO);
const Action = @import("terminal.zig").Action;
const Simulator = @import("simulator.zig").Simulator;
const Coverage = @import("simulator.zig").Coverage;
const MonitorHarness = @import("simulator.zig").MonitorHarness;
const metrics_body = @import("simulator.zig").metrics_body;
const metrics_response_text = @import("simulator.zig").metrics_response_text;
const response_text_not_found = @import("simulator.zig").response_text_not_found;
const Command = @import("simulator.zig").Command;
const proc_stat_slot = @import("simulator.zig").proc_stat_slot;
const testing = std.testing;

/// Together the seeds reach every case that `Simulator.step` counts.
const seeds = [_]u64{ 1, 2, 3, 4, 9, 10, 11, 12 };

/// This is enough ticks for a file to go and come back in some seed.
const tick_count = 400;

test "Simulator.step" {
    var coverage: Coverage = .{};
    for (seeds) |seed| {
        var simulator: Simulator = undefined;
        simulator.init(seed);
        defer simulator.deinit();
        errdefer std.debug.print("seed {d} failed\n", .{seed});
        for (0..tick_count) |_| try simulator.step();
        inline for (comptime std.meta.fieldNames(Coverage)) |name| {
            @field(coverage, name) += @field(simulator.coverage, name);
        }
    }
    inline for (comptime std.meta.fieldNames(Coverage)) |name| {
        try testing.expect(@field(coverage, name) > 0);
    }
}

test "Simulator.calculateExpectedProcStat" {
    var simulator: Simulator = undefined;
    simulator.init(1);
    defer simulator.deinit();
    const text = simulator.text_buffer[0..simulator.text_size_uncut];
    const parsed = cpu.parseProcStat(text).?;
    // The text keeps the old count of CPU 0's `user` field.
    simulator.cpu_fields[0][0] += 1;
    // A whole text gives the machine's counts.
    const whole = simulator.calculateExpectedProcStat(text).?;
    try testing.expectEqual(parsed.time_ticks_busy + 1, whole.time_ticks_busy);
    try testing.expectEqual(parsed.time_ticks_total + 1, whole.time_ticks_total);
    try testing.expectEqual(parsed.cpu_time_ticks_busy[0].? + 1, whole.cpu_time_ticks_busy[0].?);
    // A text 1 byte short lacks only the last newline, so it gives the parser's value.
    try testing.expectEqual(parsed, simulator.calculateExpectedProcStat(text[0 .. text.len - 1]));
}

/// This runs ticks and waits until the history is full, so the last tick queues the line.
fn testFillHistory(harness: *MonitorHarness) !void {
    const monitor = &harness.monitor;
    for (1..constants.sample_count_max) |_| {
        try testing.expectEqual(null, monitor.tick());
        try testing.expectEqual(null, monitor.wait());
    }
    try testing.expectEqual(null, monitor.tick());
    try testing.expect(monitor.line == .writing);
    try testing.expectEqualStrings("", harness.stdout.buffered());
}

const dimensions_min: Dimensions = .{
    .row_count = constants.area_row_count_min,
    .column_count = constants.area_column_count_min,
};

fn testInitScreen(
    harness: *MonitorHarness,
    dimensions: Dimensions,
    options: io_simulated.Options,
) !void {
    const terminal: FakeTerminal = .{ .termios = termios_cooked, .dimensions = dimensions };
    try harness.initScreen(&.{}, terminal, options);
    harness.terminal_output.end = 0;
}

fn takeTerminalOutput(harness: *MonitorHarness) []const u8 {
    const output = harness.terminal_output.buffered();
    harness.terminal_output.end = 0;
    return output;
}

test "MonitorHarness.deinit when requests are queued" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1 });
    defer harness.deinit();

    // The last tick connects, so the send and the line wait in the queue for the deinit.
    try testFillHistory(&harness);
}

test "MonitorHarness.deinit when a frame is writing" {
    var harness: MonitorHarness = undefined;
    try testInitScreen(&harness, dimensions_min, .{ .seed = 1, .terminal_write_slow = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;
    monitor.io.options.write_short = .always;

    try testing.expectEqual(null, monitor.tick());
    try testing.expectEqual(null, monitor.wait());
    try testing.expectEqual(null, monitor.tick());
    try testing.expect(monitor.terminal.frame == .writing);
}

test "Command.fromArguments" {
    // This is the number of ticks in one simulated day.
    const tick_count_default = 864_000;
    const cases = [_]struct { arguments: []const [*:0]const u8, tick_count: u32, seed: ?u64 }{
        .{ .arguments = &.{}, .tick_count = tick_count_default, .seed = null },
        .{ .arguments = &.{"--ticks=1"}, .tick_count = 1, .seed = null },
        .{ .arguments = &.{"--ticks=4294967295"}, .tick_count = 4294967295, .seed = null },
        .{ .arguments = &.{"--seed=0"}, .tick_count = tick_count_default, .seed = 0 },
        .{
            .arguments = &.{ "--seed=18446744073709551615", "--ticks=2" },
            .tick_count = 2,
            .seed = 18446744073709551615,
        },
        .{ .arguments = &.{ "--ticks=2", "--seed=0" }, .tick_count = 2, .seed = 0 },
    };
    for (cases) |case| {
        const command: Command = .{
            .run = .{ .tick_count = case.tick_count, .seed = case.seed },
        };
        try testing.expectEqualDeep(command, Command.fromArguments(case.arguments));
    }
}

test "Command.fromArguments when an argument is unexpected" {
    const cases = [_]struct { arguments: []const [*:0]const u8, argument: []const u8 }{
        .{ .arguments = &.{""}, .argument = "" },
        .{ .arguments = &.{"-"}, .argument = "-" },
        .{ .arguments = &.{"--tick=1"}, .argument = "--tick=1" },
        .{ .arguments = &.{"--ticksx=1"}, .argument = "--ticksx=1" },
        .{ .arguments = &.{"--see=1"}, .argument = "--see=1" },
        .{ .arguments = &.{"--seeds=1"}, .argument = "--seeds=1" },
        .{ .arguments = &.{"seed=1"}, .argument = "seed=1" },
        .{ .arguments = &.{ "--ticks=1", "--days=1" }, .argument = "--days=1" },
        .{ .arguments = &.{ "--days=1", "--ticks=0" }, .argument = "--days=1" },
    };
    for (cases) |case| {
        const command: Command = .{ .invalid = .{
            .reason = .unexpected_argument,
            .argument = case.argument,
        } };
        try testing.expectEqualDeep(command, Command.fromArguments(case.arguments));
    }
}

test "Command.fromArguments when an argument is duplicated" {
    const cases = [_]struct { arguments: []const [*:0]const u8, argument: []const u8 }{
        .{ .arguments = &.{ "--ticks=1", "--ticks=2" }, .argument = "--ticks=2" },
        .{ .arguments = &.{ "--seed=1", "--ticks=1", "--seed=1" }, .argument = "--seed=1" },
        .{ .arguments = &.{ "--ticks=1", "--ticks=0" }, .argument = "--ticks=0" },
        .{ .arguments = &.{ "--seed=0", "--seed=0" }, .argument = "--seed=0" },
    };
    for (cases) |case| {
        const command: Command = .{ .invalid = .{
            .reason = .duplicate_argument,
            .argument = case.argument,
        } };
        try testing.expectEqualDeep(command, Command.fromArguments(case.arguments));
    }
}

test "Command.fromArguments when the tick count is bad" {
    for ([_][*:0]const u8{
        "--ticks=0",
        "--ticks=4294967296",
        "--ticks",
        "--ticks=",
        "--ticks=01",
        "--ticks=+1",
        "--ticks=-1",
        "--ticks=1_000",
        "--ticks=1=1",
    }) |argument| {
        const command: Command = .{ .invalid = .{
            .reason = .bad_tick_count,
            .argument = std.mem.span(argument),
        } };
        try testing.expectEqualDeep(command, Command.fromArguments(&.{argument}));
    }
}

test "Command.fromArguments when the seed is bad" {
    for ([_][*:0]const u8{
        "--seed=18446744073709551616",
        "--seed",
        "--seed=",
        "--seed=00",
        "--seed=+1",
        "--seed=-1",
        "--seed=1=1",
        "--seed=0x1",
    }) |argument| {
        const command: Command = .{ .invalid = .{
            .reason = .bad_seed,
            .argument = std.mem.span(argument),
        } };
        try testing.expectEqualDeep(command, Command.fromArguments(&.{argument}));
    }
}

/// This runs the sampler on the fake kernel, both kept at one address.
const SamplerHarness = struct {
    io: IO,
    sampler: Sampler,

    fn init(harness: *SamplerHarness, files: []const FakeFile, options: struct {
        io: io_simulated.Options = .{ .seed = 1 },
        cpuid_leaves: []const FakeCpuidLeaf = &.{},
    }) void {
        harness.io = IO.init(files, options.io);
        harness.io.cpuid_leaves = options.cpuid_leaves;
        harness.sampler.init(&harness.io);
    }

    fn deinit(harness: *SamplerHarness) void {
        harness.finish();
        harness.sampler.deinit(&harness.io);
        harness.io.deinit();
    }

    fn sample(harness: *SamplerHarness) Sample {
        harness.sampler.queue(&harness.io);
        harness.io.submit();
        harness.drain();
        return harness.sampler.sample(harness.io.readClockMs());
    }

    fn drain(harness: *SamplerHarness) void {
        var completion_count: u32 = 0;
        while (harness.io.take()) |completion| : (completion_count += 1) {
            // Each file and the inotify instance have at most one read pending.
            assert(completion_count <= harness.sampler.files.len);
            harness.sampler.complete(&harness.io, completion);
        }
    }

    /// Only the read of the inotify instance can stay pending, as it waits for an event.
    /// Then `Sampler.deinit` can close the files.
    fn finish(harness: *SamplerHarness) void {
        const io = &harness.io;
        // These are the faults that delay a read.
        io.options.read_slow = .never;
        io.options.submit_partial = .never;
        io.options.wait_early = .never;
        // A slow read is done at most 2 ticks after the kernel takes it.
        // Each wait takes a completion or a tick.
        // So `files.len + 2` waits are enough.
        for (0..harness.sampler.files.len + 2) |_| {
            io.submitAndWait(constants.tick_ms);
            harness.drain();
            if (std.mem.allEqual(bool, io.slots_pending.getPtrConst(.file_read), false)) return;
        }
        unreachable;
    }
};

const proc_stat_text =
    \\cpu  1 2 3 4 5 6 7 8 9 10
    \\cpu0 1 2 3 4 5 6 7 8 9 10
    \\intr 0
    \\
;
const proc_stat_text_later =
    \\cpu  2 2 3 9 5 6 7 8 9 10
    \\cpu0 2 2 3 9 5 6 7 8 9 10
    \\intr 0
    \\
;

const proc_stat = cpu.parseProcStat(proc_stat_text).?;
const proc_stat_later = cpu.parseProcStat(proc_stat_text_later).?;

const cpu_pressure_text =
    \\some avg10=0.00 avg60=0.00 avg300=0.00 total=1000
    \\full avg10=0.00 avg60=0.00 avg300=0.00 total=0
    \\
;
const cpu_pressure_text_later =
    \\some avg10=0.00 avg60=0.00 avg300=0.00 total=1500
    \\full avg10=0.00 avg60=0.00 avg300=0.00 total=0
    \\
;

/// This makes a `/proc/meminfo` text with only the lines that the parser needs.
fn buildMeminfoText(comptime mem_free_kib: u64) []const u8 {
    return std.fmt.comptimePrint(
        \\MemTotal:       31491200 kB
        \\MemFree:        {d:>8} kB
        \\Buffers:        14252880 kB
        \\Cached:          2924984 kB
        \\SwapTotal:      32161788 kB
        \\SwapFree:       28420740 kB
        \\Shmem:            253940 kB
        \\SReclaimable:    2838548 kB
        \\Hugetlb:         8388608 kB
        \\
    , .{mem_free_kib});
}

const meminfo_text = buildMeminfoText(261896);

/// Its contents only show that the node exists.
const triedb_device_file: FakeFile = .{
    .path = "/dev/triedb",
    .contents = "",
    .device_number = .{ .major = 259, .minor = 3 },
};

/// This is the `stat` of `triedb_device_file`.
const disk_stat_path = "/sys/dev/block/259:3/stat";

const disk_stat_text = "100 0 800 30 20 0 160 40 0 50 70 0 0 0 0 0 0\n";
const disk_stat_text_later = "200 0 1600 60 40 0 320 80 0 90 140 0 0 0 0 0 0\n";

const disk_stat = triedb.parseDiskStat(disk_stat_text).?;
const disk_stat_later = triedb.parseDiskStat(disk_stat_text_later).?;

fn buildRouteLineDefault(comptime interface_name: []const u8) []const u8 {
    return interface_name ++ "\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0";
}

const route_line_local = "enp4s0\t0001A8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0";

const route_text = network.buildRouteText(&.{buildRouteLineDefault("enp4s0")});

const route_text_no_default = network.buildRouteText(&.{route_line_local});

const route_text_cut = text: {
    var lines: [30][]const u8 = @splat(route_line_local);
    lines[0] = buildRouteLineDefault("enp4s0");
    break :text network.buildRouteText(&lines);
};

comptime {
    // One more 128-byte line would fill the page, so Linux drops it (`fs/seq_file.c`).
    assert(route_text_cut.len + 128 == network.route_size_max);
}

const net_dev_header = "Inter-|   Receive  |  Transmit\n face |bytes    packets errs\n";
const net_dev_line_lo = "    lo: 100 2 0 0 0 0 0 0 100 2 0 0 0 0 0 0\n";
const net_dev_line = "enp4s0: 1000 10 1 2 0 0 0 0 2000 20 3 4 0 0 0 0\n";
const net_dev_line_later = "enp4s0: 1500 15 1 2 0 0 0 0 2600 26 3 4 0 0 0 0\n";
const net_dev_text = net_dev_header ++ net_dev_line_lo ++ net_dev_line;
const net_dev_text_later = net_dev_header ++ net_dev_line_lo ++ net_dev_line_later;

const link_stats = network.parseNetDev(.{
    .text = net_dev_text,
    .interface_name = "enp4s0",
}).?;
const link_stats_later = network.parseNetDev(.{
    .text = net_dev_text_later,
    .interface_name = "enp4s0",
}).?;

const snmp_text = network.buildSnmpText("3108930759 1 0 267 0 0 0 0 0");
const snmp_text_later = network.buildSnmpText("3108980698 1 7 267 0 0 0 0 0");

fn buildCpuidLeaves(leaf_max: u32, brand: []const u8) [4]FakeCpuidLeaf {
    assert(brand.len <= cpu.brand_size_max);
    var text: [cpu.brand_size_max]u8 = @splat(0);
    @memcpy(text[0..brand.len], brand);
    var leaves: [4]FakeCpuidLeaf = undefined;
    leaves[0] = .{
        .leaf = 0x80000000,
        .registers = .{ .eax = leaf_max, .ebx = 0, .ecx = 0, .edx = 0 },
    };
    for (leaves[1..], 0..) |*leaf, index| {
        const bytes = text[index * 16 ..][0..16];
        leaf.* = .{
            .leaf = 0x80000002 + @as(u32, @intCast(index)),
            .registers = .{
                .eax = std.mem.readInt(u32, bytes[0..4], .little),
                .ebx = std.mem.readInt(u32, bytes[4..8], .little),
                .ecx = std.mem.readInt(u32, bytes[8..12], .little),
                .edx = std.mem.readInt(u32, bytes[12..16], .little),
            },
        };
    }
    return leaves;
}

test "Sampler.init" {
    const brand = "AMD Ryzen 9 9955HX 16-Core Processor";
    const spaces: [cpu.brand_size_max]u8 = @splat(' ');
    // Its model is only its last byte, so the case fails if the sampler loses that byte.
    const brand_last: [cpu.brand_size_max]u8 = "AMD".* ++ spaces[4..].* ++ "X".*;
    // The low byte of `eax` holds the `A` of `AMD `.
    try testing.expectEqual(0x20444d41, buildCpuidLeaves(0x80000004, brand)[1].registers.eax);
    const cases = [_]struct { leaf_max: u32, brand: []const u8, cpu_model: ?[]const u8 }{
        .{ .leaf_max = 0x80000004, .brand = brand, .cpu_model = "Ryzen 9 9955HX" },
        .{ .leaf_max = 0x80000003, .brand = brand, .cpu_model = null },
        .{ .leaf_max = 0x80000008, .brand = brand, .cpu_model = "Ryzen 9 9955HX" },
        .{ .leaf_max = 0x80000004, .brand = &brand_last, .cpu_model = "X" },
        .{
            .leaf_max = 0x80000004,
            .brand = "Intel(R) Xeon(R) Platinum 8375C CPU @ 2.90GHz",
            .cpu_model = null,
        },
        .{ .leaf_max = 0x80000004, .brand = "", .cpu_model = null },
        .{ .leaf_max = 0x80000004, .brand = &spaces, .cpu_model = null },
        // The real IO gives 0 in every register on a CPU that is not x86_64.
        .{ .leaf_max = 0, .brand = "", .cpu_model = null },
    };
    for (cases) |case| {
        const leaves = buildCpuidLeaves(case.leaf_max, case.brand);
        var harness: SamplerHarness = undefined;
        harness.init(&.{}, .{ .cpuid_leaves = &leaves });
        defer harness.deinit();

        try testing.expectEqualDeep(case.cpu_model, harness.sampler.cpu_model);
        try testing.expectEqual(harness.sampler.cpu_model, harness.sample().cpu_model);
    }
}

fn buildSignatureLeaves(signature: u32) [1]FakeCpuidLeaf {
    return .{.{ .leaf = 1, .registers = .{ .eax = signature, .ebx = 0, .ecx = 0, .edx = 0 } }};
}

/// This is the CPU signature of family 19h, base family 0xf plus extended family 0xa.
const signature_family_19h = 0x00a00f00;

fn buildCpuTemperature(comptime options: struct { hwmon: usize, contents: ?[]const u8 }) FakeFile {
    return .{
        .path = std.fmt.comptimePrint(
            "/sys/bus/pci/drivers/k10temp/0000:00:18.3/hwmon/hwmon{d}/temp1_input",
            .{options.hwmon},
        ),
        .contents = options.contents,
    };
}

test "Sampler.init when the CPU family varies" {
    const files = [_]FakeFile{buildCpuTemperature(.{ .hwmon = 0, .contents = "45125\n" })};
    const cases = [_]struct { signature: u32, temperature_millicelsius: ?u32 }{
        // This is family 18h, base family 0xf plus extended family 9.
        .{ .signature = 0x00900f00, .temperature_millicelsius = null },
        .{ .signature = signature_family_19h, .temperature_millicelsius = 45125 },
        // This is family 8Fh, base family 0xf plus extended family 0x80, the field's highest bit.
        .{ .signature = 0x08000f00, .temperature_millicelsius = 45125 },
    };
    for (cases) |case| {
        const leaves = buildSignatureLeaves(case.signature);
        var harness: SamplerHarness = undefined;
        harness.init(&files, .{ .cpuid_leaves = &leaves });
        defer harness.deinit();

        const sample = harness.sample();
        try testing.expectEqual(case.temperature_millicelsius, sample.cpu_temperature_millicelsius);
    }
}

test "Sampler.init when the k10temp files vary" {
    comptime assert(hwmon_count_max == 128);
    // Only the file that the sampler must read holds 45125, so a wrong read fails.
    const temperature = "45125\n";
    // The fake kernel opens a folder like a file.
    const k10temp_node_1: FakeFile = .{
        .path = "/sys/bus/pci/drivers/k10temp/0000:00:19.3",
        .contents = "",
    };
    const cases = comptime [_]struct { files: []const FakeFile, temperature_millicelsius: ?u32 }{
        .{
            .files = &.{buildCpuTemperature(.{ .hwmon = 0, .contents = temperature })},
            .temperature_millicelsius = 45125,
        },
        .{ .files = &.{}, .temperature_millicelsius = null },
        .{
            .files = &.{buildCpuTemperature(.{ .hwmon = 127, .contents = temperature })},
            .temperature_millicelsius = 45125,
        },
        // The sampler tries no number past 127.
        .{
            .files = &.{buildCpuTemperature(.{ .hwmon = 128, .contents = "50000\n" })},
            .temperature_millicelsius = null,
        },
        // The sampler skips the missing `hwmon0` to `hwmon4`.
        .{
            .files = &.{buildCpuTemperature(.{ .hwmon = 5, .contents = temperature })},
            .temperature_millicelsius = 45125,
        },
        // A second AMD node gives `null`.
        .{
            .files = &.{
                k10temp_node_1,
                buildCpuTemperature(.{ .hwmon = 0, .contents = "50000\n" }),
            },
            .temperature_millicelsius = null,
        },
    };
    for (cases) |case| {
        const leaves = buildSignatureLeaves(signature_family_19h);
        var harness: SamplerHarness = undefined;
        harness.init(case.files, .{ .cpuid_leaves = &leaves });
        defer harness.deinit();

        const sample = harness.sample();
        try testing.expectEqual(case.temperature_millicelsius, sample.cpu_temperature_millicelsius);
    }
}

const cpufreq_driver_file: FakeFile = .{
    .path = "/sys/devices/system/cpu/cpu0/cpufreq/scaling_driver",
    .contents = "amd-pstate-epp\n",
};

/// A `null` file is missing.
fn buildCpufreqFiles(comptime options: struct {
    cpu: u32,
    scaling_min_freq: ?[]const u8,
    cpuinfo_min_freq: ?[]const u8,
    scaling_cur_freq: ?[]const u8,
}) [3]FakeFile {
    const folder = std.fmt.comptimePrint("/sys/devices/system/cpu/cpu{d}/cpufreq/", .{options.cpu});
    return .{
        .{ .path = folder ++ "scaling_min_freq", .contents = options.scaling_min_freq },
        .{ .path = folder ++ "cpuinfo_min_freq", .contents = options.cpuinfo_min_freq },
        .{ .path = folder ++ "scaling_cur_freq", .contents = options.scaling_cur_freq },
    };
}

/// These are a node's placeholders on Linux 6.12, the same for every CPU.
const placeholders_node: cpu.FrequencyPlaceholders = .{
    .scaling_min_freq = 600000,
    .cpuinfo_min_freq = 600000,
};

/// These are the cpufreq files of a node's CPU 0 on Linux 6.12.
const cpufreq_files_cpu_0 = buildCpufreqFiles(.{
    .cpu = 0,
    .scaling_min_freq = "600000\n",
    .cpuinfo_min_freq = "600000\n",
    .scaling_cur_freq = "2191312\n",
});

test "Sampler.init when the cpufreq driver varies" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        cpufreq_driver_file,
    } ++ cpufreq_files_cpu_0;
    const cases = [_]struct { driver: ?[]const u8, frequency_khz: ?u32 }{
        .{ .driver = "amd-pstate-epp\n", .frequency_khz = 2191312 },
        // This name starts like the right one.
        .{ .driver = "amd-pstate\n", .frequency_khz = null },
        .{ .driver = "acpi-cpufreq\n", .frequency_khz = null },
        .{ .driver = null, .frequency_khz = null },
    };
    for (cases) |case| {
        files[1].contents = case.driver;
        var harness: SamplerHarness = undefined;
        harness.init(&files, .{});
        defer harness.deinit();

        const sample = harness.sample();
        try testing.expectEqual(case.frequency_khz, sample.cpu_frequencies_khz[0]);
        const placeholders: ?cpu.FrequencyPlaceholders =
            if (case.frequency_khz == null) null else placeholders_node;
        try testing.expectEqual(placeholders, sample.frequency_placeholders[0]);
    }
}

test "Sampler.init when CPUs are offline" {
    // CPU 1 and CPUs 5 to 126 are offline.
    const text =
        \\cpu  1 2 3 4 5 6 7 8 9 10
        \\cpu0 1 2 3 4 5 6 7 8 9 10
        \\cpu2 1 2 3 4 5 6 7 8 9 10
        \\cpu3 1 2 3 4 5 6 7 8 9 10
        \\cpu4 1 2 3 4 5 6 7 8 9 10
        \\cpu127 1 2 3 4 5 6 7 8 9 10
        \\intr 0
        \\
    ;
    // Each CPU has its own values, so a read of the wrong CPU shows.
    const files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = text },
        cpufreq_driver_file,
    } ++ buildCpufreqFiles(.{
        .cpu = 0,
        .scaling_min_freq = "1400000\n",
        .cpuinfo_min_freq = "600000\n",
        .scaling_cur_freq = "2191312\n",
    }) ++ buildCpufreqFiles(.{
        .cpu = 1,
        .scaling_min_freq = "1410000\n",
        .cpuinfo_min_freq = "610000\n",
        .scaling_cur_freq = "3100000\n",
    }) ++ buildCpufreqFiles(.{
        .cpu = 2,
        .scaling_min_freq = "1420000\n",
        .cpuinfo_min_freq = "620000\n",
        .scaling_cur_freq = "3200000\n",
    }) ++ buildCpufreqFiles(.{
        .cpu = 3,
        // This file gives no value, as when the CPU goes offline after the `/proc/stat` read.
        .scaling_min_freq = null,
        .cpuinfo_min_freq = "630000\n",
        .scaling_cur_freq = "3300000\n",
    }) ++ buildCpufreqFiles(.{
        .cpu = 4,
        .scaling_min_freq = "1440000\n",
        // This file gives no value, as when the CPU goes offline between the two reads.
        .cpuinfo_min_freq = null,
        .scaling_cur_freq = "3400000\n",
    }) ++ buildCpufreqFiles(.{
        .cpu = 127,
        .scaling_min_freq = "1470000\n",
        .cpuinfo_min_freq = "670000\n",
        .scaling_cur_freq = "5100000\n",
    });
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    var placeholders: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders = @splat(null);
    placeholders[0] = .{ .scaling_min_freq = 1400000, .cpuinfo_min_freq = 600000 };
    placeholders[2] = .{ .scaling_min_freq = 1420000, .cpuinfo_min_freq = 620000 };
    placeholders[127] = .{ .scaling_min_freq = 1470000, .cpuinfo_min_freq = 670000 };
    var frequencies_khz: [cpu.cpu_count_max]?u32 = @splat(null);
    frequencies_khz[0] = 2191312;
    frequencies_khz[2] = 3200000;
    frequencies_khz[127] = 5100000;
    const sample = harness.sample();
    try testing.expectEqual(placeholders, sample.frequency_placeholders.*);
    try testing.expectEqual(frequencies_khz, sample.cpu_frequencies_khz);
}

test "Sampler.init when a CPU number is past the limit" {
    comptime assert(cpu.cpu_count_max == 128);
    // The `cpu127` case of "Sampler.init when CPUs are offline" is the other side.
    const text =
        \\cpu  1 2 3 4 5 6 7 8 9 10
        \\cpu0 1 2 3 4 5 6 7 8 9 10
        \\cpu128 1 2 3 4 5 6 7 8 9 10
        \\intr 0
        \\
    ;
    const files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = text },
        cpufreq_driver_file,
    } ++ cpufreq_files_cpu_0;
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // The sampler cannot tell which CPUs are online.
    const sample = harness.sample();
    try testing.expectEqual(null, sample.frequency_placeholders[0]);
    try testing.expectEqual(null, sample.cpu_frequencies_khz[0]);
}

test "Sampler.init when the file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = null },
        cpufreq_driver_file,
    } ++ cpufreq_files_cpu_0;
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const first = harness.sample();
    try testing.expectEqual(null, first.proc_stat);
    // Without `/proc/stat` the sampler knows no online CPU.
    try testing.expectEqual(null, first.frequency_placeholders[0]);
    try testing.expectEqual(null, first.cpu_frequencies_khz[0]);
    // The sampler opens files only at startup.
    files[0].contents = proc_stat_text;
    try testing.expectEqual(null, harness.sample().proc_stat);
}

test "Sampler.init when the loadavg file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/loadavg", .contents = null },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const first = harness.sample();
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(null, first.thread_count);
    // The sampler opens files only at startup.
    files[1].contents = "6.19 6.26 6.26 7/453 281372\n";
    try testing.expectEqual(null, harness.sample().thread_count);
}

test "Sampler.init when the temperature file is missing" {
    var files = [_]FakeFile{buildCpuTemperature(.{ .hwmon = 0, .contents = null })};
    const leaves = buildSignatureLeaves(signature_family_19h);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .cpuid_leaves = &leaves });
    defer harness.deinit();

    try testing.expectEqual(null, harness.sample().cpu_temperature_millicelsius);
    // The sampler opens files only at startup.
    files[0].contents = "45125\n";
    try testing.expectEqual(null, harness.sample().cpu_temperature_millicelsius);
}

test "Sampler.init when the pressure file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/pressure/cpu", .contents = null },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const first = harness.sample();
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(null, first.cpu_pressure_stall_us);
    // The sampler opens files only at startup.
    files[1].contents = cpu_pressure_text;
    try testing.expectEqual(null, harness.sample().cpu_pressure_stall_us);
}

test "Sampler.init when the meminfo file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/meminfo", .contents = null },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const first = harness.sample();
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(null, first.meminfo);
    // The sampler opens files only at startup.
    files[1].contents = meminfo_text;
    try testing.expectEqual(null, harness.sample().meminfo);
}

test "Sampler.init when the Triedb disk is missing" {
    const device_number = triedb_device_file.device_number;
    const cases = [_]struct {
        device_contents: ?[]const u8,
        device_number: ?DeviceNumber,
        stat_contents: ?[]const u8,
    }{
        .{
            .device_contents = null,
            .device_number = device_number,
            .stat_contents = disk_stat_text,
        },
        .{ .device_contents = "", .device_number = null, .stat_contents = disk_stat_text },
        .{ .device_contents = "", .device_number = device_number, .stat_contents = null },
    };
    for (cases) |case| {
        var files = [_]FakeFile{
            .{ .path = disk_stat_path, .contents = case.stat_contents },
            triedb_device_file,
        };
        files[1].contents = case.device_contents;
        files[1].device_number = case.device_number;
        var harness: SamplerHarness = undefined;
        harness.init(&files, .{});
        defer harness.deinit();

        try testing.expectEqual(null, harness.sample().disk_stat);
        // The sampler finds the disk only at startup.
        files[0].contents = disk_stat_text;
        files[1] = triedb_device_file;
        try testing.expectEqual(null, harness.sample().disk_stat);
    }
}

test "Sampler.init when the default route or the net dev file is missing" {
    const cases = [_]struct {
        route_contents: ?[]const u8,
        net_dev_contents: ?[]const u8,
        interface_name: ?[]const u8,
    }{
        .{ .route_contents = null, .net_dev_contents = net_dev_text, .interface_name = null },
        .{
            .route_contents = route_text_no_default,
            .net_dev_contents = net_dev_text,
            .interface_name = null,
        },
        .{ .route_contents = route_text, .net_dev_contents = null, .interface_name = "enp4s0" },
    };
    for (cases) |case| {
        var files = [_]FakeFile{
            .{ .path = "/proc/net/dev", .contents = case.net_dev_contents },
            .{ .path = "/proc/net/route", .contents = case.route_contents },
        };
        var harness: SamplerHarness = undefined;
        harness.init(&files, .{});
        defer harness.deinit();

        const first = harness.sample();
        try testing.expectEqualDeep(case.interface_name, first.interface_name);
        try testing.expectEqual(null, first.link_stats);
        // The sampler finds the interface only at startup.
        files[0].contents = net_dev_text;
        files[1].contents = route_text;
        const second = harness.sample();
        try testing.expectEqualDeep(case.interface_name, second.interface_name);
        try testing.expectEqual(null, second.link_stats);
    }
}

test "Sampler.init when the route file is cut" {
    var files = [_]FakeFile{
        .{ .path = "/proc/net/dev", .contents = net_dev_text },
        .{ .path = "/proc/net/route", .contents = route_text_cut },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expect(harness.sample().link_stats != null);
}

test "Sampler.init when the frequency file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        cpufreq_driver_file,
    } ++ buildCpufreqFiles(.{
        .cpu = 0,
        .scaling_min_freq = "600000\n",
        .cpuinfo_min_freq = "600000\n",
        .scaling_cur_freq = null,
    });
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const first = harness.sample();
    try testing.expectEqual(placeholders_node, first.frequency_placeholders[0]);
    try testing.expectEqual(null, first.cpu_frequencies_khz[0]);
    // The sampler opens files only at startup.
    files[4].contents = "2191312\n";
    try testing.expectEqual(null, harness.sample().cpu_frequencies_khz[0]);
}

const system_slice_file: FakeFile = .{ .path = cgroup_system_slice_path, .contents = "" };

/// These are the files of a unit's cgroup, with only the lines that the parsers need.
const unit_cpu_stat_text =
    \\usage_usec 100
    \\user_usec 60
    \\system_usec 40
    \\nice_usec 0
    \\
;
const unit_memory_stat_text =
    \\anon 1
    \\file 2
    \\kernel 3
    \\sock 4
    \\shmem 5
    \\slab_reclaimable 6
    \\
;

const unit_pids_current_text = "29\n";

const unit_cpuset_cpus_text = "1-3,8-11\n";

const unit_reading: UnitReading = .{
    .usage_usec = 100,
    .memory_stat = .{
        .anon = 1,
        .file = 2,
        .kernel = 3,
        .sock = 4,
        .shmem = 5,
        .slab_reclaimable = 6,
    },
    .thread_count = 29,
    .pin_count = null,
};

const unit_reading_pinned: UnitReading = reading: {
    var reading = unit_reading;
    reading.pin_count = 7;
    break :reading reading;
};

/// This is a unit whose files are open and have no value yet.
const unit_reading_late: UnitReading = .{
    .usage_usec = null,
    .memory_stat = null,
    .thread_count = null,
    .pin_count = null,
};

/// The tables of the tests hold `system.slice`, then these 4 rows for each unit.
fn buildFakeFilesForUnit(comptime unit: Unit) [4]FakeFile {
    const folder = comptime std.fmt.comptimePrint(
        cgroup_system_slice_path ++ "/{s}.service",
        .{unit.name()},
    );
    return .{
        .{ .path = folder, .contents = "" },
        .{
            .path = folder ++ "/" ++ comptime CgroupFileKind.cpu_stat.name(),
            .contents = unit_cpu_stat_text,
        },
        .{
            .path = folder ++ "/" ++ comptime CgroupFileKind.memory_stat.name(),
            .contents = unit_memory_stat_text,
        },
        .{
            .path = folder ++ "/" ++ comptime CgroupFileKind.pids_current.name(),
            .contents = unit_pids_current_text,
        },
    };
}

fn buildFakeCpusetFileForUnit(comptime unit: Unit) FakeFile {
    return .{
        .path = comptime std.fmt.comptimePrint(
            cgroup_system_slice_path ++ "/{s}.service/{s}",
            .{ unit.name(), CgroupFileKind.cpuset_cpus.name() },
        ),
        .contents = unit_cpuset_cpus_text,
    };
}

/// This makes the folder and files of a unit new, as when systemd starts the unit.
fn testStartUnit(rows: *[4]FakeFile) void {
    const contents = [_][]const u8{
        "",
        unit_cpu_stat_text,
        unit_memory_stat_text,
        unit_pids_current_text,
    };
    for (rows, contents) |*row, text| {
        row.contents = text;
        row.replace_count += 1;
    }
}

/// This removes the folder and files of a unit, as when systemd stops the unit.
fn testStopUnit(rows: *[4]FakeFile) void {
    for (rows) |*row| row.contents = null;
}

fn getFilesForUnit(sampler: *Sampler, unit: Unit) *[CgroupFileKind.count]Sampler.File {
    return sampler.files[Sampler.calculateSlotFirstForUnit(unit)..][0..CgroupFileKind.count];
}

test "Sampler.queue when a read is still running" {
    var files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .io = .{ .seed = 1, .read_slow = .always } });
    defer harness.deinit();

    // Only a wait moves the clock, so the slow read is still running at the next tick.
    // The fake kernel asserts that the file is not queued twice.
    const file = &harness.sampler.files[proc_stat_slot];
    try testing.expectEqual(null, harness.sample().proc_stat);
    try testing.expect(file.state == .reading);
    try testing.expectEqual(null, harness.sample().proc_stat);
    try testing.expect(file.state == .reading);
    // The read ends after its tick.
    harness.finish();
    try testing.expect(file.state == .idle);
    // The file changes, so the value shows a fresh read.
    files[0].contents = proc_stat_text_later;
    try testing.expectEqual(proc_stat_later, harness.sample().proc_stat);
}

test "Sampler.queue when a unit starts" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    testStopUnit(rows);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // The startup scan gives each unit all its tries, one per deadline.
    const try_counts_remaining = &harness.sampler.cgroup_open_try_counts_remaining;
    for (0..cgroup_open_try_count_max) |index| {
        try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
        const try_count_remaining = cgroup_open_try_count_max - 1 - index;
        try testing.expectEqual(try_count_remaining, try_counts_remaining.get(.monad_bft));
    }
    testStartUnit(rows);
    // The tick that sees the event opens no file yet.
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    try testing.expectEqual(0, try_counts_remaining.get(.monad_bft));
}

test "Sampler.queue when a folder that is not a unit starts" {
    var files = [_]FakeFile{
        system_slice_file,
        .{ .path = cgroup_system_slice_path ++ "/foreign.service", .contents = null },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // The tries of the startup scan run out.
    for (0..cgroup_open_try_count_max) |_| _ = harness.sample();
    try testing.expect(harness.sampler.cgroup_inotify.state == .reading);
    files[1].contents = "";
    files[1].replace_count += 1;
    // The event ends the read. No unit gets a try.
    const sample = harness.sample();
    try testing.expect(harness.sampler.cgroup_inotify.state == .idle);
    const try_counts_remaining = &harness.sampler.cgroup_open_try_counts_remaining;
    try testing.expectEqual(0, std.mem.max(u32, &try_counts_remaining.values));
    for (sample.services.values) |reading| try testing.expectEqual(null, reading);
    // The next deadline arms the read again.
    _ = harness.sample();
    try testing.expect(harness.sampler.cgroup_inotify.state == .reading);
}

test "Sampler.queue when a unit restarts" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    testStartUnit(files[1..5]);
    files[2].contents = "usage_usec 5\n";
    // The old files fail to read, so the next deadline opens the new ones.
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    const reading = harness.sample().services.get(.monad_bft).?;
    try testing.expectEqual(5, reading.usage_usec);
    try testing.expectEqual(unit_reading.thread_count, reading.thread_count);
}

test "Sampler.queue when a unit restarts after its reads" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    testStartUnit(rows);
    rows[3].contents = null;
    // The event gives the unit all its tries, even while the old files are open.
    harness.io.submit();
    harness.drain();
    const try_counts_remaining = &harness.sampler.cgroup_open_try_counts_remaining;
    try testing.expectEqual(cgroup_open_try_count_max, try_counts_remaining.get(.monad_bft));
    // The old reads fail, then the first try finds no `pids.current`.
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    rows[3].contents = unit_pids_current_text;
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
}

test "Sampler.queue when a unit restarts without an event" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // A buffer smaller than one event fails the read (`fs/notify/inotify/inotify_user.c`).
    harness.sampler.cgroup_inotify.buffer = harness.sampler.cgroup_inotify_buffer[0..15];
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    testStartUnit(rows);
    rows[3].contents = null;
    // The restart's event is lost, as its read fails.
    harness.io.submit();
    harness.drain();
    try testing.expect(harness.sampler.cgroup_inotify.state == .closed);
    harness.sampler.cgroup_inotify.buffer = &harness.sampler.cgroup_inotify_buffer;
    // The scan gives the unit its tries, as its open files are from the old run.
    // The old files fail to read, then the first try finds no `pids.current`.
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    rows[3].contents = unit_pids_current_text;
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
}

test "Sampler.queue when a file is missing" {
    // A file that appears after the last try stays unread.
    const cases = [_]struct { try_count_failed: u32, reading: ?UnitReading }{
        .{ .try_count_failed = 9, .reading = unit_reading },
        .{ .try_count_failed = 10, .reading = null },
    };
    comptime assert(cgroup_open_try_count_max == 10);
    for (cases) |case| {
        var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
        const rows = files[1..5];
        testStopUnit(rows);
        var harness: SamplerHarness = undefined;
        harness.init(&files, .{});
        defer harness.deinit();

        _ = harness.sample();
        testStartUnit(rows);
        rows[3].contents = null;
        // The first tick sees the event.
        for (0..1 + case.try_count_failed) |_| {
            try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
            for (getFilesForUnit(&harness.sampler, .monad_bft)) |file| {
                try testing.expect(file.state == .closed);
            }
        }
        rows[3].contents = unit_pids_current_text;
        for (0..2) |_| {
            try testing.expectEqual(case.reading, harness.sample().services.get(.monad_bft));
        }
    }
}

test "Sampler.queue when a file is missing beside the cpuset file" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft) ++
        [_]FakeFile{buildFakeCpusetFileForUnit(.monad_bft)};
    files[4].contents = null;
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    for (getFilesForUnit(&harness.sampler, .monad_bft)) |file| {
        try testing.expect(file.state == .closed);
    }
    files[4].contents = unit_pids_current_text;
    try testing.expectEqual(unit_reading_pinned, harness.sample().services.get(.monad_bft));
}

test "Sampler.queue when the cpuset file is missing" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft) ++
        [_]FakeFile{buildFakeCpusetFileForUnit(.monad_bft)};
    files[5].contents = null;
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const try_counts_remaining = &harness.sampler.cgroup_open_try_counts_remaining;
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    try testing.expectEqual(0, try_counts_remaining.get(.monad_bft));
    files[5].contents = unit_cpuset_cpus_text;
    const unit_files = getFilesForUnit(&harness.sampler, .monad_bft);
    const cpuset_file = &unit_files[@backingInt(CgroupFileKind.cpuset_cpus)];
    for (0..2) |_| {
        try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
        try testing.expect(cpuset_file.state == .closed);
        try testing.expectEqual(0, try_counts_remaining.get(.monad_bft));
    }
}

test "Sampler.queue when the event queue overflows" {
    // The fake queues 4 folders, so the 5th makes the overflow event.
    comptime assert(io_simulated.inotify_event_count_max == 4);
    const cases = [_]struct { unit_count_started: u32, is_closed: bool }{
        .{ .unit_count_started = 4, .is_closed = false },
        .{ .unit_count_started = 5, .is_closed = true },
    };
    const units = [_]Unit{ .monad_bft, .monad_execution, .monad_rpc, .monad_cruft, .monad_mpt };
    for (cases) |case| {
        var files: [1 + units.len * 4]FakeFile = undefined;
        files[0] = system_slice_file;
        inline for (units, 0..) |unit, index| {
            const rows = files[1 + 4 * index ..][0..4];
            rows.* = buildFakeFilesForUnit(unit);
            testStopUnit(rows);
        }
        var harness: SamplerHarness = undefined;
        harness.init(&files, .{});
        defer harness.deinit();

        _ = harness.sample();
        for (0..case.unit_count_started) |index| testStartUnit(files[1 + 4 * index ..][0..4]);
        _ = harness.sample();
        try testing.expectEqual(case.is_closed, harness.sampler.cgroup_inotify.state == .closed);
        // After an overflow, the next deadline watches, scans and arms the read in one tick.
        const sample = harness.sample();
        for (units, 0..) |unit, index| {
            const reading = if (index < case.unit_count_started) unit_reading else null;
            try testing.expectEqual(reading, sample.services.get(unit));
        }
        try testing.expect(harness.sampler.cgroup_inotify.state == .reading);
    }
}

test "Sampler.queue when the instance cannot open" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    testStopUnit(rows);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .io = .{ .seed = 1, .inotify_open_fail = true } });
    defer harness.deinit();

    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    testStartUnit(rows);
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    testStopUnit(rows);
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    testStartUnit(rows);
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    try testing.expect(harness.sampler.cgroup_inotify.state == .closed);

    // The next deadline can watch the folder again.
    harness.io.options.inotify_open_fail = false;
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    try testing.expect(harness.sampler.cgroup_inotify.state == .reading);
    // The scan left the open unit its tries, so a stop costs that many failed opens.
    testStopUnit(rows);
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    for (0..cgroup_open_try_count_max) |_| {
        try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    }
    for (0..2) |_| {
        const try_counts_remaining = &harness.sampler.cgroup_open_try_counts_remaining;
        try testing.expectEqual(0, try_counts_remaining.get(.monad_bft));
        try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    }
    try testing.expect(harness.sampler.cgroup_inotify.state == .reading);
}

test "Sampler.complete when the read is from an earlier tick" {
    var files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .io = .{ .seed = 1, .submit_partial = .always } });
    defer harness.deinit();

    // With one read queued, the kernel takes none.
    const file = &harness.sampler.files[proc_stat_slot];
    try testing.expectEqual(null, harness.sample().proc_stat);
    try testing.expect(file.state == .reading);
    // The last tick's read is done at this submit.
    harness.io.options.submit_partial = .never;
    try testing.expectEqual(null, harness.sample().proc_stat);
    try testing.expect(file.state == .idle);
    // The file changes, so the value shows a fresh read.
    files[0].contents = proc_stat_text_later;
    try testing.expectEqual(proc_stat_later, harness.sample().proc_stat);
}

test "Sampler.complete when a read fails" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    // The failed read also closes the unit's files that read well.
    files[4].contents = null;
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    for (getFilesForUnit(&harness.sampler, .monad_bft)) |file| {
        try testing.expect(file.state == .closed);
    }
    // The one open try at the next deadline fails, so no file stays open.
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    for (getFilesForUnit(&harness.sampler, .monad_bft)) |file| {
        try testing.expect(file.state == .closed);
    }
    // The failed read gave only that one try, so the file that comes back stays unread.
    files[4].contents = unit_pids_current_text;
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
}

test "Sampler.complete when a read fails while a sibling read runs" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .io = .{ .seed = 1, .read_slow = .always } });
    defer harness.deinit();

    // The three reads of the first tick are slow. A wait ends the earliest.
    _ = harness.sample();
    const unit_files = getFilesForUnit(&harness.sampler, .monad_bft);
    const done_index = done: for (0..2) |_| {
        harness.io.submitAndWait(constants.tick_ms);
        harness.drain();
        for (unit_files, 0..) |file, index| {
            if (file.state == .idle) break :done index;
        }
    } else return error.TestUnexpectedResult;

    // The next read of that file fails at once. The others still run.
    files[2 + done_index].contents = null;
    harness.io.options.read_slow = .never;
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    try testing.expect(unit_files[done_index].state == .closed);
    var is_running = false;
    for (unit_files) |file| {
        try testing.expect(file.state != .idle);
        is_running = is_running or file.state == .reading;
    }
    try testing.expect(is_running);
    // A running read closes its file when it ends, though the file reads well.
    harness.finish();
    for (unit_files) |file| try testing.expect(file.state == .closed);
    try testing.expectEqual(1, harness.sampler.cgroup_open_try_counts_remaining.get(.monad_bft));
}

test "Sampler.complete when the cpuset read fails" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft) ++
        [_]FakeFile{buildFakeCpusetFileForUnit(.monad_bft)};
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(unit_reading_pinned, harness.sample().services.get(.monad_bft));
    files[5].contents = null;
    const unit_files = getFilesForUnit(&harness.sampler, .monad_bft);
    for (0..2) |_| {
        try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
        for (unit_files[0..CgroupFileKind.required_count]) |file| {
            try testing.expect(file.state == .idle);
        }
        try testing.expect(unit_files[@backingInt(CgroupFileKind.cpuset_cpus)].state == .closed);
    }
}

test "Sampler.complete when the cpuset read fails before the required reads complete" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft) ++
        [_]FakeFile{buildFakeCpusetFileForUnit(.monad_bft)};
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .io = .{ .seed = 1, .read_slow = .always } });
    defer harness.deinit();
    const unit_files = getFilesForUnit(&harness.sampler, .monad_bft);
    const cpuset_file = &unit_files[@backingInt(CgroupFileKind.cpuset_cpus)];

    _ = harness.sample();
    files[5].contents = null;
    // The first slow read completes within two ticks.
    for (0..2) |_| {
        if (cpuset_file.state != .reading) break;
        harness.io.submitAndWait(constants.tick_ms);
        harness.drain();
    }
    try testing.expect(cpuset_file.state == .closed);
    for (unit_files[0..CgroupFileKind.required_count]) |file| {
        try testing.expect(file.state == .reading);
    }
    harness.finish();
    for (unit_files[0..CgroupFileKind.required_count]) |file| {
        try testing.expect(file.state == .idle);
    }
    try testing.expect(cpuset_file.state == .closed);
    files[5].contents = unit_cpuset_cpus_text;
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    try testing.expect(cpuset_file.state == .closed);
}

test "Sampler.complete when the inotify read fails" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    testStopUnit(rows);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // A buffer smaller than one event fails the read (`fs/notify/inotify/inotify_user.c`).
    harness.sampler.cgroup_inotify.buffer = harness.sampler.cgroup_inotify_buffer[0..15];
    // The tries of the startup scan run out.
    for (0..cgroup_open_try_count_max) |_| _ = harness.sample();
    testStartUnit(rows);
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    try testing.expect(harness.sampler.cgroup_inotify.state == .closed);
    // The next deadline watches again, so its scan finds the unit.
    harness.sampler.cgroup_inotify.buffer = &harness.sampler.cgroup_inotify_buffer;
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
    try testing.expect(harness.sampler.cgroup_inotify.state == .reading);
    testStopUnit(rows);
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    testStartUnit(rows);
    try testing.expectEqual(null, harness.sample().services.get(.monad_bft));
    try testing.expect(harness.sampler.cgroup_inotify.state == .idle);
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
}

test "Sampler.sample" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/loadavg", .contents = "6.19 6.26 6.26 7/453 281372\n" },
        buildCpuTemperature(.{ .hwmon = 2, .contents = "45125\n" }),
        .{ .path = "/proc/meminfo", .contents = meminfo_text },
        .{ .path = disk_stat_path, .contents = disk_stat_text },
        .{ .path = "/proc/net/dev", .contents = net_dev_text },
        .{ .path = "/proc/pressure/cpu", .contents = cpu_pressure_text },
        .{ .path = "/proc/net/snmp", .contents = snmp_text },
        .{ .path = "/proc/net/route", .contents = route_text },
        triedb_device_file,
        cpufreq_driver_file,
    } ++ buildCpufreqFiles(.{
        .cpu = 0,
        .scaling_min_freq = "1400000\n",
        .cpuinfo_min_freq = "600000\n",
        .scaling_cur_freq = "2191312\n",
    });
    // This is family 1Ah, like a Ryzen 9 9955HX.
    const leaves = buildSignatureLeaves(0x00b40f40);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .cpuid_leaves = &leaves });
    defer harness.deinit();

    const first = harness.sample();
    try testing.expectEqual(harness.io.readClockMs(), first.time_ms);
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(453, first.thread_count);
    try testing.expectEqual(45125, first.cpu_temperature_millicelsius);
    try testing.expectEqual(1000, first.cpu_pressure_stall_us);
    try testing.expectEqual(261896, first.meminfo.?.MemFree);
    try testing.expectEqual(disk_stat, first.disk_stat);
    try testing.expectEqualStrings("enp4s0", first.interface_name.?);
    try testing.expectEqual(link_stats, first.link_stats);
    try testing.expectEqual(0, first.udp_in_error_count);
    const placeholders: cpu.FrequencyPlaceholders =
        .{ .scaling_min_freq = 1400000, .cpuinfo_min_freq = 600000 };
    try testing.expectEqual(placeholders, first.frequency_placeholders[0]);
    for (first.frequency_placeholders[1..]) |value| try testing.expectEqual(null, value);
    try testing.expectEqual(2191312, first.cpu_frequencies_khz[0]);
    for (first.cpu_frequencies_khz[1..]) |value| try testing.expectEqual(null, value);
    files[0].contents = proc_stat_text_later;
    files[1].contents = "6.20 6.26 6.26 3/455 281380\n";
    files[2].contents = "46250\n";
    files[3].contents = buildMeminfoText(259104);
    files[4].contents = disk_stat_text_later;
    files[5].contents = net_dev_text_later;
    files[6].contents = cpu_pressure_text_later;
    files[7].contents = snmp_text_later;
    // The sampler reads the minimums only at startup.
    files[11].contents = "1500000\n";
    files[13].contents = "4500000\n";
    const second = harness.sample();
    try testing.expectEqual(proc_stat_later, second.proc_stat);
    try testing.expectEqual(455, second.thread_count);
    try testing.expectEqual(46250, second.cpu_temperature_millicelsius);
    try testing.expectEqual(1500, second.cpu_pressure_stall_us);
    try testing.expectEqual(259104, second.meminfo.?.MemFree);
    try testing.expectEqual(disk_stat_later, second.disk_stat);
    try testing.expectEqual(link_stats_later, second.link_stats);
    try testing.expectEqual(7, second.udp_in_error_count);
    try testing.expectEqual(4500000, second.cpu_frequencies_khz[0]);
    try testing.expectEqual(placeholders, second.frequency_placeholders[0]);
}

test "Sampler.sample when no read comes between two samples" {
    const files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // A read gives its bytes to one sample only.
    try testing.expectEqual(proc_stat, harness.sample().proc_stat);
    try testing.expectEqual(null, harness.sampler.sample(harness.io.readClockMs()).proc_stat);
}

test "Sampler.sample when the tick wraps" {
    const files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // The reads before and after the wrap both count.
    harness.sampler.tick = std.math.maxInt(@TypeOf(harness.sampler.tick));
    try testing.expectEqual(proc_stat, harness.sample().proc_stat);
    try testing.expectEqual(0, harness.sampler.tick);
    try testing.expectEqual(proc_stat, harness.sample().proc_stat);
}

test "Sampler.sample when the interface line is gone" {
    var files = [_]FakeFile{
        .{ .path = "/proc/net/dev", .contents = net_dev_text },
        .{ .path = "/proc/net/route", .contents = route_text },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(link_stats, harness.sample().link_stats);
    // Another interface's line is never taken for the missing one.
    files[0].contents = net_dev_header ++ net_dev_line_lo;
    try testing.expectEqual(null, harness.sample().link_stats);
    // The file stays open, so the line counts again when it comes back.
    files[0].contents = net_dev_text_later;
    try testing.expectEqual(link_stats_later, harness.sample().link_stats);
}

test "Sampler.sample when the interface name is the longest" {
    // The sampler copies the name at startup, so the copy must hold the longest.
    const name = "abcdefghijklmno";
    comptime assert(name.len == network.interface_name_size_max);
    const files = [_]FakeFile{
        .{
            .path = "/proc/net/dev",
            .contents = net_dev_header ++ name ++ ": 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16\n",
        },
        .{
            .path = "/proc/net/route",
            .contents = comptime network.buildRouteText(&.{buildRouteLineDefault(name)}),
        },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const sample = harness.sample();
    try testing.expectEqualStrings(name, sample.interface_name.?);
    try testing.expectEqual(9, sample.link_stats.?.tx_bytes);
}

test "Sampler.sample when the interface name is not printable" {
    // The counters are found by the whole name, so the sampler keeps it as read.
    const name = "eth\x1B";
    const files = [_]FakeFile{
        .{
            .path = "/proc/net/dev",
            .contents = net_dev_header ++ name ++ ": 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16\n",
        },
        .{
            .path = "/proc/net/route",
            .contents = comptime network.buildRouteText(&.{buildRouteLineDefault(name)}),
        },
    };
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    const sample = harness.sample();
    try testing.expectEqualStrings(name, sample.interface_name.?);
    try testing.expectEqual(9, sample.link_stats.?.tx_bytes);
}

test "Sampler.sample when the file is gone" {
    var files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(proc_stat, harness.sample().proc_stat);
    files[0].contents = null;
    try testing.expectEqual(null, harness.sample().proc_stat);
    // A file made again at the path is new, so the old file number never reads it.
    files[0].contents = proc_stat_text;
    files[0].replace_count = 1;
    try testing.expectEqual(null, harness.sample().proc_stat);
}

test "Sampler.sample when units run at startup" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft) ++
        buildFakeFilesForUnit(.monad_rpc);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    // The first tick watches, scans and reads.
    const first = harness.sample();
    try testing.expectEqual(unit_reading, first.services.get(.monad_bft));
    try testing.expectEqual(unit_reading, first.services.get(.monad_rpc));
    try testing.expectEqual(null, first.services.get(.monad_execution));
    try testing.expect(harness.sampler.cgroup_inotify.state == .reading);
    // Each tick reads the files again.
    files[2].contents = "usage_usec 150\n";
    const second = harness.sample();
    try testing.expectEqual(150, second.services.get(.monad_bft).?.usage_usec);
    try testing.expectEqual(unit_reading, second.services.get(.monad_rpc));
}

test "Sampler.sample when unit reads are late" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{ .io = .{ .seed = 1, .read_slow = .always } });
    defer harness.deinit();

    // The files are open and have no value, so the unit is running.
    try testing.expectEqual(unit_reading_late, harness.sample().services.get(.monad_bft));
    try testing.expectEqual(unit_reading_late, harness.sample().services.get(.monad_bft));
    // Sample the late completions before queueing fresh reads.
    harness.finish();
    const late = harness.sampler.sample(harness.io.readClockMs());
    try testing.expectEqual(unit_reading_late, late.services.get(.monad_bft));
    try testing.expectEqual(unit_reading, harness.sample().services.get(.monad_bft));
}

test "Sampler.sample when a unit is pinned" {
    var text_buffer: [cgroup_cpuset_cpus_size_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text_buffer);
    for (0..43) |pair| {
        const separator = if (pair == 0) "" else ",";
        try writer.print("{s}{d}-{d}", .{ separator, 3 * pair, 3 * pair + 1 });
    }
    try writer.writeAll("\n");
    const text = writer.buffered();
    try testing.expect(text.len > 256);
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft) ++
        [_]FakeFile{buildFakeCpusetFileForUnit(.monad_bft)};
    files[5].contents = text;
    var harness: SamplerHarness = undefined;
    harness.init(&files, .{});
    defer harness.deinit();

    try testing.expectEqual(86, harness.sample().services.get(.monad_bft).?.pin_count);
}

/// This ends `size` bytes of text with `tail`, after a line of `x`.
fn fillText(buffer: []u8, size: usize, tail: []const u8) []const u8 {
    assert(tail.len < size and size <= buffer.len);
    const text = buffer[0..size];
    @memset(text[0 .. text.len - tail.len - 1], 'x');
    text[text.len - tail.len - 1] = '\n';
    @memcpy(text[text.len - tail.len ..], tail);
    return text;
}

test "Sampler.sample when the memory.stat file fills the buffer" {
    comptime assert(cgroup_memory_stat_size_max == 4096);
    // The text ends with the lines that the parser needs.
    // The second is 1 byte longer, so the read cuts the newline.
    const cases = [_]struct { size: usize, memory_stat: ?service.MemoryStat }{
        .{ .size = cgroup_memory_stat_size_max, .memory_stat = unit_reading.memory_stat },
        .{ .size = cgroup_memory_stat_size_max + 1, .memory_stat = null },
    };
    var text_buffer: [cgroup_memory_stat_size_max + 1]u8 = undefined;
    for (cases) |case| {
        var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
        files[3].contents = fillText(&text_buffer, case.size, unit_memory_stat_text);
        var harness: SamplerHarness = undefined;
        harness.init(&files, .{});
        defer harness.deinit();

        const reading = harness.sample().services.get(.monad_bft).?;
        try testing.expectEqual(case.memory_stat, reading.memory_stat);
    }
}

const metrics_port = (FakeServer{}).port;

/// The padding to six digits keeps the header size the same for any content length.
const response_header_format = "HTTP/1.1 200 OK\r\ncontent-length: {d: >6}\r\n\r\n";

const response_header_size = std.fmt.comptimePrint(response_header_format, .{0}).len;

fn fillResponseText(buffer: []u8) []const u8 {
    const body_size = buffer.len - response_header_size;
    assert(body_size < 1_000_000);
    const header = buffer[0..response_header_size];
    _ = std.fmt.bufPrint(header, response_header_format, .{body_size}) catch unreachable;
    _ = fillText(buffer[response_header_size..], body_size, metrics_body);
    return buffer;
}

fn expectMetrics(response: ?metrics.Response) !void {
    try testing.expect(response != null);
    const response_metrics = response.?.metrics;
    try testing.expectEqual(412328239137, response_metrics.get(.monad_total_uptime_us));
    try testing.expectEqual(126006777, response_metrics.get(.monad_execution_ledger_block_num));
}

/// This keeps the connection and its buffers at the same address throughout a test.
const ConnectionHarness = struct {
    io: IO,
    connection: Connection,

    fn init(harness: *ConnectionHarness, options: io_simulated.Options) void {
        harness.io = IO.init(&.{}, options);
        harness.io.server = .{ .response = metrics_response_text };
        harness.connection.init(metrics_port);
    }

    /// This cancels the operation in flight, so the socket can close.
    fn deinit(harness: *ConnectionHarness) void {
        const io = &harness.io;
        io.options.submit_partial = .never;
        harness.complete();
        switch (harness.connection.state) {
            .closed, .idle => {},
            .connecting, .sending, .receiving, .closing => {
                harness.connection.queue(io, io.readClockMs());
                harness.complete();
            },
        }
        harness.connection.deinit(io);
        io.deinit();
    }

    /// This runs one tick as the loop will.
    fn request(harness: *ConnectionHarness) ?metrics.Response {
        const io = &harness.io;
        io.submitAndWait(constants.tick_ms);
        harness.complete();
        const time_ms = io.readClockMs();
        const response = harness.connection.take(time_ms);
        harness.connection.queue(io, time_ms);
        harness.complete();
        return response;
    }

    fn complete(harness: *ConnectionHarness) void {
        // At most a connect, a send and `receive_count_max` receives complete, then none is ready.
        for (0..receive_count_max + 3) |_| {
            harness.io.submit();
            const completion = harness.io.take() orelse return;
            harness.connection.complete(&harness.io, completion);
        }
        unreachable;
    }
};

test "Connection.init" {
    const cases = [_]struct { port: u16, request: []const u8 }{
        .{ .port = 1, .request = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n" },
        .{ .port = 9143, .request = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1:9143\r\n\r\n" },
        .{ .port = 65535, .request = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1:65535\r\n\r\n" },
    };
    var connection: Connection = undefined;
    for (cases) |case| {
        connection.init(case.port);
        const request = connection.request_buffer[0..connection.request_size];
        try testing.expectEqualStrings(case.request, request);
        try testing.expectEqual(case.port, std.mem.bigToNative(u16, connection.address.port));
        try testing.expectEqual(0x7f000001, std.mem.bigToNative(u32, connection.address.addr));
    }
    // The largest port fills the buffer.
    try testing.expectEqual(connection.request_buffer.len, connection.request_size);
}

test "Connection.deinit" {
    var harness: ConnectionHarness = undefined;
    harness.init(.{ .seed = 1 });
    try testing.expectEqual(null, harness.request());
    try testing.expect(harness.connection.state == .idle);
    harness.connection.deinit(&harness.io);
    try testing.expectEqual(null, harness.io.socket);
    // A closed connection has no socket to close.
    harness.connection.init(metrics_port);
    harness.connection.deinit(&harness.io);
    harness.io.deinit();
}

test "Connection.take" {
    var harness: ConnectionHarness = undefined;
    harness.init(.{ .seed = 1 });
    defer harness.deinit();

    // The response of the last tick is taken once.
    try testing.expectEqual(null, harness.request());
    const time_ms = harness.io.readClockMs();
    try expectMetrics(harness.connection.take(time_ms));
    try testing.expectEqual(null, harness.connection.take(time_ms));
}

test "Connection.take when the response is old" {
    // A response older than 500 ms is dropped.
    const cases = [_]struct { age_ms: u64, is_taken: bool }{
        .{ .age_ms = 500, .is_taken = true },
        .{ .age_ms = 501, .is_taken = false },
    };
    for (cases) |case| {
        var harness: ConnectionHarness = undefined;
        harness.init(.{ .seed = 1 });
        defer harness.deinit();

        try testing.expectEqual(null, harness.request());
        const response = harness.connection.take(harness.io.readClockMs() + case.age_ms);
        try testing.expectEqual(case.is_taken, response != null);
        // The socket stays open for the next request.
        try testing.expect(harness.connection.state == .idle);
        try testing.expectEqual(null, harness.request());
        try expectMetrics(harness.request());
    }
}

test "Connection.queue" {
    var harness: ConnectionHarness = undefined;
    harness.init(.{ .seed = 1 });
    defer harness.deinit();

    // The first tick connects, so each later tick sends on the same socket.
    try testing.expectEqual(null, harness.request());
    const state = harness.connection.state;
    try testing.expect(state == .idle);
    for (0..2) |_| {
        try expectMetrics(harness.request());
        try testing.expectEqual(state, harness.connection.state);
    }
    try testing.expectEqual(3 * metrics_response_text.len, harness.io.socket.?.replied_size);
}

test "Connection.queue when the socket cannot open" {
    var harness: ConnectionHarness = undefined;
    harness.init(.{ .seed = 1, .socket_fail = .always });
    defer harness.deinit();

    try testing.expectEqual(null, harness.request());
    try testing.expect(harness.connection.state == .closed);
    // The next tick tries again.
    harness.io.options.socket_fail = .never;
    try testing.expectEqual(null, harness.request());
    try expectMetrics(harness.request());
}

test "Connection.queue when the request is late" {
    // The connect waits, or the server never answers.
    const cases = [_]struct { server: FakeServer, state: std.meta.Tag(Connection.State) }{
        .{ .server = .{ .connect = .hang }, .state = .connecting },
        .{ .server = .{ .response = "" }, .state = .receiving },
    };
    for (cases) |case| {
        var harness: ConnectionHarness = undefined;
        harness.init(.{ .seed = 1 });
        defer harness.deinit();
        harness.io.server = case.server;

        try testing.expectEqual(null, harness.request());
        try testing.expectEqual(case.state, std.meta.activeTag(harness.connection.state));
        // The next tick cancels the request, so its completion closes the socket.
        try testing.expectEqual(null, harness.request());
        try testing.expect(harness.connection.state == .closed);
        try testing.expectEqual(null, harness.io.socket);
        // The tick after connects again.
        harness.io.server = .{ .response = metrics_response_text };
        try testing.expectEqual(null, harness.request());
        try expectMetrics(harness.request());
    }
}

test "Connection.queue when the kernel has not taken the request" {
    // The cancel finds the connect, or the send, still queued.
    for ([_]bool{ false, true }) |is_connected| {
        var harness: ConnectionHarness = undefined;
        harness.init(.{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;
        const connection = &harness.connection;

        const time_ms = io.readClockMs();
        connection.queue(io, time_ms);
        if (is_connected) {
            io.submit();
            connection.complete(io, io.take().?);
        }
        // With one request queued, the kernel takes none.
        io.options.submit_partial = .always;
        harness.complete();
        try testing.expectEqual(1, io.queued_count);
        // Each tick cancels again but finds nothing.
        for (0..2) |_| {
            connection.queue(io, time_ms);
            try testing.expect(connection.state == .closing);
            try testing.expectEqual(1, io.queued_count);
        }
        // The request is done once the kernel takes it. Its completion closes the socket.
        io.options.submit_partial = .never;
        harness.complete();
        try testing.expect(connection.state == .closed);
        try testing.expectEqual(null, io.socket);
        try testing.expectEqual(null, harness.request());
        try expectMetrics(harness.request());
    }
}

test "Connection.complete" {
    var harness: ConnectionHarness = undefined;
    harness.init(.{ .seed = 1 });
    defer harness.deinit();

    // The response comes in 3 pieces.
    harness.io.server.piece_size_max = metrics_response_text.len / 3 + 1;
    try testing.expectEqual(null, harness.request());
    try expectMetrics(harness.request());
}

test "Connection.complete when the response has 256 pieces" {
    comptime assert(receive_count_max == 256);
    // The largest response takes 256 pieces of 1,024 bytes, so pieces of 1,023 need one too many.
    const cases = [_]struct { piece_size_max: u32, is_whole: bool }{
        .{ .piece_size_max = 1024, .is_whole = true },
        .{ .piece_size_max = 1023, .is_whole = false },
    };
    var text_buffer: [constants.response_size_max]u8 = undefined;
    const text = fillResponseText(&text_buffer);
    for (cases) |case| {
        var harness: ConnectionHarness = undefined;
        harness.init(.{ .seed = 1 });
        defer harness.deinit();
        harness.io.server = .{ .response = text, .piece_size_max = case.piece_size_max };

        try testing.expectEqual(null, harness.request());
        try testing.expectEqual(case.is_whole, harness.connection.state == .idle);
        try testing.expectEqual(!case.is_whole, harness.connection.state == .closed);
        try testing.expectEqual(case.is_whole, harness.request() != null);
    }
}

test "Connection.complete when the server fails" {
    const ok = "HTTP/1.1 200 OK\r\n";
    const text = metrics_response_text;
    const close_at_once: FakeServer.End = .{ .size = 0, .reset = false };
    const reset_at_once: FakeServer.End = .{ .size = 0, .reset = true };
    const close_early: FakeServer.End = .{ .size = 10, .reset = false };
    const reset_early: FakeServer.End = .{ .size = 10, .reset = true };
    const content_length_size_max = constants.response_size_max - response_header_size;
    const header_too_big =
        std.fmt.comptimePrint(response_header_format, .{content_length_size_max + 1});
    const body_no_uptime = "monad_execution_ledger_block_num 9\n";
    for ([_]FakeServer{
        .{ .connect = .refuse },
        .{ .port = metrics_port + 1 },
        .{ .response = text, .end = close_at_once },
        .{ .response = text, .end = reset_at_once },
        .{ .response = text, .end = close_early },
        .{ .response = text, .end = reset_early },
        .{ .response = "x" },
        .{ .response = response_text_not_found },
        .{ .response = ok ++ "\r\n" ++ metrics_body },
        .{ .response = ok ++ "content-length: x\r\n\r\n" ++ metrics_body },
        .{ .response = header_too_big },
        .{ .response = metrics.buildResponseText(body_no_uptime) },
    }) |server| {
        var harness: ConnectionHarness = undefined;
        harness.init(.{ .seed = 1 });
        defer harness.deinit();
        harness.io.server = server;

        try testing.expectEqual(null, harness.request());
        try testing.expect(harness.connection.state == .closed);
        try testing.expectEqual(null, harness.io.socket);
        // A good server gives a value from the next connect.
        harness.io.server = .{ .response = metrics_response_text };
        try testing.expectEqual(null, harness.request());
        try expectMetrics(harness.request());
    }
}

test "Connection.complete when the server closes an idle connection" {
    // The server ends after its first response, by a close or a reset.
    for ([_]bool{ false, true }) |reset| {
        var harness: ConnectionHarness = undefined;
        harness.init(.{ .seed = 1 });
        defer harness.deinit();
        const end: FakeServer.End = .{ .size = metrics_response_text.len, .reset = reset };
        harness.io.server = .{ .response = metrics_response_text, .end = end };

        try testing.expectEqual(null, harness.request());
        // The next request finds the end, so the socket closes.
        try expectMetrics(harness.request());
        try testing.expect(harness.connection.state == .closed);
        // The tick after connects again.
        try testing.expectEqual(null, harness.request());
        try expectMetrics(harness.request());
    }
}

/// These bytes switch to the alternate screen and hide the cursor.
const enter_bytes = "\x1b[?1049h\x1b[?25l";

/// These bytes end a half frame, reset the colors, show the cursor and leave the alternate screen.
const restore_bytes = "\x18\x1b[?2026l\x1b[0m\x1b[?25h\x1b[?1049l";

/// This is a terminal as a shell leaves it, after `stty min 0 time 5`.
const termios_cooked: linux.termios = cooked: {
    var termios = std.mem.zeroes(linux.termios);
    termios.iflag = .{ .ICRNL = true, .IXON = true, .IUTF8 = true };
    termios.oflag = .{ .OPOST = true, .ONLCR = true };
    termios.cflag = .{ .CSIZE = .CS8, .CREAD = true };
    termios.lflag = .{
        .ISIG = true,
        .ICANON = true,
        .ECHO = true,
        .ECHOE = true,
        .ECHOK = true,
        .IEXTEN = true,
        .ECHOCTL = true,
        .ECHOKE = true,
    };
    termios.cc[@backingInt(linux.V.INTR)] = 0x03;
    termios.cc[@backingInt(linux.V.MIN)] = 0;
    termios.cc[@backingInt(linux.V.TIME)] = 5;
    break :cooked termios;
};

/// This is `termios_cooked` in raw mode, with every other bit kept.
const termios_raw: linux.termios = raw: {
    var termios = termios_cooked;
    termios.iflag.IXON = false;
    termios.oflag.OPOST = false;
    termios.lflag.ISIG = false;
    termios.lflag.ICANON = false;
    termios.lflag.ECHO = false;
    termios.cc[@backingInt(linux.V.MIN)] = 1;
    termios.cc[@backingInt(linux.V.TIME)] = 0;
    break :raw termios;
};

/// These are the calls of `restore`, in order.
const restore_calls = [_]TerminalCall{
    .cancel_sync,
    .discard_terminal_output,
    .write_terminal,
    .write_termios,
};

/// This is the result of a request that `restore` ends.
const result_canceled = io_simulated.result_canceled;

/// This keeps the terminal and its buffers at the same address throughout a test.
const TerminalHarness = struct {
    io: IO,
    terminal: Terminal,
    output: std.Io.Writer,
    output_buffer: [256]u8,

    /// This fills the harness in place, as the fake kernel points to its writer.
    fn init(
        harness: *TerminalHarness,
        terminal: FakeTerminal,
        options: io_simulated.Options,
    ) !void {
        harness.output = .fixed(&harness.output_buffer);
        harness.io = IO.init(&.{}, options);
        harness.io.terminal = terminal;
        harness.io.terminal.?.output = &harness.output;
        return harness.terminal.init(&harness.io);
    }

    /// This restores the terminal, as its cancel ends the terminal read and a frame write.
    /// Then the terminal can close.
    fn deinit(harness: *TerminalHarness) void {
        const io = &harness.io;
        harness.terminal.restore(io);
        assert(harness.drain() == null);
        harness.terminal.deinit(io);
        io.deinit();
    }

    /// This runs one tick as the loop will.
    fn tick(harness: *TerminalHarness) ?Action {
        harness.terminal.queue(&harness.io);
        harness.io.submitAndWait(constants.tick_ms);
        return harness.drain();
    }

    /// This takes every ready completion.
    /// It returns the action that one of them gave.
    fn drain(harness: *TerminalHarness) ?Action {
        var action: ?Action = null;
        // At most the terminal read, the signalfd read and a frame write are done, then none is.
        for (0..4) |_| {
            const completion = harness.io.take() orelse return action;
            const completion_action =
                harness.terminal.complete(&harness.io, completion) orelse continue;
            // Each step of a test gives at most one action.
            assert(action == null);
            action = completion_action;
        }
        unreachable;
    }
};

test "Terminal.init" {
    const dimensions: Dimensions = .{ .row_count = 50, .column_count = 132 };
    var harness: TerminalHarness = undefined;
    try harness.init(.{ .termios = termios_cooked, .dimensions = dimensions }, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    try testing.expectEqual(termios_raw, io.terminal.?.termios);
    try testing.expectEqual(termios_cooked, harness.terminal.state.raw.termios_saved);
    try testing.expectEqualStrings(enter_bytes, harness.output.buffered());
    try testing.expectEqual(dimensions, harness.terminal.dimensions);
    var signals = linux.sigemptyset();
    for ([_]linux.SIG{
        .HUP,  .INT,  .QUIT, .USR1, .USR2, .PIPE,  .ALRM,
        .TERM, .CONT, .TSTP, .TTIN, .TTOU, .WINCH,
    }) |signal| linux.sigaddset(&signals, signal);
    try testing.expectEqual(signals, io.signalfd_mask);
    // The reads wait for the first `queue`.
    try testing.expectEqual(0, io.queued_count + io.running_count + io.completed_count);
}

test "Terminal.init when the process has no terminal" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    var terminal: Terminal = undefined;

    try testing.expectError(error.NoTerminal, terminal.init(&io));
    try testing.expect(terminal.state == .normal);
    // The signalfd is closed, so the check passes.
    io.deinit();
}

test "Terminal.init when the terminal is in the background" {
    var harness: TerminalHarness = undefined;
    const terminal: FakeTerminal = .{ .termios = termios_cooked, .is_foreground = false };

    try testing.expectError(error.NotForeground, harness.init(terminal, .{ .seed = 1 }));
    try testing.expect(harness.terminal.state == .normal);
    try testing.expectEqual(termios_cooked, harness.io.terminal.?.termios);
    try testing.expectEqualStrings("", harness.output.buffered());
    // Both files are closed, so the check passes.
    harness.io.deinit();
}

test "Terminal.init when the enter bytes are not written whole" {
    // The write takes only some bytes, or fails.
    for ([_]io_simulated.Options{
        .{ .seed = 1, .write_short = .always },
        .{ .seed = 1, .write_fail = .always },
    }) |options| {
        var harness: TerminalHarness = undefined;
        const terminal: FakeTerminal = .{ .termios = termios_cooked };

        try testing.expectError(error.TerminalLost, harness.init(terminal, options));
        try testing.expect(harness.terminal.state == .normal);
        try testing.expectEqual(termios_cooked, harness.io.terminal.?.termios);
        // Both files are closed, so the check passes.
        harness.io.deinit();
    }
}

test "Terminal.init when the terminal hangs up" {
    // The calls of `init` read the foreground and the termios, write raw mode and the enter bytes,
    // then read the size.
    const enter_calls = [_]TerminalCall{ .write_termios, .write_terminal };
    const cases = [_]struct { call_count_before_hang_up: u32, calls: []const TerminalCall }{
        // The foreground cannot be told.
        .{ .call_count_before_hang_up = 0, .calls = &.{} },
        // The termios cannot be read.
        .{ .call_count_before_hang_up = 1, .calls = &.{} },
        // The enter bytes fail after raw mode, so `restore` runs.
        .{ .call_count_before_hang_up = 3, .calls = &(enter_calls ++ restore_calls) },
        // The size cannot be read after raw mode, so `restore` runs.
        .{ .call_count_before_hang_up = 4, .calls = &(enter_calls ++ restore_calls) },
    };
    for (cases) |case| {
        var call_buffer: [8]TerminalCall = undefined;
        var calls: std.ArrayList(TerminalCall) = .initBuffer(&call_buffer);
        var harness: TerminalHarness = undefined;
        const terminal: FakeTerminal = .{
            .call_count_before_hang_up = case.call_count_before_hang_up,
            .calls = &calls,
        };

        try testing.expectError(error.TerminalLost, harness.init(terminal, .{ .seed = 1 }));
        try testing.expect(harness.terminal.state == .normal);
        try testing.expectEqualSlices(TerminalCall, case.calls, calls.items);
        // Both files are closed, so the check passes.
        harness.io.deinit();
    }
}

test "Terminal.init when the signalfd cannot open" {
    var harness: TerminalHarness = undefined;
    const options: io_simulated.Options = .{ .seed = 1, .signalfd_open_fail = true };

    const result = harness.init(.{ .termios = termios_cooked }, options);
    try testing.expectError(error.SystemResources, result);
    try testing.expect(harness.terminal.state == .normal);
    try testing.expectEqual(termios_cooked, harness.io.terminal.?.termios);
    try testing.expectEqualStrings("", harness.output.buffered());
    // The terminal was never opened, so the check passes.
    harness.io.deinit();
}

test "Terminal.deinit" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });

    harness.terminal.deinit(&harness.io);
    // Both files are closed, so the check passes.
    harness.io.deinit();
}

test "Terminal.deinit when the reads wait" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });

    try testing.expectEqual(null, harness.tick());
    try testing.expectEqual(2, harness.io.running_count);
    harness.terminal.deinit(&harness.io);
    // Each file stays open with its read, which Linux cancels with the ring.
    harness.io.deinit();
}

test "Terminal.queue" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    harness.terminal.queue(io);
    try testing.expectEqual(2, io.queued_count);
    try testing.expect(io.slots_pending.get(.terminal_read)[0]);
    try testing.expect(io.slots_pending.get(.signalfd_read)[0]);
    io.submit();
    try testing.expectEqual(2, io.running_count);
    // Both reads still wait, so a second queue adds nothing.
    harness.terminal.queue(io);
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(2, io.running_count);
}

test "Terminal.queueFrame" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();

    harness.terminal.queueFrame(&harness.io, "frame");
    try testing.expectEqualStrings("frame", harness.terminal.frame.writing);
    try testing.expectEqual(null, harness.tick());
    try testing.expect(harness.terminal.frame == .idle);
    try testing.expectEqualStrings(enter_bytes ++ "frame", harness.output.buffered());
}

test "Terminal.queueFrame when the write is short" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;
    io.options.write_short = .always;

    // The rest is queued at the completion, before the next `queue`.
    harness.terminal.queueFrame(io, "frame");
    io.submit();
    try testing.expectEqual(null, harness.drain());
    try testing.expectEqual(1, io.queued_count);
    const written = harness.output.buffered()[enter_bytes.len..];
    try testing.expectEqualStrings("frame"[written.len..], harness.terminal.frame.writing);
    io.options.write_short = .never;
    io.submit();
    try testing.expectEqual(null, harness.drain());
    try testing.expect(harness.terminal.frame == .idle);
    try testing.expectEqualStrings(enter_bytes ++ "frame", harness.output.buffered());
}

test "Terminal.queueFrame when several writes are short" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;
    io.options.write_short = .always;

    // Each write takes at least one byte, so 5 submits finish the frame without a wait.
    const start_ms = io.readClockMs();
    harness.terminal.queueFrame(io, "frame");
    for (0.."frame".len) |_| {
        io.submit();
        try testing.expectEqual(null, harness.drain());
    }
    try testing.expect(harness.terminal.frame == .idle);
    try testing.expectEqualStrings(enter_bytes ++ "frame", harness.output.buffered());
    try testing.expectEqual(start_ms, io.readClockMs());
}

test "Terminal.queueFrame when the write moves no byte" {
    // The write gives `EINTR` or `EAGAIN`, so the whole frame is queued again at once.
    for ([_]io_simulated.Options{
        .{ .seed = 1, .write_fail = .always },
        .{ .seed = 1, .terminal_again = .always },
    }) |options| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{}, .{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;

        io.options = options;
        harness.terminal.queueFrame(io, "frame");
        io.submit();
        try testing.expectEqual(null, harness.drain());
        try testing.expectEqual(1, io.queued_count);
        try testing.expectEqualStrings("frame", harness.terminal.frame.writing);
        try testing.expectEqualStrings(enter_bytes, harness.output.buffered());
        io.options = .{ .seed = 1 };
        io.submit();
        try testing.expectEqual(null, harness.drain());
        try testing.expect(harness.terminal.frame == .idle);
        try testing.expectEqualStrings(enter_bytes ++ "frame", harness.output.buffered());
    }
}

test "Terminal.queueFrame when the terminal hangs up" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    // No read is armed, so only the write sees the hang up.
    harness.terminal.queueFrame(io, "frame");
    io.terminal.?.is_hung_up = true;
    io.submit();
    try testing.expectEqual(.terminal_lost, harness.drain());
    try testing.expect(harness.terminal.frame == .idle);
}

test "Terminal.queueFrame when the write is slow" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1, .terminal_write_slow = .always });
    defer harness.deinit();
    const io = &harness.io;

    // The frame stays writing while the write waits, so the next frame is skipped.
    harness.terminal.queueFrame(io, "frame");
    io.submit();
    try testing.expectEqual(null, harness.drain());
    try testing.expectEqualStrings("frame", harness.terminal.frame.writing);
    // Two ticks reach any time up to 2 ticks.
    try testing.expectEqual(null, harness.tick());
    try testing.expectEqual(null, harness.tick());
    try testing.expect(harness.terminal.frame == .idle);
    try testing.expectEqualStrings(enter_bytes ++ "frame", harness.output.buffered());
}

test "Terminal.complete" {
    // A whole read of one key acts.
    const cases = [_]struct { input: []const u8, action: Action }{
        .{ .input = "q", .action = .quit },
        .{ .input = "\x03", .action = .quit },
        .{ .input = "\x0c", .action = .redraw },
    };
    for (cases) |case| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{}, .{ .seed = 1 });
        defer harness.deinit();

        try testing.expectEqual(null, harness.tick());
        harness.io.terminal.?.input = case.input;
        try testing.expectEqual(case.action, harness.tick());
        // Only an exit leaves raw mode.
        try testing.expectEqual(case.action == .redraw, harness.terminal.state == .raw);
    }
}

test "Terminal.complete when the bytes are not a key" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();

    harness.io.terminal.?.input = "qq";
    try testing.expectEqual(null, harness.tick());
    try testing.expectEqualStrings("", harness.io.terminal.?.input);
    // The next tick reads again.
    harness.io.terminal.?.input = "q";
    try testing.expectEqual(.quit, harness.tick());
}

test "Terminal.complete when the read gives 0" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();

    try testing.expectEqual(null, harness.tick());
    harness.io.terminal.?.is_hung_up = true;
    try testing.expectEqual(.terminal_lost, harness.tick());
}

test "Terminal.complete when the read gives EIO" {
    // The read fails in the background, then the foreground says what happened.
    const cases = [_]struct { is_foreground: bool, is_hung_up: bool, action: Action }{
        .{ .is_foreground = true, .is_hung_up = false, .action = .redraw },
        .{ .is_foreground = false, .is_hung_up = false, .action = .not_foreground },
        .{ .is_foreground = true, .is_hung_up = true, .action = .terminal_lost },
    };
    for (cases) |case| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{}, .{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;

        try testing.expectEqual(null, harness.tick());
        io.terminal.?.is_foreground = false;
        io.terminal.?.input = "q";
        io.submit();
        io.terminal.?.is_foreground = case.is_foreground;
        io.terminal.?.is_hung_up = case.is_hung_up;
        try testing.expectEqual(case.action, harness.drain());
    }
}

test "Terminal.complete when the read ends without a byte" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1, .terminal_again = .always });
    defer harness.deinit();
    const io = &harness.io;

    // The read gives `EAGAIN` at each tick.
    for (0..2) |_| try testing.expectEqual(null, harness.tick());
    try testing.expect(!io.slots_pending.get(.terminal_read)[0]);
    // The next tick reads again.
    io.options.terminal_again = .never;
    try testing.expectEqual(null, harness.tick());
    io.terminal.?.input = "q";
    try testing.expectEqual(.quit, harness.tick());
}

test "Terminal.complete when the read is canceled" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    try testing.expectEqual(null, harness.tick());
    io.cancelSync(harness.terminal.fd);
    try testing.expectEqual(null, harness.drain());
    try testing.expect(harness.terminal.state == .raw);
    // The next tick reads again.
    io.terminal.?.input = "q";
    try testing.expectEqual(.quit, harness.tick());
}

test "Terminal.complete when the read fails" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    try testing.expectEqual(null, harness.tick());
    io.terminal.?.input = "q";
    io.submit();
    // The fake kernel never runs out of memory, so the test sets the result.
    var completion = io.take().?;
    try testing.expectEqual(.terminal_read, completion.user_data.operation);
    completion.result = -@as(i32, @backingInt(linux.E.NOMEM));
    try testing.expectEqual(.terminal_lost, harness.terminal.complete(io, completion));
}

test "Terminal.complete when a signal comes" {
    const cases = [_]struct { signal: linux.SIG, action: ?Action }{
        .{ .signal = .TERM, .action = .quit },
        .{ .signal = .INT, .action = .quit },
        .{ .signal = .QUIT, .action = .quit },
        .{ .signal = .USR1, .action = .quit },
        .{ .signal = .USR2, .action = .quit },
        .{ .signal = .ALRM, .action = .quit },
        .{ .signal = .HUP, .action = .terminal_lost },
        .{ .signal = .WINCH, .action = .redraw },
        .{ .signal = .CONT, .action = .redraw },
        .{ .signal = .TSTP, .action = null },
        .{ .signal = .TTIN, .action = null },
        .{ .signal = .TTOU, .action = null },
        .{ .signal = .PIPE, .action = null },
    };
    for (cases) |case| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{}, .{ .seed = 1 });
        defer harness.deinit();

        try testing.expectEqual(null, harness.tick());
        linux.sigaddset(&harness.io.signals_pending, case.signal);
        try testing.expectEqual(case.action, harness.tick());
        // Only an exit leaves raw mode.
        const is_exit = case.action != null and case.action != .redraw;
        try testing.expectEqual(!is_exit, harness.terminal.state == .raw);
    }
}

test "Terminal.complete when two signals come" {
    // The lower number comes first.
    // The first exit wins.
    // A signal that does nothing keeps the action of the other.
    const cases = [_]struct { signals: [2]linux.SIG, action: Action, output: []const u8 }{
        .{
            .signals = .{ .TERM, .HUP },
            .action = .terminal_lost,
            .output = enter_bytes ++ restore_bytes,
        },
        .{
            .signals = .{ .TERM, .PIPE },
            .action = .quit,
            .output = enter_bytes ++ restore_bytes,
        },
        .{
            .signals = .{ .CONT, .WINCH },
            .action = .redraw,
            .output = enter_bytes ++ enter_bytes,
        },
        .{
            .signals = .{ .CONT, .TTOU },
            .action = .redraw,
            .output = enter_bytes ++ enter_bytes,
        },
    };
    for (cases) |case| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{}, .{ .seed = 1 });
        defer harness.deinit();

        try testing.expectEqual(null, harness.tick());
        for (case.signals) |signal| linux.sigaddset(&harness.io.signals_pending, signal);
        try testing.expectEqual(case.action, harness.tick());
        try testing.expectEqualStrings(case.output, harness.output.buffered());
    }
}

test "Terminal.complete when more signals come than one read takes" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    // One read takes the 4 lowest, which do nothing, so the resize waits for the next read.
    try testing.expectEqual(null, harness.tick());
    for ([_]linux.SIG{ .PIPE, .TSTP, .TTIN, .TTOU, .WINCH }) |signal| {
        linux.sigaddset(&io.signals_pending, signal);
    }
    try testing.expectEqual(null, harness.tick());
    try testing.expectEqual(.redraw, harness.tick());
}

test "Terminal.complete when the signalfd read fails" {
    // After a failed read, the next `queue` reads again.
    for ([_]linux.E{ .AGAIN, .CANCELED }) |errno| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{}, .{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;

        try testing.expectEqual(null, harness.tick());
        linux.sigaddset(&io.signals_pending, .TSTP);
        io.submit();
        // The fake gives these results only to the terminal, so the test sets the result.
        var completion = io.take().?;
        try testing.expectEqual(.signalfd_read, completion.user_data.operation);
        completion.result = -@as(i32, @backingInt(errno));
        try testing.expectEqual(null, harness.terminal.complete(io, completion));
        harness.terminal.queue(io);
        linux.sigaddset(&io.signals_pending, .USR1);
        io.submit();
        try testing.expectEqual(.quit, harness.drain());
    }
}

test "Terminal.complete when the frame write is canceled" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1, .terminal_again = .always });
    defer harness.deinit();
    const io = &harness.io;

    harness.terminal.queueFrame(io, "frame");
    io.submit();
    // The test sets `ECANCELED` on a write that `terminal_again` ended with no byte moved.
    var completion = io.take().?;
    try testing.expectEqual(.frame_write, completion.user_data.operation);
    completion.result = result_canceled;
    try testing.expectEqual(null, harness.terminal.complete(io, completion));
    try testing.expectEqual(1, io.queued_count);
    try testing.expectEqualStrings("frame", harness.terminal.frame.writing);
    io.options = .{ .seed = 1 };
    io.submit();
    try testing.expectEqual(null, harness.drain());
    try testing.expect(harness.terminal.frame == .idle);
    try testing.expectEqualStrings(enter_bytes ++ "frame", harness.output.buffered());
}

test "Terminal.complete when the window is resized" {
    // No `SIGWINCH` comes in the background, so a continue reads the size too.
    for ([_]linux.SIG{ .WINCH, .CONT }) |signal| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{}, .{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;

        const dimensions: Dimensions = .{ .row_count = 50, .column_count = 132 };
        try testing.expectEqual(null, harness.tick());
        io.terminal.?.dimensions = dimensions;
        linux.sigaddset(&io.signals_pending, signal);
        try testing.expectEqual(.redraw, harness.tick());
        try testing.expectEqual(dimensions, harness.terminal.dimensions);
    }
}

test "Terminal.complete when the size cannot be read" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    try testing.expectEqual(null, harness.tick());
    linux.sigaddset(&io.signals_pending, .WINCH);
    io.submit();
    // The terminal hangs up after the signal and before the size is read.
    io.terminal.?.is_hung_up = true;
    try testing.expectEqual(.terminal_lost, harness.drain());
}

test "Terminal.complete when the process continues in the foreground" {
    // The shell leaves the terminal raw, or cooked with a setting changed.
    const termios_changed: linux.termios = changed: {
        var termios = termios_cooked;
        termios.iflag.IUTF8 = false;
        break :changed termios;
    };
    for ([_]linux.termios{ termios_raw, termios_changed }) |termios_stopped| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{ .termios = termios_cooked }, .{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;

        try testing.expectEqual(null, harness.tick());
        io.terminal.?.termios = termios_stopped;
        linux.sigaddset(&io.signals_pending, .CONT);
        try testing.expectEqual(.redraw, harness.tick());
        // Raw mode comes from the termios saved at `init`, not from the one the shell left.
        try testing.expectEqual(termios_raw, io.terminal.?.termios);
        try testing.expectEqualStrings(enter_bytes ++ enter_bytes, harness.output.buffered());
        harness.terminal.restore(io);
        try testing.expectEqual(termios_cooked, io.terminal.?.termios);
    }
}

test "Terminal.complete when the process continues in the background" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    try testing.expectEqual(null, harness.tick());
    io.terminal.?.is_foreground = false;
    linux.sigaddset(&io.signals_pending, .CONT);
    try testing.expectEqual(.not_foreground, harness.tick());
}

test "Terminal.complete when the enter bytes fail after a continue" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    try testing.expectEqual(null, harness.tick());
    io.options.write_fail = .always;
    linux.sigaddset(&io.signals_pending, .CONT);
    try testing.expectEqual(.terminal_lost, harness.tick());
}

test "Terminal.complete when it returns an exit" {
    // Each row is one way to exit that restores the terminal before the return.
    const Cause = union(enum) {
        input: []const u8,
        signal: linux.SIG,
        read_hang_up,
        read_in_background,
        frame_write_hang_up,
        continue_in_background,
    };
    const cases = [_]struct { cause: Cause, action: Action }{
        .{ .cause = .{ .input = "q" }, .action = .quit },
        .{ .cause = .{ .input = "\x03" }, .action = .quit },
        .{ .cause = .{ .signal = .TERM }, .action = .quit },
        .{ .cause = .{ .signal = .INT }, .action = .quit },
        .{ .cause = .{ .signal = .QUIT }, .action = .quit },
        .{ .cause = .{ .signal = .USR1 }, .action = .quit },
        .{ .cause = .{ .signal = .USR2 }, .action = .quit },
        .{ .cause = .{ .signal = .ALRM }, .action = .quit },
        .{ .cause = .{ .signal = .HUP }, .action = .terminal_lost },
        .{ .cause = .read_hang_up, .action = .terminal_lost },
        .{ .cause = .read_in_background, .action = .not_foreground },
        .{ .cause = .frame_write_hang_up, .action = .terminal_lost },
        .{ .cause = .continue_in_background, .action = .not_foreground },
    };
    for (cases) |case| {
        var call_buffer: [4]TerminalCall = undefined;
        var calls: std.ArrayList(TerminalCall) = .initBuffer(&call_buffer);
        var harness: TerminalHarness = undefined;
        try harness.init(.{ .termios = termios_cooked }, .{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;
        const terminal = &io.terminal.?;

        // The frame write is alone, so only it sees the hang up.
        if (case.cause == .frame_write_hang_up) {
            harness.terminal.queueFrame(io, "frame");
        } else {
            try testing.expectEqual(null, harness.tick());
        }
        switch (case.cause) {
            .input => |input| terminal.input = input,
            .signal => |signal| linux.sigaddset(&io.signals_pending, signal),
            .read_hang_up, .frame_write_hang_up => terminal.is_hung_up = true,
            // A byte wakes the read, which fails in the background.
            .read_in_background => {
                terminal.is_foreground = false;
                terminal.input = "q";
            },
            .continue_in_background => {
                terminal.is_foreground = false;
                linux.sigaddset(&io.signals_pending, .CONT);
            },
        }
        io.submit();
        terminal.calls = &calls;
        try testing.expectEqual(case.action, harness.drain());
        try testing.expect(harness.terminal.state == .normal);
        try testing.expectEqualSlices(TerminalCall, &restore_calls, calls.items);
        // A hung up terminal takes no byte and no termios.
        if (terminal.is_hung_up) continue;
        try testing.expectEqual(termios_cooked, terminal.termios);
        try testing.expect(std.mem.endsWith(u8, harness.output.buffered(), restore_bytes));
    }
}

test "Terminal.complete when a read is done before the restore" {
    const Cause = union(enum) { input: []const u8, signal: linux.SIG };
    const cases = [_]struct { cause: Cause, operation: Operation }{
        .{ .cause = .{ .input = "q" }, .operation = .terminal_read },
        .{ .cause = .{ .signal = .CONT }, .operation = .signalfd_read },
    };
    for (cases) |case| {
        var harness: TerminalHarness = undefined;
        try harness.init(.{ .termios = termios_cooked }, .{ .seed = 1 });
        defer harness.deinit();
        const io = &harness.io;

        try testing.expectEqual(null, harness.tick());
        switch (case.cause) {
            .input => |input| io.terminal.?.input = input,
            .signal => |signal| linux.sigaddset(&io.signals_pending, signal),
        }
        io.submit();
        harness.terminal.restore(io);
        // The read that is done before the restore is handled after it, so it does nothing.
        var read_done_count: u32 = 0;
        // At most the two reads are done.
        for (0..2) |_| {
            const completion = io.take() orelse break;
            if (completion.user_data.operation == case.operation) {
                try testing.expect(completion.result > 0);
                read_done_count += 1;
            }
            try testing.expectEqual(null, harness.terminal.complete(io, completion));
        }
        try testing.expectEqual(1, read_done_count);
        try testing.expectEqual(termios_cooked, io.terminal.?.termios);
        try testing.expectEqualStrings(enter_bytes ++ restore_bytes, harness.output.buffered());
    }
}

test "Terminal.restore" {
    var call_buffer: [4]TerminalCall = undefined;
    var calls: std.ArrayList(TerminalCall) = .initBuffer(&call_buffer);
    var harness: TerminalHarness = undefined;
    try harness.init(.{ .termios = termios_cooked }, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;
    io.terminal.?.calls = &calls;

    harness.terminal.restore(io);
    try testing.expect(harness.terminal.state == .normal);
    try testing.expectEqualSlices(TerminalCall, &restore_calls, calls.items);
    try testing.expectEqual(termios_cooked, io.terminal.?.termios);
    try testing.expectEqualStrings(enter_bytes ++ restore_bytes, harness.output.buffered());
}

test "Terminal.restore when it runs twice" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{ .termios = termios_cooked }, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;

    harness.terminal.restore(io);
    // The second call leaves a change that another program made.
    io.terminal.?.termios = termios_raw;
    harness.terminal.restore(io);
    try testing.expectEqual(termios_raw, io.terminal.?.termios);
    try testing.expectEqualStrings(enter_bytes ++ restore_bytes, harness.output.buffered());
}

test "Terminal.restore when the terminal is normal" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    // Only the state is set, as before `init`.
    var terminal: Terminal = undefined;
    terminal.state = .normal;

    // The fake kernel has no terminal, so any call on it would fail an assert.
    terminal.restore(&io);
    try testing.expect(terminal.state == .normal);
}

test "Terminal.restore when the terminal hangs up" {
    var call_buffer: [4]TerminalCall = undefined;
    var calls: std.ArrayList(TerminalCall) = .initBuffer(&call_buffer);
    var harness: TerminalHarness = undefined;
    try harness.init(.{ .termios = termios_cooked }, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;
    io.terminal.?.calls = &calls;

    try testing.expectEqual(null, harness.tick());
    io.terminal.?.is_hung_up = true;
    // Each step runs and fails.
    // The cancel ends the read.
    harness.terminal.restore(io);
    try testing.expect(harness.terminal.state == .normal);
    try testing.expectEqualSlices(TerminalCall, &restore_calls, calls.items);
    try testing.expectEqual(termios_raw, io.terminal.?.termios);
    try testing.expectEqualStrings(enter_bytes, harness.output.buffered());
    const completion = io.take().?;
    try testing.expectEqual(result_canceled, completion.result);
    try testing.expectEqual(null, harness.terminal.complete(io, completion));
}

test "Terminal.restore when the restore write is short" {
    var call_buffer: [4]TerminalCall = undefined;
    var calls: std.ArrayList(TerminalCall) = .initBuffer(&call_buffer);
    var harness: TerminalHarness = undefined;
    try harness.init(.{ .termios = termios_cooked }, .{ .seed = 1 });
    defer harness.deinit();
    const io = &harness.io;
    io.terminal.?.calls = &calls;
    io.options.write_short = .always;

    // The termios is written back after a short write too.
    harness.terminal.restore(io);
    try testing.expectEqualSlices(TerminalCall, &restore_calls, calls.items);
    try testing.expectEqual(termios_cooked, io.terminal.?.termios);
    const restore_written = harness.output.buffered()[enter_bytes.len..];
    try testing.expect(restore_written.len < restore_bytes.len);
    try testing.expectEqualStrings(restore_bytes[0..restore_written.len], restore_written);
}

test "Terminal.restore when a terminal read and a frame write wait" {
    var harness: TerminalHarness = undefined;
    try harness.init(.{}, .{ .seed = 1, .terminal_write_slow = .always });
    defer harness.deinit();
    const io = &harness.io;

    try testing.expectEqual(null, harness.tick());
    harness.terminal.queueFrame(io, "frame");
    io.submit();
    harness.terminal.restore(io);
    // Both end at once, so no frame byte comes after the restore bytes.
    for (0..2) |_| {
        const completion = io.take().?;
        try testing.expectEqual(result_canceled, completion.result);
        try testing.expectEqual(null, harness.terminal.complete(io, completion));
    }
    try testing.expect(harness.terminal.frame == .idle);
    try testing.expectEqualStrings(enter_bytes ++ restore_bytes, harness.output.buffered());
}

test "Monitor.init" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1 });
    defer harness.deinit();

    // The first tick runs at once.
    try testing.expectEqual(harness.monitor.io.readClockMs(), harness.monitor.deadline_ms);
}

test "Monitor.init when the mode is screen" {
    const dimensions: Dimensions = .{ .row_count = 50, .column_count = 132 };
    var harness: MonitorHarness = undefined;
    const terminal: FakeTerminal = .{ .termios = termios_cooked, .dimensions = dimensions };
    try harness.initScreen(&.{}, terminal, .{ .seed = 1 });
    defer harness.deinit();
    const monitor = &harness.monitor;

    try testing.expectEqual(termios_raw, monitor.io.terminal.?.termios);
    try testing.expectEqualStrings(enter_bytes, harness.terminal_output.buffered());
    try testing.expectEqual(dimensions, monitor.screen.dimensions);
}

test "Monitor.init when the terminal cannot start" {
    const files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    const terminal: FakeTerminal = .{ .termios = termios_cooked, .is_foreground = false };
    var harness: MonitorHarness = undefined;

    const result = harness.initScreen(&files, terminal, .{ .seed = 1 });
    try testing.expectError(error.NotForeground, result);
    // The terminal opens first, so no machine file is open yet.
    harness.monitor.io.deinit();
}

test "Monitor.tick" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1 });
    defer harness.deinit();
    const monitor = &harness.monitor;
    monitor.io.server = .{ .response = metrics_response_text };

    try testFillHistory(&harness);
    const report: Report = .fromHistory(&monitor.history);
    try testing.expect(report.node != null);
    var json_buffer: [json.json_size_max]u8 = undefined;
    const line = json.write(&json_buffer, &report);

    try testing.expectEqual(.line_written, monitor.wait());
    try testing.expectEqualStrings(line, harness.stdout.buffered());

    // The line is written once.
    try testing.expectEqual(null, monitor.tick());
    try testing.expectEqual(null, monitor.wait());
    try testing.expectEqualStrings(line, harness.stdout.buffered());
}

test "Monitor.tick when deadlines are missed" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1, .clock_jump = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;
    const start_ms = monitor.io.readClockMs();

    // A missed deadline gives no sample, so the line still waits for a full history.
    try testFillHistory(&harness);
    const sample_gap_count = constants.sample_count_max - 1;
    try testing.expect(monitor.io.readClockMs() - start_ms > sample_gap_count * constants.tick_ms);
    try testing.expectEqual(.line_written, monitor.wait());
}

test "Monitor.tick when the process is late" {
    // A process stopped for a tick finds its next deadline gone before the wait.
    // Then the wait submits nothing, so the line's write ends at the next tick's submit.
    const cases = [_]struct {
        late_ms: u64,
        write_fail: io_simulated.Chance = .never,
        wait_exit: ?Exit,
        tick_exit: ?Exit,
    }{
        .{ .late_ms = constants.tick_ms - 1, .wait_exit = .line_written, .tick_exit = null },
        .{ .late_ms = constants.tick_ms, .wait_exit = null, .tick_exit = .line_written },
        .{
            .late_ms = constants.tick_ms,
            .write_fail = .always,
            .wait_exit = null,
            .tick_exit = .write_failed,
        },
    };
    for (cases) |case| {
        var harness: MonitorHarness = undefined;
        harness.init(&.{}, .{ .seed = 1, .write_fail = case.write_fail });
        defer harness.deinit();
        const monitor = &harness.monitor;

        try testFillHistory(&harness);
        monitor.io.clock_ms += case.late_ms;

        try testing.expectEqual(case.wait_exit, monitor.wait());
        try testing.expectEqual(case.tick_exit, monitor.tick());
        try testing.expect(monitor.line == .finished);
    }
}

fn buildExpectedFrame(
    monitor: *const Monitor,
    screen: *Screen,
    frame_buffer: *[frame_size_max]u8,
) []const u8 {
    const report: Report = .fromHistory(&monitor.history);
    var charts = monitor.charts;
    charts.push(&report);
    screen.redraw(monitor.terminal.dimensions);
    screen.drawBoxes(&report, &charts);
    return screen.writeFrame(frame_buffer);
}

test "Monitor.tick when the mode is screen" {
    var harness: MonitorHarness = undefined;
    try testInitScreen(&harness, dimensions_min, .{ .seed = 1 });
    defer harness.deinit();
    const monitor = &harness.monitor;
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;

    // The first tick has nothing to draw yet.
    try testing.expectEqual(null, monitor.tick());
    try testing.expect(monitor.terminal.is_terminal_read_in_flight);
    try testing.expect(monitor.terminal.is_signalfd_read_in_flight);
    try testing.expectEqual(null, monitor.wait());
    try testing.expectEqualStrings("", takeTerminalOutput(&harness));
    // The second tick sends the whole screen before any wait.
    const frame = buildExpectedFrame(monitor, &screen, &frame_buffer);
    try testing.expectEqual(null, monitor.tick());
    try testing.expectEqualStrings(frame, takeTerminalOutput(&harness));
}

test "Monitor.tick when the terminal is too small or too large" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    for ([_]Dimensions{
        .{
            .row_count = constants.area_row_count_min,
            .column_count = constants.area_column_count_min - 1,
        },
        .{
            .row_count = constants.area_row_count_max + 1,
            .column_count = constants.area_column_count_max,
        },
    }) |dimensions| {
        var harness: MonitorHarness = undefined;
        try testInitScreen(&harness, dimensions, .{ .seed = 1 });
        defer harness.deinit();
        const monitor = &harness.monitor;
        screen.redraw(dimensions);
        try testing.expect(screen.drawSizeMessage());
        const frame = screen.writeFrame(&frame_buffer);

        try testing.expectEqual(null, monitor.tick());
        try testing.expectEqual(null, monitor.wait());
        try testing.expectEqual(null, monitor.tick());
        try testing.expectEqualStrings(frame, takeTerminalOutput(&harness));
    }
}

test "Monitor.tick when nothing changes" {
    // A terminal that is too small shows only the size message, which never changes.
    const dimensions_too_small: Dimensions = .{
        .row_count = constants.area_row_count_min,
        .column_count = constants.area_column_count_min - 1,
    };
    var harness: MonitorHarness = undefined;
    try testInitScreen(&harness, dimensions_too_small, .{ .seed = 1 });
    defer harness.deinit();
    const monitor = &harness.monitor;
    for (0..2) |_| {
        try testing.expectEqual(null, monitor.tick());
        try testing.expectEqual(null, monitor.wait());
    }
    try testing.expect(takeTerminalOutput(&harness).len > 0);

    try testing.expectEqual(null, monitor.tick());
    try testing.expect(monitor.terminal.frame == .idle);
    try testing.expectEqualStrings("", takeTerminalOutput(&harness));
}

test "Monitor.tick when a frame is writing" {
    var harness: MonitorHarness = undefined;
    try testInitScreen(&harness, dimensions_min, .{ .seed = 1, .terminal_write_slow = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    try testing.expectEqual(null, monitor.tick());
    try testing.expectEqual(null, monitor.wait());
    const frame = buildExpectedFrame(monitor, &screen, &frame_buffer);
    try testing.expectEqual(null, monitor.tick());
    // The deadline has passed, so the wait returns with the frame still writing.
    monitor.io.clock_ms += constants.tick_ms;
    try testing.expectEqual(null, monitor.wait());
    try testing.expect(monitor.terminal.frame == .writing);
    // A push moves the marked point one step back.
    const points = &monitor.charts.busy_count.points;
    points[points.len - 1] = 1;

    try testing.expectEqual(null, monitor.tick());
    for (0..2) |_| try testing.expectEqual(null, monitor.wait());
    try testing.expectEqualStrings(frame, takeTerminalOutput(&harness));
    try testing.expectEqual(1, points[points.len - 2]);
}

test "Monitor.tick when a key quits" {
    var harness: MonitorHarness = undefined;
    try testInitScreen(&harness, dimensions_min, .{ .seed = 1 });
    defer harness.deinit();
    const monitor = &harness.monitor;
    monitor.io.terminal.?.input = "q";

    try testing.expectEqual(.quit, monitor.tick());
    try testing.expectEqual(termios_cooked, monitor.io.terminal.?.termios);
}

test "Monitor.wait" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1 });
    defer harness.deinit();
    const monitor = &harness.monitor;

    try testing.expectEqual(null, monitor.tick());
    const deadline_ms = monitor.deadline_ms;

    try testing.expectEqual(null, monitor.wait());
    try testing.expectEqual(deadline_ms + constants.tick_ms, monitor.deadline_ms);
    try testing.expectEqual(monitor.deadline_ms, monitor.io.readClockMs());
}

test "Monitor.wait when deadlines are missed" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1, .clock_jump = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;

    try testing.expectEqual(null, monitor.tick());
    const deadline_ms = monitor.deadline_ms;

    // A jump of at least a tick skips at least one deadline.
    try testing.expectEqual(null, monitor.wait());
    try testing.expect(monitor.deadline_ms > deadline_ms + constants.tick_ms);
    try testing.expectEqual(0, (monitor.deadline_ms - deadline_ms) % constants.tick_ms);
    // The next tick runs at the last deadline it missed.
    const time_ms = monitor.io.readClockMs();
    try testing.expect(time_ms >= monitor.deadline_ms);
    try testing.expect(time_ms < monitor.deadline_ms + constants.tick_ms);
}

test "Monitor.wait when the process is late" {
    // A deadline is missed only once the clock reaches the one after it.
    const cases = [_]struct { late_ms: u64, deadline_change_ms: u64 }{
        .{ .late_ms = 2 * constants.tick_ms - 1, .deadline_change_ms = constants.tick_ms },
        .{ .late_ms = 2 * constants.tick_ms, .deadline_change_ms = 2 * constants.tick_ms },
    };
    for (cases) |case| {
        var harness: MonitorHarness = undefined;
        harness.init(&.{}, .{ .seed = 1 });
        defer harness.deinit();
        const monitor = &harness.monitor;

        try testing.expectEqual(null, monitor.tick());
        const deadline_ms = monitor.deadline_ms;
        monitor.io.clock_ms += case.late_ms;

        try testing.expectEqual(null, monitor.wait());
        try testing.expectEqual(deadline_ms + case.deadline_change_ms, monitor.deadline_ms);
    }
}

test "Monitor.wait when every wait ends early" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1, .wait_early = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;

    try testing.expectEqual(null, monitor.tick());
    const deadline_ms = monitor.deadline_ms;

    // A flood of stops ends each wait early, so the waits run out before the next deadline.
    // Then the deadline stays, so the tick comes early.
    for (0..2) |_| {
        try testing.expectEqual(null, monitor.wait());
        try testing.expectEqual(deadline_ms, monitor.deadline_ms);
        try testing.expect(monitor.io.readClockMs() > deadline_ms);
        try testing.expect(monitor.io.readClockMs() < deadline_ms + constants.tick_ms);
        try testing.expectEqual(null, monitor.tick());
    }
}

test "Monitor.wait when the write is short" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1, .write_short = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;

    try testFillHistory(&harness);
    var json_buffer: [json.json_size_max]u8 = undefined;
    const line = json.write(&json_buffer, &Report.fromHistory(&monitor.history));

    // Each write takes only some bytes, so the rest goes again until the line is whole.
    try testing.expectEqual(.line_written, monitor.wait());
    try testing.expectEqualStrings(line, harness.stdout.buffered());
}

test "Monitor.wait when the write fails" {
    var harness: MonitorHarness = undefined;
    harness.init(&.{}, .{ .seed = 1, .write_fail = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;

    try testFillHistory(&harness);

    try testing.expectEqual(.write_failed, monitor.wait());
    try testing.expectEqualStrings("", harness.stdout.buffered());
    // A failed line is not written again.
    try testing.expectEqual(null, monitor.tick());
    try testing.expectEqual(null, monitor.wait());
}

test "Monitor.wait when the window is resized while a frame is writing" {
    var harness: MonitorHarness = undefined;
    try testInitScreen(&harness, dimensions_min, .{ .seed = 1, .terminal_write_slow = .always });
    defer harness.deinit();
    const monitor = &harness.monitor;
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    try testing.expectEqual(null, monitor.tick());
    try testing.expectEqual(null, monitor.wait());
    const frame_first = buildExpectedFrame(monitor, &screen, &frame_buffer);
    try testing.expectEqual(null, monitor.tick());
    try testing.expect(monitor.terminal.frame == .writing);
    monitor.io.terminal.?.dimensions = .{
        .row_count = constants.area_row_count_min + 1,
        .column_count = constants.area_column_count_min + 1,
    };
    linux.sigaddset(&monitor.io.signals_pending, .WINCH);

    // A slow write ends within 2 ticks, so two waits finish it.
    try testing.expectEqual(null, monitor.wait());
    try testing.expectEqual(null, monitor.wait());
    try testing.expect(monitor.terminal.frame == .idle);
    try testing.expectEqualStrings(frame_first, takeTerminalOutput(&harness));
    const frame = buildExpectedFrame(monitor, &screen, &frame_buffer);
    try testing.expectEqual(null, monitor.tick());
    try testing.expectEqual(null, monitor.wait());
    try testing.expectEqual(null, monitor.wait());
    try testing.expectEqualStrings(frame, takeTerminalOutput(&harness));
}

test "Monitor.wait when the terminal exits" {
    const cases = [_]struct {
        input: []const u8,
        is_foreground: bool,
        is_hung_up: bool,
        exit: Exit,
    }{
        .{ .input = "q", .is_foreground = true, .is_hung_up = false, .exit = .quit },
        // A background read fails only once a key is typed.
        .{ .input = "x", .is_foreground = false, .is_hung_up = false, .exit = .not_foreground },
        .{ .input = "", .is_foreground = true, .is_hung_up = true, .exit = .terminal_lost },
    };
    for (cases) |case| {
        var harness: MonitorHarness = undefined;
        try testInitScreen(&harness, dimensions_min, .{ .seed = 1 });
        defer harness.deinit();
        const monitor = &harness.monitor;
        try testing.expectEqual(null, monitor.tick());
        const terminal = &monitor.io.terminal.?;
        terminal.input = case.input;
        terminal.is_foreground = case.is_foreground;
        terminal.is_hung_up = case.is_hung_up;

        try testing.expectEqual(case.exit, monitor.wait());
        try testing.expect(monitor.terminal.state == .normal);
        // A hung up terminal gets no restore.
        if (case.is_hung_up) continue;
        try testing.expectEqual(termios_cooked, terminal.termios);
        // The first tick drew nothing, so only the restore is written.
        try testing.expectEqualStrings(restore_bytes, takeTerminalOutput(&harness));
    }
}
