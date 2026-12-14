//! This holds the simulation tests.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const triedb = @import("triedb.zig");
const network = @import("network.zig");
const io_simulated = @import("io_simulated.zig");
const IO = io_simulated.IO;
const FakeFile = io_simulated.FakeFile;
const FakeCpuidLeaf = io_simulated.FakeCpuidLeaf;
const FakeServer = io_simulated.FakeServer;
const DeviceNumber = @import("io.zig").DeviceNumber;
const proc_stat_size_max = @import("sampler.zig").proc_stat_size_max;
const loadavg_size_max = @import("sampler.zig").loadavg_size_max;
const meminfo_size_max = @import("sampler.zig").meminfo_size_max;
const disk_stat_size_max = @import("sampler.zig").disk_stat_size_max;
const net_dev_size_max = @import("sampler.zig").net_dev_size_max;
const hwmon_count_max = @import("sampler.zig").hwmon_count_max;
const cgroup_cpu_stat_size_max = @import("sampler.zig").cgroup_cpu_stat_size_max;
const cgroup_memory_stat_size_max = @import("sampler.zig").cgroup_memory_stat_size_max;
const cgroup_open_try_count_max = @import("sampler.zig").cgroup_open_try_count_max;
const cgroup_system_slice_path = @import("sampler.zig").cgroup_system_slice_path;
const CgroupFileKind = @import("sampler.zig").CgroupFileKind;
const service = @import("service.zig");
const Unit = service.Unit;
const Sample = @import("history.zig").Sample;
const UnitReading = @import("history.zig").UnitReading;
const Sampler = @import("sampler.zig").SamplerType(IO);
const metrics = @import("metrics.zig");
const Connection = @import("connection.zig").ConnectionType(IO);
const receive_count_max = @import("connection.zig").receive_count_max;
const Simulator = @import("simulator.zig").Simulator;
const UnitCoverage = @import("simulator.zig").UnitCoverage;
const tick = @import("simulator.zig").tick;
const drain = @import("simulator.zig").drain;
const finish = @import("simulator.zig").finish;
const parseArguments = @import("simulator.zig").parseArguments;
const Parsed = @import("simulator.zig").Parsed;
const testing = std.testing;

/// These are the seeds that `zig build test` runs.
/// Together they reach every case that `Simulator.step` counts.
const seeds = [_]u64{ 1, 2, 3, 4, 9, 10, 11, 12 };

/// This is enough ticks for a file to go and come back in some seed.
const tick_count = 400;

test "Simulator.step" {
    var value_count: u32 = 0;
    var late_count: u32 = 0;
    var cut_count: u32 = 0;
    var gone_count: u32 = 0;
    var back_count: u32 = 0;
    var unit_coverage: UnitCoverage = .{};
    for (seeds) |seed| {
        var simulator: Simulator = undefined;
        simulator.init(seed);
        defer simulator.deinit();
        errdefer std.debug.print("seed {d} failed\n", .{seed});
        for (0..tick_count) |_| try simulator.step();
        value_count += simulator.value_count;
        late_count += simulator.late_count;
        cut_count += simulator.cut_count;
        gone_count += simulator.gone_count;
        back_count += simulator.back_count;
        inline for (comptime std.meta.fieldNames(UnitCoverage)) |name| {
            @field(unit_coverage, name) += @field(simulator.unit_coverage, name);
        }
    }
    // Together the seeds reach every case below.
    try testing.expect(value_count > 0);
    try testing.expect(late_count > 0);
    try testing.expect(cut_count > 0);
    try testing.expect(gone_count > 0);
    try testing.expect(back_count > 0);
    inline for (comptime std.meta.fieldNames(UnitCoverage)) |name| {
        try testing.expect(@field(unit_coverage, name) > 0);
    }
}

test "Simulator.calculateExpectedProcStat" {
    var simulator: Simulator = undefined;
    simulator.init(1);
    defer simulator.deinit();
    const text = simulator.text_buffer[0..simulator.text_size];
    const parsed = cpu.parseProcStat(text).?;
    // The text keeps the old count of CPU 0's `user` field.
    simulator.cpu_fields[0][0] += 1;
    // A whole text gives the machine's counts.
    const whole = simulator.calculateExpectedProcStat(text).?;
    try testing.expectEqual(parsed.time_ticks_busy + 1, whole.time_ticks_busy);
    try testing.expectEqual(parsed.time_ticks_total + 1, whole.time_ticks_total);
    try testing.expectEqual(parsed.cpu_time_ticks_busy[0].? + 1, whole.cpu_time_ticks_busy[0].?);
    // A text 1 byte short lacks only the last newline.
    // It gives the parser's value.
    try testing.expectEqual(parsed, simulator.calculateExpectedProcStat(text[0 .. text.len - 1]));
}

test "parseArguments" {
    // This is the number of ticks in one simulated day.
    const tick_count_default = 345_600;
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
        const parsed: Parsed = .{
            .arguments = .{ .tick_count = case.tick_count, .seed = case.seed },
        };
        try testing.expectEqualDeep(parsed, parseArguments(case.arguments));
    }
}

test "parseArguments when an argument is unexpected" {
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
        const parsed: Parsed = .{ .bad_argument = .{
            .reason = .unexpected_argument,
            .argument = case.argument,
        } };
        try testing.expectEqualDeep(parsed, parseArguments(case.arguments));
    }
}

test "parseArguments when an argument is duplicated" {
    const cases = [_]struct { arguments: []const [*:0]const u8, argument: []const u8 }{
        .{ .arguments = &.{ "--ticks=1", "--ticks=2" }, .argument = "--ticks=2" },
        .{ .arguments = &.{ "--seed=1", "--ticks=1", "--seed=1" }, .argument = "--seed=1" },
        .{ .arguments = &.{ "--ticks=1", "--ticks=0" }, .argument = "--ticks=0" },
        .{ .arguments = &.{ "--seed=0", "--seed=0" }, .argument = "--seed=0" },
    };
    for (cases) |case| {
        const parsed: Parsed = .{ .bad_argument = .{
            .reason = .duplicate_argument,
            .argument = case.argument,
        } };
        try testing.expectEqualDeep(parsed, parseArguments(case.arguments));
    }
}

test "parseArguments when the tick count is bad" {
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
        const parsed: Parsed = .{ .bad_argument = .{
            .reason = .bad_tick_count,
            .argument = std.mem.span(argument),
        } };
        try testing.expectEqualDeep(parsed, parseArguments(&.{argument}));
    }
}

test "parseArguments when the seed is bad" {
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
        const parsed: Parsed = .{ .bad_argument = .{
            .reason = .bad_seed,
            .argument = std.mem.span(argument),
        } };
        try testing.expectEqualDeep(parsed, parseArguments(&.{argument}));
    }
}

/// These are `/proc/stat` texts of one CPU on two ticks.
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

const free_hugepages_2mib_path = "/sys/kernel/mm/hugepages/hugepages-2048kB/free_hugepages";
const free_hugepages_1gib_path = "/sys/kernel/mm/hugepages/hugepages-1048576kB/free_hugepages";

/// This is the node of the Triedb disk.
/// Its contents only show that it exists.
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

/// This is a default route line through the interface, with metric 100.
fn buildRouteLineDefault(comptime interface_name: []const u8) []const u8 {
    return interface_name ++ "\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0";
}

/// This is a local route line, which is not a default route.
const route_line_local = "enp4s0\t0001A8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0";

/// This is `/proc/net/route` with the default route through `enp4s0`.
const route_text = network.buildRouteText(&.{buildRouteLineDefault("enp4s0")});

/// This is `/proc/net/route` with only a local route, so no default route.
const route_text_no_default = network.buildRouteText(&.{route_line_local});

/// This is one read of a long `/proc/net/route`, which ends before the record that fills the page.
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

test "Sampler.sample" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/loadavg", .contents = "6.19 6.26 6.26 7/453 281372\n" },
        buildCpuTemperature(.{ .hwmon = 2, .contents = "45125\n" }),
        .{ .path = "/proc/meminfo", .contents = meminfo_text },
        .{ .path = free_hugepages_2mib_path, .contents = "1894\n" },
        .{ .path = free_hugepages_1gib_path, .contents = "4\n" },
        .{ .path = disk_stat_path, .contents = disk_stat_text },
        .{ .path = "/proc/net/dev", .contents = net_dev_text },
        .{ .path = "/proc/net/route", .contents = route_text },
        triedb_device_file,
        cpufreq_driver_file,
    } ++ buildCpufreqFiles(.{
        .cpu = 0,
        .scaling_min_freq = "1400000\n",
        .cpuinfo_min_freq = "600000\n",
        .scaling_cur_freq = "2191312\n",
    });
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    // This is family 1Ah, like a Ryzen 9 9955HX.
    const leaves = buildSignatureLeaves(0x00b40f40);
    io.cpuid_leaves = &leaves;
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    const first = tick(&io, &sampler);
    try testing.expectEqual(io.readClockMs(), first.time_ms);
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(453, first.thread_count);
    try testing.expectEqual(45125, first.cpu_temperature_millicelsius);
    try testing.expectEqual(261896, first.meminfo.?.MemFree);
    try testing.expectEqual(1894, first.hugepage_count_free_2mib);
    try testing.expectEqual(4, first.hugepage_count_free_1gib);
    try testing.expectEqual(disk_stat, first.disk_stat);
    try testing.expectEqual(link_stats, first.link_stats);
    try testing.expectEqual(
        cpu.FrequencyPlaceholders{ .scaling_min_freq = 1400000, .cpuinfo_min_freq = 600000 },
        first.frequency_placeholders[0],
    );
    for (first.frequency_placeholders[1..]) |placeholders| {
        try testing.expectEqual(null, placeholders);
    }
    try testing.expectEqual(2191312, first.cpu_frequencies_khz[0]);
    for (first.cpu_frequencies_khz[1..]) |frequency_khz| {
        try testing.expectEqual(null, frequency_khz);
    }
    files[0].contents = proc_stat_text_later;
    files[1].contents = "6.20 6.26 6.26 3/455 281380\n";
    files[2].contents = "46250\n";
    files[3].contents = buildMeminfoText(259104);
    files[4].contents = "1893\n";
    files[5].contents = "3\n";
    files[6].contents = disk_stat_text_later;
    files[7].contents = net_dev_text_later;
    // The sampler reads the minimums only at startup.
    files[11].contents = "1500000\n";
    files[13].contents = "4500000\n";
    const second = tick(&io, &sampler);
    try testing.expectEqual(proc_stat_later, second.proc_stat);
    try testing.expectEqual(455, second.thread_count);
    try testing.expectEqual(46250, second.cpu_temperature_millicelsius);
    try testing.expectEqual(259104, second.meminfo.?.MemFree);
    try testing.expectEqual(1893, second.hugepage_count_free_2mib);
    try testing.expectEqual(3, second.hugepage_count_free_1gib);
    try testing.expectEqual(disk_stat_later, second.disk_stat);
    try testing.expectEqual(link_stats_later, second.link_stats);
    try testing.expectEqual(4500000, second.cpu_frequencies_khz[0]);
    try testing.expectEqual(
        cpu.FrequencyPlaceholders{ .scaling_min_freq = 1400000, .cpuinfo_min_freq = 600000 },
        second.frequency_placeholders[0],
    );
}

test "Sampler.sample when no read comes between two samples" {
    const files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    // A read gives its bytes to one sample only.
    try testing.expectEqual(proc_stat, tick(&io, &sampler).proc_stat);
    try testing.expectEqual(null, sampler.sample(io.readClockMs()).proc_stat);
}

test "Sampler.sample when the tick wraps" {
    const files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    // The reads before and after the wrap both count.
    sampler.tick = std.math.maxInt(@TypeOf(sampler.tick));
    try testing.expectEqual(proc_stat, tick(&io, &sampler).proc_stat);
    try testing.expectEqual(0, sampler.tick);
    try testing.expectEqual(proc_stat, tick(&io, &sampler).proc_stat);
}

test "Sampler.sample when the file fills the buffer" {
    comptime assert(proc_stat_size_max == 32 * 1024);
    // The `cpu0` line is padded with spaces.
    // The first text ends at the buffer's end.
    // The second is 1 byte longer, so the read cuts the space after `intr`.
    // The parser needs the whole `intr ` to trust the `cpuN` lines.
    const head = "cpu  1 2 3 4 5 6 7 8 9 10\ncpu0";
    const tail = " 1 2 3 4 5 6 7 8 9 10\nintr ";
    const cases = [_]struct { size: usize, cpu_count: ?u32 }{
        .{ .size = proc_stat_size_max, .cpu_count = 1 },
        .{ .size = proc_stat_size_max + 1, .cpu_count = null },
    };
    var text_buffer: [proc_stat_size_max + 1]u8 = undefined;
    for (cases) |case| {
        const text = text_buffer[0..case.size];
        @memcpy(text[0..head.len], head);
        @memset(text[head.len .. text.len - tail.len], ' ');
        @memcpy(text[text.len - tail.len ..], tail);
        const files = [_]FakeFile{.{ .path = "/proc/stat", .contents = text }};
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        // The `cpu` line is whole either way.
        const sample = tick(&io, &sampler).proc_stat.?;
        try testing.expectEqual(proc_stat.time_ticks_busy, sample.time_ticks_busy);
        try testing.expectEqual(case.cpu_count, sample.cpu_count);
    }
}

test "Sampler.sample when the loadavg file fills the buffer" {
    comptime assert(loadavg_size_max == 128);
    // The first text ends at the buffer's end.
    // The second is 1 byte longer, so the read cuts the newline.
    // Zeros pad the last field, which the parser skips.
    const head = "6.19 6.26 6.26 7/453 ";
    const cases = [_]struct { size: usize, thread_count: ?u32 }{
        .{ .size = loadavg_size_max, .thread_count = 453 },
        .{ .size = loadavg_size_max + 1, .thread_count = null },
    };
    var text_buffer: [loadavg_size_max + 1]u8 = undefined;
    for (cases) |case| {
        const text = text_buffer[0..case.size];
        @memcpy(text[0..head.len], head);
        @memset(text[head.len .. text.len - 1], '0');
        text[text.len - 1] = '\n';
        const files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = text }};
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        try testing.expectEqual(case.thread_count, tick(&io, &sampler).thread_count);
    }
}

test "Sampler.sample when the meminfo file fills the buffer" {
    comptime assert(meminfo_size_max == 4096);
    // Blank lines pad the front, which the parser skips.
    // The read cuts the newline of `Hugetlb` from the longer text.
    const cases = [_]struct { size: usize, mem_free_kib: ?u64 }{
        .{ .size = meminfo_size_max, .mem_free_kib = 261896 },
        .{ .size = meminfo_size_max + 1, .mem_free_kib = null },
    };
    var text_buffer: [meminfo_size_max + 1]u8 = undefined;
    for (cases) |case| {
        const text = text_buffer[0..case.size];
        @memset(text[0 .. text.len - meminfo_text.len], '\n');
        @memcpy(text[text.len - meminfo_text.len ..], meminfo_text);
        const files = [_]FakeFile{.{ .path = "/proc/meminfo", .contents = text }};
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        const meminfo = tick(&io, &sampler).meminfo;
        try testing.expectEqual(case.mem_free_kib, if (meminfo) |value| value.MemFree else null);
    }
}

test "Sampler.sample when the disk stat file fills the buffer" {
    comptime assert(disk_stat_size_max == 512);
    // The first text ends at the buffer's end.
    // The second is 1 byte longer, so the read cuts the newline.
    // Spaces pad the front, which the parser skips.
    const cases = [_]struct { size: usize, read_ios: ?u64 }{
        .{ .size = disk_stat_size_max, .read_ios = 100 },
        .{ .size = disk_stat_size_max + 1, .read_ios = null },
    };
    var text_buffer: [disk_stat_size_max + 1]u8 = undefined;
    for (cases) |case| {
        const text = text_buffer[0..case.size];
        @memset(text[0 .. text.len - disk_stat_text.len], ' ');
        @memcpy(text[text.len - disk_stat_text.len ..], disk_stat_text);
        const files = [_]FakeFile{
            .{ .path = disk_stat_path, .contents = text },
            triedb_device_file,
        };
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        const value = tick(&io, &sampler).disk_stat;
        try testing.expectEqual(case.read_ios, if (value) |known| known.read_ios else null);
    }
}

test "Sampler.sample when the net dev file fills the buffer" {
    comptime assert(net_dev_size_max == 4096);
    // The first text ends at the buffer's end.
    // The second is 1 byte longer, so the read cuts the newline.
    // Spaces pad the front, which the parser skips.
    const cases = [_]struct { size: usize, rx_bytes: ?u64 }{
        .{ .size = net_dev_size_max, .rx_bytes = 1000 },
        .{ .size = net_dev_size_max + 1, .rx_bytes = null },
    };
    var text_buffer: [net_dev_size_max + 1]u8 = undefined;
    for (cases) |case| {
        const text = text_buffer[0..case.size];
        @memset(text[0 .. text.len - net_dev_line.len], ' ');
        @memcpy(text[text.len - net_dev_line.len ..], net_dev_line);
        const files = [_]FakeFile{
            .{ .path = "/proc/net/dev", .contents = text },
            .{ .path = "/proc/net/route", .contents = route_text },
        };
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        const value = tick(&io, &sampler).link_stats;
        try testing.expectEqual(case.rx_bytes, if (value) |known| known.rx_bytes else null);
    }
}

test "Sampler.sample when the interface line is gone" {
    var files = [_]FakeFile{
        .{ .path = "/proc/net/dev", .contents = net_dev_text },
        .{ .path = "/proc/net/route", .contents = route_text },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    try testing.expectEqual(link_stats, tick(&io, &sampler).link_stats);
    // Another interface's line is never taken for the missing one.
    files[0].contents = net_dev_header ++ net_dev_line_lo;
    try testing.expectEqual(null, tick(&io, &sampler).link_stats);
    // The file stays open, so the line counts again when it comes back.
    files[0].contents = net_dev_text_later;
    try testing.expectEqual(link_stats_later, tick(&io, &sampler).link_stats);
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
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    try testing.expectEqual(9, tick(&io, &sampler).link_stats.?.tx_bytes);
}

test "Sampler.sample when the file is gone" {
    var files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    try testing.expectEqual(proc_stat, tick(&io, &sampler).proc_stat);
    files[0].contents = null;
    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
    // A file made again at the path is a new file.
    // The old file number never reads it.
    files[0].contents = proc_stat_text;
    files[0].replace_count = 1;
    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
}

/// This makes a CPUID table.
/// Its first row gives the highest extended leaf.
/// The other rows hold the brand.
/// Zeros fill the rest of the brand.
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
        // Each register holds 4 bytes of the brand, the first in its low byte.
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
    // This brand fills all 48 bytes.
    // Its model is only its last byte.
    // The case fails if the sampler loses that byte.
    const brand_last: [cpu.brand_size_max]u8 = "AMD".* ++ spaces[4..].* ++ "X".*;
    // This checks the byte order.
    // The low byte of `eax` holds the `A` of `AMD `.
    try testing.expectEqual(0x20444d41, buildCpuidLeaves(0x80000004, brand)[1].registers.eax);
    const cases = [_]struct { leaf_max: u32, brand: []const u8, cpu_model: ?[]const u8 }{
        .{ .leaf_max = 0x80000004, .brand = brand, .cpu_model = "Ryzen 9 9955HX" },
        .{ .leaf_max = 0x80000003, .brand = brand, .cpu_model = null },
        .{ .leaf_max = 0x80000008, .brand = brand, .cpu_model = "Ryzen 9 9955HX" },
        .{ .leaf_max = 0x80000004, .brand = &brand_last, .cpu_model = "X" },
        // Another vendor gives no model.
        .{
            .leaf_max = 0x80000004,
            .brand = "Intel(R) Xeon(R) Platinum 8375C CPU @ 2.90GHz",
            .cpu_model = null,
        },
        .{ .leaf_max = 0x80000004, .brand = "", .cpu_model = null },
        .{ .leaf_max = 0x80000004, .brand = &spaces, .cpu_model = null },
        // This gives 0 in every register.
        // The real IO gives the same on a CPU that is not x86_64.
        .{ .leaf_max = 0, .brand = "", .cpu_model = null },
    };
    for (cases) |case| {
        const leaves = buildCpuidLeaves(case.leaf_max, case.brand);
        var io = IO.init(&.{}, .{ .seed = 1 });
        defer io.deinit();
        io.cpuid_leaves = &leaves;
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        if (case.cpu_model) |cpu_model| {
            try testing.expectEqualStrings(cpu_model, sampler.cpu_model.?);
        } else {
            try testing.expectEqual(null, sampler.cpu_model);
        }
        try testing.expectEqual(sampler.cpu_model, tick(&io, &sampler).cpu_model);
    }
}

/// This makes a CPUID table whose leaf 1 gives the CPU signature in `eax`.
fn buildSignatureLeaves(signature: u32) [1]FakeCpuidLeaf {
    return .{.{ .leaf = 1, .registers = .{ .eax = signature, .ebx = 0, .ecx = 0, .edx = 0 } }};
}

/// This is the CPU signature of family 19h, base family 0xf plus extended family 0xa.
const signature_family_19h = 0x00a00f00;

/// This makes the temperature file of one hwmon device of k10temp at `0000:00:18.3`.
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
        // This is family 8Fh, base family 0xf plus extended family 0x80.
        // It sets bit 27, the highest bit of the extended family.
        .{ .signature = 0x08000f00, .temperature_millicelsius = 45125 },
    };
    for (cases) |case| {
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        const leaves = buildSignatureLeaves(case.signature);
        io.cpuid_leaves = &leaves;
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        const sample = tick(&io, &sampler);
        try testing.expectEqual(case.temperature_millicelsius, sample.cpu_temperature_millicelsius);
    }
}

test "Sampler.init when the k10temp files vary" {
    comptime assert(hwmon_count_max == 128);
    // Only the file that the sampler must read holds 45125.
    // So a case fails when the sampler reads another file.
    const temperature = "45125\n";
    // The fake kernel opens a folder like a file.
    const k10temp_node_1: FakeFile = .{
        .path = "/sys/bus/pci/drivers/k10temp/0000:00:19.3",
        .contents = "",
    };
    const cases = comptime [_]struct { files: []const FakeFile, temperature_millicelsius: ?u32 }{
        .{
            .files = &.{
                buildCpuTemperature(.{ .hwmon = 0, .contents = temperature }),
            },
            .temperature_millicelsius = 45125,
        },
        .{ .files = &.{}, .temperature_millicelsius = null },
        .{
            .files = &.{
                buildCpuTemperature(.{ .hwmon = 127, .contents = temperature }),
            },
            .temperature_millicelsius = 45125,
        },
        // The sampler tries no number past 127.
        .{
            .files = &.{
                buildCpuTemperature(.{ .hwmon = 128, .contents = "50000\n" }),
            },
            .temperature_millicelsius = null,
        },
        // The sampler skips the missing `hwmon0` to `hwmon4`.
        .{
            .files = &.{
                buildCpuTemperature(.{ .hwmon = 5, .contents = temperature }),
            },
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
        var io = IO.init(case.files, .{ .seed = 1 });
        defer io.deinit();
        const leaves = buildSignatureLeaves(signature_family_19h);
        io.cpuid_leaves = &leaves;
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        const sample = tick(&io, &sampler);
        try testing.expectEqual(case.temperature_millicelsius, sample.cpu_temperature_millicelsius);
    }
}

/// This is the cpufreq driver file of a machine with `amd-pstate-epp`.
const cpufreq_driver_file: FakeFile = .{
    .path = "/sys/devices/system/cpu/cpu0/cpufreq/scaling_driver",
    .contents = "amd-pstate-epp\n",
};

/// This makes the minimum and current frequency files of one CPU.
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
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        const sample = tick(&io, &sampler);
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
        // This file gives no value, as when the CPU goes offline between the two reads.
        .scaling_min_freq = "1440000\n",
        .cpuinfo_min_freq = null,
        .scaling_cur_freq = "3400000\n",
    }) ++ buildCpufreqFiles(.{
        .cpu = 127,
        .scaling_min_freq = "1470000\n",
        .cpuinfo_min_freq = "670000\n",
        .scaling_cur_freq = "5100000\n",
    });
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    var placeholders: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders = @splat(null);
    placeholders[0] = .{ .scaling_min_freq = 1400000, .cpuinfo_min_freq = 600000 };
    placeholders[2] = .{ .scaling_min_freq = 1420000, .cpuinfo_min_freq = 620000 };
    placeholders[127] = .{ .scaling_min_freq = 1470000, .cpuinfo_min_freq = 670000 };
    var frequencies_khz: [cpu.cpu_count_max]?u32 = @splat(null);
    frequencies_khz[0] = 2191312;
    frequencies_khz[2] = 3200000;
    frequencies_khz[127] = 5100000;
    const sample = tick(&io, &sampler);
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
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    // The sampler cannot tell which CPUs are online.
    const sample = tick(&io, &sampler);
    try testing.expectEqual(null, sample.frequency_placeholders[0]);
    try testing.expectEqual(null, sample.cpu_frequencies_khz[0]);
}

test "Sampler.init when the file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = null },
        cpufreq_driver_file,
    } ++ cpufreq_files_cpu_0;
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    const first = tick(&io, &sampler);
    try testing.expectEqual(null, first.proc_stat);
    // Without `/proc/stat` the sampler knows no online CPU.
    try testing.expectEqual(null, first.frequency_placeholders[0]);
    try testing.expectEqual(null, first.cpu_frequencies_khz[0]);
    // The sampler opens files only at startup.
    files[0].contents = proc_stat_text;
    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
}

test "Sampler.init when the loadavg file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/loadavg", .contents = null },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    const first = tick(&io, &sampler);
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(null, first.thread_count);
    // The sampler opens files only at startup.
    files[1].contents = "6.19 6.26 6.26 7/453 281372\n";
    try testing.expectEqual(null, tick(&io, &sampler).thread_count);
}

test "Sampler.init when the temperature file is missing" {
    var files = [_]FakeFile{buildCpuTemperature(.{ .hwmon = 0, .contents = null })};
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    const leaves = buildSignatureLeaves(signature_family_19h);
    io.cpuid_leaves = &leaves;
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    try testing.expectEqual(null, tick(&io, &sampler).cpu_temperature_millicelsius);
    // The sampler opens files only at startup.
    files[0].contents = "45125\n";
    try testing.expectEqual(null, tick(&io, &sampler).cpu_temperature_millicelsius);
}

test "Sampler.init when the meminfo file is missing" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/meminfo", .contents = null },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    const first = tick(&io, &sampler);
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(null, first.meminfo);
    // The sampler opens files only at startup.
    files[1].contents = meminfo_text;
    try testing.expectEqual(null, tick(&io, &sampler).meminfo);
}

test "Sampler.init when a free_hugepages file is missing" {
    const cases = [_]struct {
        text_2mib: ?[]const u8,
        text_1gib: ?[]const u8,
        count_2mib: ?u64,
        count_1gib: ?u64,
    }{
        .{ .text_2mib = "0\n", .text_1gib = null, .count_2mib = 0, .count_1gib = null },
        .{ .text_2mib = null, .text_1gib = null, .count_2mib = null, .count_1gib = null },
        // A failed 2 MiB open does not skip the 1 GiB read.
        .{ .text_2mib = null, .text_1gib = "4\n", .count_2mib = null, .count_1gib = 4 },
    };
    for (cases) |case| {
        var files = [_]FakeFile{
            .{ .path = free_hugepages_2mib_path, .contents = case.text_2mib },
            .{ .path = free_hugepages_1gib_path, .contents = case.text_1gib },
        };
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        const first = tick(&io, &sampler);
        try testing.expectEqual(case.count_2mib, first.hugepage_count_free_2mib);
        try testing.expectEqual(case.count_1gib, first.hugepage_count_free_1gib);
        // The sampler opens files only at startup.
        files[0].contents = "0\n";
        files[1].contents = "4\n";
        const second = tick(&io, &sampler);
        try testing.expectEqual(case.count_2mib, second.hugepage_count_free_2mib);
        try testing.expectEqual(case.count_1gib, second.hugepage_count_free_1gib);
    }
}

test "Sampler.init when the Triedb disk is missing" {
    // The cases have no node, a node that is not a block device, and no `stat` file.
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
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        try testing.expectEqual(null, tick(&io, &sampler).disk_stat);
        // The sampler finds the disk only at startup.
        files[0].contents = disk_stat_text;
        files[1] = triedb_device_file;
        try testing.expectEqual(null, tick(&io, &sampler).disk_stat);
    }
}

test "Sampler.init when the default route or the net dev file is missing" {
    // The cases have no route file, no default route, and no `/proc/net/dev`.
    const cases = [_]struct { route_contents: ?[]const u8, net_dev_contents: ?[]const u8 }{
        .{ .route_contents = null, .net_dev_contents = net_dev_text },
        .{ .route_contents = route_text_no_default, .net_dev_contents = net_dev_text },
        .{ .route_contents = route_text, .net_dev_contents = null },
    };
    for (cases) |case| {
        var files = [_]FakeFile{
            .{ .path = "/proc/net/dev", .contents = case.net_dev_contents },
            .{ .path = "/proc/net/route", .contents = case.route_contents },
        };
        var io = IO.init(&files, .{ .seed = 1 });
        defer io.deinit();
        var sampler: Sampler = undefined;
        sampler.init(&io);
        defer sampler.deinit(&io);

        try testing.expectEqual(null, tick(&io, &sampler).link_stats);
        // The sampler finds the interface only at startup.
        files[0].contents = net_dev_text;
        files[1].contents = route_text;
        try testing.expectEqual(null, tick(&io, &sampler).link_stats);
    }
}

test "Sampler.init when the route file is cut" {
    var files = [_]FakeFile{
        .{ .path = "/proc/net/dev", .contents = net_dev_text },
        .{ .path = "/proc/net/route", .contents = route_text_cut },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    try testing.expect(tick(&io, &sampler).link_stats != null);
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
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    const first = tick(&io, &sampler);
    try testing.expectEqual(placeholders_node, first.frequency_placeholders[0]);
    try testing.expectEqual(null, first.cpu_frequencies_khz[0]);
    // The sampler opens files only at startup.
    files[4].contents = "2191312\n";
    try testing.expectEqual(null, tick(&io, &sampler).cpu_frequencies_khz[0]);
}

test "Sampler.queue when a read is still running" {
    var files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var io = IO.init(&files, .{ .seed = 1, .read_slow = .always });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);
    // A failed check still leaves no read pending for `deinit`.
    defer finish(&io, &sampler);

    // Only a wait moves the clock, so the slow read is still running at the next tick.
    // The fake kernel asserts that the file is not queued twice.
    const file = sampler.getFile(.proc_stat);
    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
    try testing.expect(file.state == .reading);
    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
    try testing.expect(file.state == .reading);
    // The read ends after its tick.
    finish(&io, &sampler);
    try testing.expect(file.state == .idle);
    // The file changes, so the value shows a fresh read.
    files[0].contents = proc_stat_text_later;
    try testing.expectEqual(proc_stat_later, tick(&io, &sampler).proc_stat);
}

test "Sampler.complete when the read is from an earlier tick" {
    var files = [_]FakeFile{.{ .path = "/proc/stat", .contents = proc_stat_text }};
    var io = IO.init(&files, .{ .seed = 1, .submit_partial = .always });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);
    // A failed check still leaves no read pending for `deinit`.
    defer finish(&io, &sampler);

    // With one read queued, the kernel takes none.
    const file = sampler.getFile(.proc_stat);
    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
    try testing.expect(file.state == .reading);
    // The last tick's read is done at this submit.
    io.options.submit_partial = .never;
    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
    try testing.expect(file.state == .idle);
    // The file changes, so the value shows a fresh read.
    files[0].contents = proc_stat_text_later;
    try testing.expectEqual(proc_stat_later, tick(&io, &sampler).proc_stat);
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
};

/// This is a unit whose files are open and have no value yet.
const unit_reading_late: UnitReading = .{
    .usage_usec = null,
    .memory_stat = null,
    .thread_count = null,
};

/// This makes the folder of a running unit, then its `cpu.stat`, `memory.stat` and `pids.current`.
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

/// This ends `size` bytes of text with `tail`, after a line of `x`.
fn fillText(buffer: []u8, size: usize, tail: []const u8) []const u8 {
    assert(tail.len < size and size <= buffer.len);
    const text = buffer[0..size];
    @memset(text[0 .. text.len - tail.len - 1], 'x');
    text[text.len - tail.len - 1] = '\n';
    @memcpy(text[text.len - tail.len ..], tail);
    return text;
}

/// This keeps the sampler and its buffers at the same address throughout a unit test.
const UnitFixture = struct {
    io: IO,
    sampler: Sampler,

    fn init(fixture: *UnitFixture, files: []const FakeFile, options: io_simulated.Options) void {
        fixture.io = IO.init(files, options);
        fixture.sampler.init(&fixture.io);
    }

    fn deinit(fixture: *UnitFixture) void {
        fixture.sampler.deinit(&fixture.io);
        fixture.io.deinit();
    }

    fn sample(fixture: *UnitFixture) Sample {
        return tick(&fixture.io, &fixture.sampler);
    }
};

test "Sampler.sample when units run at startup" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft) ++
        buildFakeFilesForUnit(.monad_rpc);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    // The first tick watches, scans and reads.
    const first = fixture.sample();
    try testing.expectEqual(unit_reading, first.services.get(.monad_bft));
    try testing.expectEqual(unit_reading, first.services.get(.monad_rpc));
    try testing.expectEqual(null, first.services.get(.monad_execution));
    try testing.expect(fixture.sampler.cgroup_inotify.state == .reading);
    // Each tick reads the files again.
    files[2].contents = "usage_usec 150\n";
    const second = fixture.sample();
    try testing.expectEqual(150, second.services.get(.monad_bft).?.usage_usec);
    try testing.expectEqual(unit_reading, second.services.get(.monad_rpc));
}

test "Sampler.queue when a unit starts" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    testStopUnit(rows);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    // The startup scan gives each unit all its tries, one per deadline.
    const try_counts_remaining = &fixture.sampler.cgroup_open_try_counts_remaining;
    for (0..cgroup_open_try_count_max) |index| {
        try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
        const try_count_remaining = cgroup_open_try_count_max - 1 - index;
        try testing.expectEqual(try_count_remaining, try_counts_remaining.get(.monad_bft));
    }
    testStartUnit(rows);
    // The tick that sees the event opens no file yet.
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    try testing.expectEqual(0, fixture.sampler.cgroup_open_try_counts_remaining.get(.monad_bft));
}

test "Sampler.queue when a folder that is not a unit starts" {
    var files = [_]FakeFile{
        system_slice_file,
        .{ .path = cgroup_system_slice_path ++ "/foreign.service", .contents = null },
    };
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    // The tries of the startup scan run out.
    for (0..cgroup_open_try_count_max) |_| _ = fixture.sample();
    try testing.expect(fixture.sampler.cgroup_inotify.state == .reading);
    files[1].contents = "";
    files[1].replace_count += 1;
    // The event ends the read, and no unit gets a try.
    const sample = fixture.sample();
    try testing.expect(fixture.sampler.cgroup_inotify.state == .idle);
    const try_counts_remaining = &fixture.sampler.cgroup_open_try_counts_remaining.values;
    try testing.expectEqual(0, std.mem.max(u32, try_counts_remaining));
    for (sample.services.values) |reading| try testing.expectEqual(null, reading);
    // The next deadline arms the read again.
    _ = fixture.sample();
    try testing.expect(fixture.sampler.cgroup_inotify.state == .reading);
}

test "Sampler.complete when a read fails" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    // The failed read also closes the unit's files that read well.
    files[4].contents = null;
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    for (fixture.sampler.getFilesForUnit(.monad_bft)) |file| {
        try testing.expect(file.state == .closed);
    }
    // The one open try at the next deadline fails, and it leaves no file open.
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    for (fixture.sampler.getFilesForUnit(.monad_bft)) |file| {
        try testing.expect(file.state == .closed);
    }
    // The failed read gave only that one try.
    // The file that comes back stays unread.
    files[4].contents = unit_pids_current_text;
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
}

test "Sampler.queue when a unit restarts" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    testStartUnit(files[1..5]);
    files[2].contents = "usage_usec 5\n";
    // The old files fail to read, and the next deadline opens the new ones.
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    const reading = fixture.sample().services.get(.monad_bft).?;
    try testing.expectEqual(5, reading.usage_usec);
    try testing.expectEqual(unit_reading.thread_count, reading.thread_count);
}

test "Sampler.queue when a unit restarts after its reads" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    testStartUnit(rows);
    rows[3].contents = null;
    // The event comes while the old files are open.
    // The unit gets all its tries.
    fixture.io.submit();
    drain(&fixture.io, &fixture.sampler);
    try testing.expectEqual(
        cgroup_open_try_count_max,
        fixture.sampler.cgroup_open_try_counts_remaining.get(.monad_bft),
    );
    // The old reads fail, then the first try finds no `pids.current`.
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    rows[3].contents = unit_pids_current_text;
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
}

test "Sampler.queue when a unit restarts without an event" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    // A buffer smaller than one event fails the read (`fs/notify/inotify/inotify_user.c`).
    fixture.sampler.cgroup_inotify.buffer = fixture.sampler.cgroup_inotify_buffer[0..15];
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    testStartUnit(rows);
    rows[3].contents = null;
    // The restart's event is lost, as its read fails.
    fixture.io.submit();
    drain(&fixture.io, &fixture.sampler);
    try testing.expect(fixture.sampler.cgroup_inotify.state == .closed);
    fixture.sampler.cgroup_inotify.buffer = &fixture.sampler.cgroup_inotify_buffer;
    // The scan gives the unit its tries, as its open files are from the old run.
    // The old files fail to read, then the first try finds no `pids.current`.
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    rows[3].contents = unit_pids_current_text;
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
}

test "Sampler.queue when a file is missing" {
    // The file comes after 3 failed tries, and the 4th try opens it.
    // Or it comes after 4 failed tries, and no 5th try happens.
    const cases = [_]struct { try_count_failed: u32, reading: ?UnitReading }{
        .{ .try_count_failed = 3, .reading = unit_reading },
        .{ .try_count_failed = 4, .reading = null },
    };
    comptime assert(cgroup_open_try_count_max == 4);
    for (cases) |case| {
        var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
        const rows = files[1..5];
        testStopUnit(rows);
        var fixture: UnitFixture = undefined;
        fixture.init(&files, .{ .seed = 1 });
        defer fixture.deinit();

        _ = fixture.sample();
        testStartUnit(rows);
        rows[3].contents = null;
        // The first tick sees the event.
        for (0..1 + case.try_count_failed) |_| {
            try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
            for (fixture.sampler.getFilesForUnit(.monad_bft)) |file| {
                try testing.expect(file.state == .closed);
            }
        }
        rows[3].contents = unit_pids_current_text;
        for (0..2) |_| {
            try testing.expectEqual(case.reading, fixture.sample().services.get(.monad_bft));
        }
    }
}

test "Sampler.queue when the event queue overflows" {
    // The fake queues 4 folders, and the 5th makes the overflow event.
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
        var fixture: UnitFixture = undefined;
        fixture.init(&files, .{ .seed = 1 });
        defer fixture.deinit();

        _ = fixture.sample();
        for (0..case.unit_count_started) |index| testStartUnit(files[1 + 4 * index ..][0..4]);
        _ = fixture.sample();
        try testing.expectEqual(case.is_closed, fixture.sampler.cgroup_inotify.state == .closed);
        // After an overflow, the next deadline watches, scans and arms the read in one tick.
        const sample = fixture.sample();
        for (units, 0..) |unit, index| {
            const reading = if (index < case.unit_count_started) unit_reading else null;
            try testing.expectEqual(reading, sample.services.get(unit));
        }
        try testing.expect(fixture.sampler.cgroup_inotify.state == .reading);
    }
}

test "Sampler.queue when the instance cannot open" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    testStopUnit(rows);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1, .inotify_open_fail = true });
    defer fixture.deinit();

    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    testStartUnit(rows);
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    testStopUnit(rows);
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    testStartUnit(rows);
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    try testing.expect(fixture.sampler.cgroup_inotify.state == .closed);

    // The next deadline can watch the folder again.
    fixture.io.options.inotify_open_fail = false;
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    try testing.expect(fixture.sampler.cgroup_inotify.state == .reading);
    // The scan left the open unit its tries.
    // So a stop costs that many failed opens, then no more.
    testStopUnit(rows);
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    for (0..cgroup_open_try_count_max) |_| {
        try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    }
    for (0..2) |_| {
        const try_counts_remaining = &fixture.sampler.cgroup_open_try_counts_remaining;
        try testing.expectEqual(0, try_counts_remaining.get(.monad_bft));
        try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    }
    try testing.expect(fixture.sampler.cgroup_inotify.state == .reading);
}

test "Sampler.complete when the inotify read fails" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    const rows = files[1..5];
    testStopUnit(rows);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1 });
    defer fixture.deinit();

    // A buffer under the size of one event gives `EINVAL`
    // (`inotify_read` in `fs/notify/inotify/inotify_user.c`).
    fixture.sampler.cgroup_inotify.buffer = fixture.sampler.cgroup_inotify_buffer[0..15];
    // The tries of the startup scan run out.
    for (0..cgroup_open_try_count_max) |_| _ = fixture.sample();
    testStartUnit(rows);
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    try testing.expect(fixture.sampler.cgroup_inotify.state == .closed);
    // The next deadline watches again, and its scan finds the unit.
    fixture.sampler.cgroup_inotify.buffer = &fixture.sampler.cgroup_inotify_buffer;
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
    try testing.expect(fixture.sampler.cgroup_inotify.state == .reading);
    testStopUnit(rows);
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    testStartUnit(rows);
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    try testing.expect(fixture.sampler.cgroup_inotify.state == .idle);
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
}

test "Sampler.complete when a read fails while a sibling read runs" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1, .read_slow = .always });
    defer fixture.deinit();
    // A failed check still leaves no read pending for `deinit`.
    defer finish(&fixture.io, &fixture.sampler);

    // The three reads of the first tick are slow, and a wait ends the earliest.
    _ = fixture.sample();
    const unit_files = fixture.sampler.getFilesForUnit(.monad_bft);
    const done_index = done: for (0..2) |_| {
        fixture.io.submitAndWait(constants.tick_ms);
        drain(&fixture.io, &fixture.sampler);
        for (unit_files, 0..) |file, index| {
            if (file.state == .idle) break :done index;
        }
    } else return error.TestUnexpectedResult;

    // The next read of that file fails at once, and the others still run.
    files[2 + done_index].contents = null;
    fixture.io.options.read_slow = .never;
    try testing.expectEqual(null, fixture.sample().services.get(.monad_bft));
    try testing.expect(unit_files[done_index].state == .closed);
    var is_running = false;
    for (unit_files) |file| {
        try testing.expect(file.state != .idle);
        is_running = is_running or file.state == .reading;
    }
    try testing.expect(is_running);
    // A running read closes its file when it ends, though the file reads well.
    finish(&fixture.io, &fixture.sampler);
    for (unit_files) |file| try testing.expect(file.state == .closed);
    try testing.expectEqual(1, fixture.sampler.cgroup_open_try_counts_remaining.get(.monad_bft));
}

test "Sampler.sample when unit reads are late" {
    var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
    var fixture: UnitFixture = undefined;
    fixture.init(&files, .{ .seed = 1, .read_slow = .always });
    defer fixture.deinit();
    // A failed check still leaves no read pending for `deinit`.
    defer finish(&fixture.io, &fixture.sampler);

    // The files are open and have no value, so the unit is running.
    try testing.expectEqual(unit_reading_late, fixture.sample().services.get(.monad_bft));
    try testing.expectEqual(unit_reading_late, fixture.sample().services.get(.monad_bft));
    // Sample the late completions before queueing fresh reads.
    finish(&fixture.io, &fixture.sampler);
    const late = fixture.sampler.sample(fixture.io.readClockMs());
    try testing.expectEqual(unit_reading_late, late.services.get(.monad_bft));
    try testing.expectEqual(unit_reading, fixture.sample().services.get(.monad_bft));
}

test "Sampler.sample when the cpu.stat file fills the buffer" {
    comptime assert(cgroup_cpu_stat_size_max == 512);
    // The text ends with the usage line.
    // The second is 1 byte longer, so the read cuts the newline.
    const tail = "usage_usec 100\n";
    const cases = [_]struct { size: usize, usage_usec: ?u64 }{
        .{ .size = cgroup_cpu_stat_size_max, .usage_usec = 100 },
        .{ .size = cgroup_cpu_stat_size_max + 1, .usage_usec = null },
    };
    var text_buffer: [cgroup_cpu_stat_size_max + 1]u8 = undefined;
    for (cases) |case| {
        var files = [_]FakeFile{system_slice_file} ++ buildFakeFilesForUnit(.monad_bft);
        files[2].contents = fillText(&text_buffer, case.size, tail);
        var fixture: UnitFixture = undefined;
        fixture.init(&files, .{ .seed = 1 });
        defer fixture.deinit();

        const reading = fixture.sample().services.get(.monad_bft).?;
        try testing.expectEqual(case.usage_usec, reading.usage_usec);
    }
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
        var fixture: UnitFixture = undefined;
        fixture.init(&files, .{ .seed = 1 });
        defer fixture.deinit();

        const reading = fixture.sample().services.get(.monad_bft).?;
        try testing.expectEqual(case.memory_stat, reading.memory_stat);
    }
}

const metrics_port = (FakeServer{}).port;

/// This is a body with the uptime, which every response needs, and one more value.
const metrics_body =
    \\monad_total_uptime_us 412328239137
    \\monad_execution_ledger_block_num 126006777
    \\
;

const metrics_response_text = metrics.buildResponseText(metrics_body);

const response_text_not_found = "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n";

/// This is the header of `fillResponseText`, with six digits for any content length.
const response_header_format = "HTTP/1.1 200 OK\r\ncontent-length: {d: >6}\r\n\r\n";

const response_header_size = std.fmt.comptimePrint(response_header_format, .{0}).len;

/// This fills the buffer with a whole response: a line of `x`, then `metrics_body`.
fn fillResponseText(buffer: []u8) []const u8 {
    const body_size = buffer.len - response_header_size;
    assert(body_size < 1_000_000);
    const header = buffer[0..response_header_size];
    _ = std.fmt.bufPrint(header, response_header_format, .{body_size}) catch unreachable;
    _ = fillText(buffer[response_header_size..], body_size, metrics_body);
    return buffer;
}

/// This checks that a response holds the values of `metrics_body`.
fn expectMetrics(response: ?metrics.Response) !void {
    try testing.expect(response != null);
    const response_metrics = response.?.metrics;
    try testing.expectEqual(412328239137, response_metrics.get(.monad_total_uptime_us));
    try testing.expectEqual(126006777, response_metrics.get(.monad_execution_ledger_block_num));
}

/// This keeps the connection and its buffers at the same address throughout a test.
const ConnectionFixture = struct {
    io: IO,
    connection: Connection,

    /// This makes a fake kernel whose server sends `metrics_response_text`.
    fn init(fixture: *ConnectionFixture, options: io_simulated.Options) void {
        fixture.io = IO.init(&.{}, options);
        fixture.io.server = .{ .response = metrics_response_text };
        fixture.connection.init(metrics_port);
    }

    /// This cancels the operation in flight, so the socket can close.
    fn deinit(fixture: *ConnectionFixture) void {
        const io = &fixture.io;
        io.options.submit_partial = .never;
        fixture.complete();
        switch (fixture.connection.state) {
            .closed, .idle => {},
            .connecting, .sending, .receiving, .closing => {
                fixture.connection.queue(io, io.readClockMs());
                fixture.complete();
            },
        }
        fixture.connection.deinit(io);
        io.deinit();
    }

    /// This runs one tick as the loop will: wait, complete, take, then queue.
    fn request(fixture: *ConnectionFixture) ?metrics.Response {
        const io = &fixture.io;
        io.submitAndWait(constants.tick_ms);
        fixture.complete();
        const time_ms = io.readClockMs();
        const response = fixture.connection.take(time_ms);
        fixture.connection.queue(io, time_ms);
        fixture.complete();
        return response;
    }

    /// This submits, and completes until no completion is ready.
    fn complete(fixture: *ConnectionFixture) void {
        // At most a connect, a send and `receive_count_max` receives complete, then none is ready.
        for (0..receive_count_max + 3) |_| {
            fixture.io.submit();
            const completion = fixture.io.take() orelse return;
            fixture.connection.complete(&fixture.io, completion);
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
    var fixture: ConnectionFixture = undefined;
    fixture.init(.{ .seed = 1 });
    try testing.expectEqual(null, fixture.request());
    try testing.expect(fixture.connection.state == .idle);
    fixture.connection.deinit(&fixture.io);
    try testing.expectEqual(null, fixture.io.socket);
    // A closed connection has no socket to close.
    fixture.connection.init(metrics_port);
    fixture.connection.deinit(&fixture.io);
    fixture.io.deinit();
}

test "Connection.take" {
    var fixture: ConnectionFixture = undefined;
    fixture.init(.{ .seed = 1 });
    defer fixture.deinit();

    // The response of the last tick is taken once.
    try testing.expectEqual(null, fixture.request());
    const time_ms = fixture.io.readClockMs();
    try expectMetrics(fixture.connection.take(time_ms));
    try testing.expectEqual(null, fixture.connection.take(time_ms));
}

test "Connection.take when the response is old" {
    // A response is taken up to 3 ticks after its request.
    const cases = [_]struct { age_ms: u64, is_taken: bool }{
        .{ .age_ms = 3 * constants.tick_ms, .is_taken = true },
        .{ .age_ms = 3 * constants.tick_ms + 1, .is_taken = false },
    };
    for (cases) |case| {
        var fixture: ConnectionFixture = undefined;
        fixture.init(.{ .seed = 1 });
        defer fixture.deinit();

        try testing.expectEqual(null, fixture.request());
        const response = fixture.connection.take(fixture.io.readClockMs() + case.age_ms);
        try testing.expectEqual(case.is_taken, response != null);
        // The socket stays open for the next request.
        try testing.expect(fixture.connection.state == .idle);
        try testing.expectEqual(null, fixture.request());
        try expectMetrics(fixture.request());
    }
}

test "Connection.queue" {
    var fixture: ConnectionFixture = undefined;
    fixture.init(.{ .seed = 1 });
    defer fixture.deinit();

    // The first tick connects, and each later tick sends on the same socket.
    try testing.expectEqual(null, fixture.request());
    const state = fixture.connection.state;
    try testing.expect(state == .idle);
    for (0..2) |_| {
        try expectMetrics(fixture.request());
        try testing.expectEqual(state, fixture.connection.state);
    }
    try testing.expectEqual(3 * metrics_response_text.len, fixture.io.socket.?.replied_size);
}

test "Connection.queue when the socket cannot open" {
    var fixture: ConnectionFixture = undefined;
    fixture.init(.{ .seed = 1, .socket_fail = .always });
    defer fixture.deinit();

    try testing.expectEqual(null, fixture.request());
    try testing.expect(fixture.connection.state == .closed);
    // The next tick tries again.
    fixture.io.options.socket_fail = .never;
    try testing.expectEqual(null, fixture.request());
    try expectMetrics(fixture.request());
}

test "Connection.queue when the request is late" {
    // The connect waits, or the server never answers.
    const cases = [_]struct { server: FakeServer, state: std.meta.Tag(Connection.State) }{
        .{ .server = .{ .connect = .hang }, .state = .connecting },
        .{ .server = .{ .response = "" }, .state = .receiving },
    };
    for (cases) |case| {
        var fixture: ConnectionFixture = undefined;
        fixture.init(.{ .seed = 1 });
        defer fixture.deinit();
        fixture.io.server = case.server;

        try testing.expectEqual(null, fixture.request());
        try testing.expectEqual(case.state, std.meta.activeTag(fixture.connection.state));
        // The next tick cancels the request, and its completion closes the socket.
        try testing.expectEqual(null, fixture.request());
        try testing.expect(fixture.connection.state == .closed);
        try testing.expectEqual(null, fixture.io.socket);
        // The tick after connects again.
        fixture.io.server = .{ .response = metrics_response_text };
        try testing.expectEqual(null, fixture.request());
        try expectMetrics(fixture.request());
    }
}

test "Connection.queue when the kernel has not taken the request" {
    // The cancel finds the connect, or the send, still queued.
    for ([_]bool{ false, true }) |is_connected| {
        var fixture: ConnectionFixture = undefined;
        fixture.init(.{ .seed = 1 });
        defer fixture.deinit();
        const io = &fixture.io;
        const connection = &fixture.connection;

        const time_ms = io.readClockMs();
        connection.queue(io, time_ms);
        if (is_connected) {
            io.submit();
            connection.complete(io, io.take().?);
        }
        // With one request queued, the kernel takes none.
        io.options.submit_partial = .always;
        fixture.complete();
        try testing.expectEqual(1, io.queued_count);
        // Each tick cancels again, and finds nothing.
        for (0..2) |_| {
            connection.queue(io, time_ms);
            try testing.expect(connection.state == .closing);
            try testing.expectEqual(1, io.queued_count);
        }
        // The request is done once the kernel takes it, and its completion closes the socket.
        io.options.submit_partial = .never;
        fixture.complete();
        try testing.expect(connection.state == .closed);
        try testing.expectEqual(null, io.socket);
        try testing.expectEqual(null, fixture.request());
        try expectMetrics(fixture.request());
    }
}

test "Connection.queue when the faults are random" {
    // A value needs several draws without a fault, so rare faults leave many values.
    const rare: io_simulated.Chance = .{ .numerator = 1, .denominator = 10 };
    // Only the first two servers give a value.
    const servers = [_]FakeServer{
        .{ .response = metrics_response_text },
        .{ .response = metrics_response_text, .piece_size_max = 7 },
        .{ .connect = .refuse },
        .{ .connect = .hang },
        .{ .response = "" },
        .{ .response = metrics_response_text, .end = .{ .size = 10, .reset = true } },
        .{ .response = response_text_not_found },
    };
    for (seeds) |seed| {
        var fixture: ConnectionFixture = undefined;
        fixture.init(.{
            .seed = seed,
            .socket_fail = rare,
            .connect_slow = rare,
            .reply_slow = rare,
            .submit_partial = rare,
            .wait_early = rare,
            .wait_late = rare,
            .clock_jump = rare,
        });
        defer fixture.deinit();

        // A new server takes effect at the next connect.
        var generator: std.Random.DefaultPrng = .init(seed);
        var value_count: u32 = 0;
        for (0..tick_count) |_| {
            fixture.io.server = servers[generator.random().uintLessThan(usize, servers.len)];
            const response = fixture.request() orelse continue;
            try expectMetrics(response);
            value_count += 1;
        }
        try testing.expect(value_count > 0);
        try testing.expect(value_count < tick_count);
    }
}

test "Connection.complete" {
    var fixture: ConnectionFixture = undefined;
    fixture.init(.{ .seed = 1 });
    defer fixture.deinit();

    // The response comes in 3 pieces.
    fixture.io.server.piece_size_max = metrics_response_text.len / 3 + 1;
    try testing.expectEqual(null, fixture.request());
    try expectMetrics(fixture.request());
}

test "Connection.complete when the response has 256 pieces" {
    comptime assert(receive_count_max == 256);
    // Pieces of 1,024 bytes fill the largest response in 256 pieces, and of 1,023 in 257.
    const cases = [_]struct { piece_size_max: u32, is_whole: bool }{
        .{ .piece_size_max = 1024, .is_whole = true },
        .{ .piece_size_max = 1023, .is_whole = false },
    };
    var text_buffer: [constants.response_size_max]u8 = undefined;
    const text = fillResponseText(&text_buffer);
    for (cases) |case| {
        var fixture: ConnectionFixture = undefined;
        fixture.init(.{ .seed = 1 });
        defer fixture.deinit();
        fixture.io.server = .{ .response = text, .piece_size_max = case.piece_size_max };

        try testing.expectEqual(null, fixture.request());
        try testing.expectEqual(case.is_whole, fixture.connection.state == .idle);
        try testing.expectEqual(!case.is_whole, fixture.connection.state == .closed);
        try testing.expectEqual(case.is_whole, fixture.request() != null);
    }
}

test "Connection.complete when the server fails" {
    const ok = "HTTP/1.1 200 OK\r\n";
    const text = metrics_response_text;
    // The server ends at once, or after 10 bytes of the response, by a close or a reset.
    const close_at_once: FakeServer.End = .{ .size = 0, .reset = false };
    const reset_at_once: FakeServer.End = .{ .size = 0, .reset = true };
    const close_early: FakeServer.End = .{ .size = 10, .reset = false };
    const reset_early: FakeServer.End = .{ .size = 10, .reset = true };
    const content_length_size_max = constants.response_size_max - response_header_size;
    // This content length is 1 byte over what fits.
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
        var fixture: ConnectionFixture = undefined;
        fixture.init(.{ .seed = 1 });
        defer fixture.deinit();
        fixture.io.server = server;

        try testing.expectEqual(null, fixture.request());
        try testing.expect(fixture.connection.state == .closed);
        try testing.expectEqual(null, fixture.io.socket);
        // A good server gives a value from the next connect.
        fixture.io.server = .{ .response = metrics_response_text };
        try testing.expectEqual(null, fixture.request());
        try expectMetrics(fixture.request());
    }
}

test "Connection.complete when the server closes an idle connection" {
    // The server ends after its first response, by a close or a reset.
    for ([_]bool{ false, true }) |reset| {
        var fixture: ConnectionFixture = undefined;
        fixture.init(.{ .seed = 1 });
        defer fixture.deinit();
        const end: FakeServer.End = .{ .size = metrics_response_text.len, .reset = reset };
        fixture.io.server = .{ .response = metrics_response_text, .end = end };

        try testing.expectEqual(null, fixture.request());
        // The next request finds the end, so the socket closes.
        try expectMetrics(fixture.request());
        try testing.expect(fixture.connection.state == .closed);
        // The tick after connects again.
        try testing.expectEqual(null, fixture.request());
        try expectMetrics(fixture.request());
    }
}
