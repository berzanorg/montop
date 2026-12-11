//! This turns the cgroup files of the Monad services in `/sys/fs/cgroup/system.slice` into rows.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const stdx = @import("stdx.zig");

/// These are the systemd units that Monad installs, most important first.
/// The `monad-rpc` unit comes from https://github.com/category-labs/monad-services.
/// The other units come from https://github.com/category-labs/monad-bft.
pub const Unit = enum {
    monad_bft,
    monad_execution,
    monad_rpc,
    monad_cruft,
    monad_mpt,
    monad_execution_genesis,
    set_hugepages,
    monad_archiver,
    monad_checker,
    monad_indexer,
    monad_exec_events_uploader,
    monad_blockcapd,
    monad_ledger_tail,
    monad_txgen,

    /// This is the unit's name without `.service`, like `monad-bft`.
    pub fn name(unit: Unit) []const u8 {
        return unit_names.get(unit);
    }

    /// This returns the unit of a cgroup directory name, like `monad-bft.service`.
    pub fn fromDirectoryName(directory_name: []const u8) ?Unit {
        const unit_name = std.mem.cutSuffix(u8, directory_name, ".service") orelse return null;
        for (std.enums.values(Unit)) |unit| {
            if (std.mem.eql(u8, unit.name(), unit_name)) return unit;
        }
        return null;
    }
};

test "Unit.name" {
    try std.testing.expectEqualStrings("monad-bft", Unit.monad_bft.name());
    try std.testing.expectEqualStrings(
        "monad-exec-events-uploader",
        Unit.monad_exec_events_uploader.name(),
    );
}

/// This is the number of units, which bounds every loop over the rows.
pub const service_count = std.enums.values(Unit).len;

/// These are the tag names with dashes for underscores, like `monad-bft`.
const unit_names: std.EnumArray(Unit, []const u8) = names: {
    var names: std.EnumArray(Unit, []const u8) = undefined;
    for (std.enums.values(Unit)) |unit| {
        var text: [@tagName(unit).len]u8 = @tagName(unit)[0..].*;
        std.mem.replaceScalar(u8, &text, '_', '-');
        const text_final = text;
        names.set(unit, &text_final);
    }
    break :names names;
};

/// This is the size of the longest cgroup directory name, `monad-exec-events-uploader.service`.
const directory_name_size_max = size: {
    var unit_name_size_max = 0;
    for (unit_names.values) |unit_name| {
        unit_name_size_max = @max(unit_name_size_max, unit_name.len);
    }
    break :size unit_name_size_max + ".service".len;
};

/// This returns `usage_usec`, the CPU time of a cgroup from `cpu.stat` (`kernel/cgroup/rstat.c`).
/// It is `null` when the line is missing, repeated, or bad.
/// The other lines vary by kernel, so they are skipped.
pub fn parseCpuStat(text: []const u8) ?u64 {
    return stdx.parseKeyValue(.{ .text = text, .key = "usage_usec" });
}

/// This holds values from `memory.stat` under the kernel's names, in bytes (`mm/memcontrol.c`).
pub const MemoryStat = struct {
    anon: u64,
    /// This includes `shmem` (`mm/shmem.c`).
    file: u64,
    /// This includes the slab, kernel stacks, page tables, percpu, and vmalloc memory
    /// (`Documentation/admin-guide/cgroup-v2.rst`).
    kernel: u64,
    /// This is the memory of socket buffers, which is not in `kernel` (`mm/memcontrol.c`).
    sock: u64,
    shmem: u64,
    slab_reclaimable: u64,
};

/// This returns `null` when a key is missing or repeated, or a value is bad.
pub fn parseMemoryStat(text: []const u8) ?MemoryStat {
    var memory_stat: MemoryStat = undefined;
    inline for (comptime std.meta.fieldNames(MemoryStat)) |key| {
        const value = stdx.parseKeyValue(.{ .text = text, .key = key }) orelse return null;
        @field(memory_stat, key) = value;
    }
    return memory_stat;
}

/// This returns the task count of `pids.current` (`kernel/cgroup/pids.c`).
/// It is `null` unless the text is a `u32` and a newline.
pub fn parseThreadCount(text: []const u8) ?u32 {
    return std.math.cast(u32, stdx.parseDecimalLine(text) orelse return null);
}

test "parseThreadCount" {
    const cases = [_]struct { text: []const u8, thread_count: u32 }{
        .{ .text = "29\n", .thread_count = 29 },
        .{ .text = "0\n", .thread_count = 0 },
        .{ .text = "4294967295\n", .thread_count = std.math.maxInt(u32) },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.thread_count, parseThreadCount(case.text));
    }

    for ([_][]const u8{ "4294967296\n", "-1\n", "29", "" }) |text| {
        try std.testing.expectEqual(null, parseThreadCount(text));
    }
}

/// This is one reading of a unit's CPU time.
pub const ServiceSample = struct { time_ms: u64, usage_usec: ?u64 };

/// This holds one row of the services panel, with `null` for an unknown value.
pub const Service = struct {
    unit: Unit,
    /// This is the number of busy CPUs, with `cpu.busy_count_scale` decimals.
    cpu_busy_count: ?u32,
    memory_size_used: ?u64,
    memory_size_cache: ?u64,
    thread_count: ?u32,

    comptime {
        assert(@sizeOf(Service) == 56);
    }

    /// This returns `null` when the unit has no tasks.
    /// An unknown `thread_count` keeps the row, because its files are open.
    pub fn fromSamples(unit: Unit, samples: []const ServiceSample, options: struct {
        memory_stat: ?MemoryStat,
        thread_count: ?u32,
    }) ?Service {
        if (options.thread_count == 0) return null;
        return .{
            .unit = unit,
            .cpu_busy_count = calculateCpuBusyCount(samples),
            .memory_size_used = calculateMemorySizeUsed(options.memory_stat),
            .memory_size_cache = calculateMemorySizeCache(options.memory_stat),
            .thread_count = options.thread_count,
        };
    }
};

/// This is how many CPUs the unit kept busy, from its CPU time in the window.
/// A drop in the CPU time starts the window again.
/// A drop means the unit started again in a new cgroup.
/// Systemd deletes the empty cgroup of a stopped unit (`unit_prune_cgroup` in systemd's
/// `src/core/cgroup.c`).
/// A new cgroup's CPU time starts at 0 (`cgroup_create` in `kernel/cgroup/cgroup.c`).
/// The count is `null` when the newest sample is unknown, or no time passed in the window.
fn calculateCpuBusyCount(samples: []const ServiceSample) ?u32 {
    assert(samples.len <= constants.sample_count_max);
    for (0..samples.len -| 1) |index| assert(samples[index].time_ms <= samples[index + 1].time_ms);
    if (samples.len == 0) return null;
    const newest = samples[samples.len - 1];
    const usage_usec_newest = newest.usage_usec orelse return null;

    var window_start: ?struct { time_ms: u64, usage_usec: u64 } = null;
    var usage_usec_previous: ?u64 = null;
    for (samples) |sample| {
        const usage_usec = sample.usage_usec orelse continue;
        const starts_window = if (usage_usec_previous) |previous| usage_usec < previous else true;
        if (starts_window) window_start = .{ .time_ms = sample.time_ms, .usage_usec = usage_usec };
        usage_usec_previous = usage_usec;
    }
    // The newest sample has a value, so the loop always finds a start.
    const start = window_start.?;
    assert(start.usage_usec <= usage_usec_newest);

    const elapsed_ms = newest.time_ms - start.time_ms;
    const elapsed_us = std.math.mul(u64, elapsed_ms, std.time.us_per_ms) catch return null;
    // This is the CPU time used per second, in µs, with `busy_count_scale` decimals.
    const busy_us_per_second = stdx.calculatePerSecond(.{
        .earlier = start.usage_usec,
        .later = usage_usec_newest,
        .elapsed_us = elapsed_us,
        .scale = cpu.busy_count_scale,
    }) orelse return null;
    // One busy CPU uses 1,000,000 µs of CPU time per second.
    return std.math.cast(u32, busy_us_per_second / std.time.us_per_s);
}

/// This is the anonymous, shared, kernel, and socket memory, without the reclaimable slab.
/// It is `null` when the stat is unknown or the sum overflows, which only bad text can cause.
fn calculateMemorySizeUsed(memory_stat: ?MemoryStat) ?u64 {
    const stat = memory_stat orelse return null;
    // The kernel reads each counter on its own (`memcg_stat_format` in `mm/memcontrol.c`).
    // So `slab_reclaimable` can exceed `kernel`.
    const kernel = stat.kernel -| stat.slab_reclaimable;
    var size = stat.anon;
    for ([_]u64{ stat.shmem, kernel, stat.sock }) |part| {
        size = std.math.add(u64, size, part) catch return null;
    }
    return size;
}

/// This is the file pages and reclaimable slab, without shared memory, which cannot be dropped.
/// It is `null` when the stat is unknown or the sum overflows, which only bad text can cause.
fn calculateMemorySizeCache(memory_stat: ?MemoryStat) ?u64 {
    const stat = memory_stat orelse return null;
    // The kernel reads each counter on its own (`memcg_stat_format` in `mm/memcontrol.c`).
    // So `shmem` can exceed `file`.
    const file = stat.file -| stat.shmem;
    return std.math.add(u64, file, stat.slab_reclaimable) catch null;
}

/// This holds the machine's totals minus the rows, with `null` where any part is unknown.
pub const Others = struct {
    /// This is the number of busy CPUs, with `cpu.busy_count_scale` decimals.
    cpu_busy_count: ?u32,
    memory_size_used: ?u64,
    /// This includes the kernel's own threads (`fs/proc/loadavg.c`).
    thread_count: ?u32,

    comptime {
        assert(@sizeOf(Others) == 32);
    }

    /// This subtracts each row from the machine's values in `options`.
    pub fn fromServices(services: []const Service, options: struct {
        cpu_busy_count: ?u32,
        memory_size_used: ?u64,
        thread_count: ?u32,
    }) Others {
        assert(services.len <= service_count);
        var units: std.EnumSet(Unit) = .empty;
        var others: Others = .{
            .cpu_busy_count = options.cpu_busy_count,
            .memory_size_used = options.memory_size_used,
            .thread_count = options.thread_count,
        };
        for (services) |service| {
            assert(!units.contains(service.unit));
            units.insert(service.unit);
            // A unit without tasks has no row (`Service.fromSamples`).
            if (service.thread_count) |thread_count| assert(thread_count > 0);
            others.cpu_busy_count = subtract(u32, .{
                .whole = others.cpu_busy_count,
                .part = service.cpu_busy_count,
            });
            others.memory_size_used = subtract(u64, .{
                .whole = others.memory_size_used,
                .part = service.memory_size_used,
            });
            others.thread_count = subtract(u32, .{
                .whole = others.thread_count,
                .part = service.thread_count,
            });
        }
        return others;
    }
};

/// This is `whole - part`, or `null` when either is unknown.
fn subtract(comptime T: type, options: struct { whole: ?T, part: ?T }) ?T {
    const whole = options.whole orelse return null;
    const part = options.part orelse return null;
    // The machine and the units are read at different moments, so a part can exceed the whole.
    return whole -| part;
}

/// This sorts the rows by CPU use, most first, unknown last.
/// The rows come in `Unit` order, and rows with the same use keep it.
pub fn sort(services: []Service) void {
    assert(services.len <= service_count);
    for (0..services.len -| 1) |index| {
        assert(@backingInt(services[index].unit) < @backingInt(services[index + 1].unit));
    }
    // Insertion sort is stable, and fast enough for at most `service_count` rows.
    std.sort.insertion(Service, services, {}, isBusier);
}

/// This is true when `service` uses more CPU than `other`, with unknown as the least.
fn isBusier(_: void, service: Service, other: Service) bool {
    const cpu_busy_count = service.cpu_busy_count orelse return false;
    const cpu_busy_count_other = other.cpu_busy_count orelse return true;
    return cpu_busy_count > cpu_busy_count_other;
}

/// This is the size of the inotify read buffer.
/// It holds the longest event, so a read never fails with `EINVAL`
/// (`fs/notify/inotify/inotify_user.c`).
/// It also holds 64 events of the longest unit name.
/// More events wait for the next read.
pub const event_buffer_size = 4 * stdx.KiB;

const event_header_size = @sizeOf(linux.inotify_event);

/// This is `NAME_MAX` (`include/uapi/linux/limits.h`).
const file_name_size_max = 255;

/// This is the size the kernel gives a name: its bytes and a zero, rounded up to a multiple of
/// the header size (`round_event_name_len` in `fs/notify/inotify/inotify_user.c`).
fn calculateNameSizePadded(name_size: usize) usize {
    return std.mem.alignForward(usize, name_size + 1, event_header_size);
}

comptime {
    assert(event_buffer_size >= event_header_size + calculateNameSizePadded(file_name_size_max));
    const unit_event_size_max =
        event_header_size + calculateNameSizePadded(directory_name_size_max);
    assert(event_buffer_size / unit_event_size_max == 64);
}

/// This is the most events a buffer holds, each at least a header.
const event_count_max = event_buffer_size / event_header_size;

/// This holds the result of one read of inotify events on `system.slice`.
pub const UnitEvents = struct {
    /// These units had their cgroup directory created.
    units: std.EnumSet(Unit),
    /// This is true when an event has no name or the bytes are bad, so every unit needs a check.
    rescan: bool,
};

/// This returns the units whose cgroup directory was created.
/// An event without a name, like `IN_Q_OVERFLOW` or `IN_IGNORED`, sets `rescan`.
/// The kernel writes only whole events, each name padded with zeros
/// (`fs/notify/inotify/inotify_user.c`).
/// So only the bounds are checked, and a bad name matches no unit.
pub fn parseUnitEvents(events: []const u8) UnitEvents {
    assert(events.len <= event_buffer_size);
    var unit_events: UnitEvents = .{ .units = .empty, .rescan = false };
    var rest = events;
    var event_count: u32 = 0;
    while (rest.len > 0) : (event_count += 1) {
        assert(event_count < event_count_max);
        if (rest.len < event_header_size) {
            unit_events.rescan = true;
            break;
        }
        const event = std.mem.bytesToValue(linux.inotify_event, rest[0..event_header_size]);
        if (event.len > rest.len - event_header_size) {
            unit_events.rescan = true;
            break;
        }
        const name_field = rest[event_header_size..][0..event.len];
        rest = rest[event_header_size + event.len ..];

        if (event.len == 0) {
            unit_events.rescan = true;
            continue;
        }
        // The watch has only `IN_CREATE`, and Linux sends only the events of its mask.
        // So each event with a name is a creation (`fsnotify` in `fs/notify/fsnotify.c`).
        if (event.mask & linux.IN.ISDIR == 0) continue;
        const unit = Unit.fromDirectoryName(std.mem.sliceTo(name_field, 0)) orelse continue;
        unit_events.units.insert(unit);
    }
    return unit_events;
}

test "Unit.fromDirectoryName" {
    for (std.enums.values(Unit)) |unit| {
        var name_buffer: [directory_name_size_max]u8 = undefined;
        const directory_name = try std.fmt.bufPrint(&name_buffer, "{s}.service", .{unit.name()});
        try std.testing.expectEqual(unit, Unit.fromDirectoryName(directory_name));
    }
    for ([_][]const u8{
        "",
        ".service",
        "monad-bft",
        "monad_bft.service",
        "monad-bft.service.service",
        "monad-local-metrics.socket",
        "Monad-bft.service",
    }) |directory_name| {
        try std.testing.expectEqual(null, Unit.fromDirectoryName(directory_name));
    }
}

/// These lines come from a node's `cpu.stat` of `monad-bft`, without the cpu controller.
const cpu_stat_text =
    \\usage_usec 76337674361
    \\user_usec 63212582464
    \\system_usec 13125091896
    \\nice_usec 0
    \\
;

test "parseCpuStat" {
    try std.testing.expectEqual(76337674361, parseCpuStat(cpu_stat_text));
    try std.testing.expectEqual(
        std.math.maxInt(u64),
        parseCpuStat("usage_usec 18446744073709551615\n"),
    );
}

test "parseCpuStat when the cpu controller is on" {
    const text = cpu_stat_text ++
        \\nr_periods 0
        \\nr_throttled 0
        \\throttled_usec 0
        \\nr_bursts 0
        \\burst_usec 0
        \\
    ;
    try std.testing.expectEqual(76337674361, parseCpuStat(text));
}

test "parseCpuStat when a line is bad" {
    for ([_][]const u8{
        "",
        "user_usec 1\n",
        "usage_usec 1\nusage_usec 1\n",
        "usage_usec x\n",
        "usage_usec -1\n",
        "usage_usec 18446744073709551616\n",
        "usage_usec 1",
    }) |text| try std.testing.expectEqual(null, parseCpuStat(text));
}

test "parseCpuStat when the text is cut" {
    const usage_line_size = "usage_usec 76337674361\n".len;
    for (0..cpu_stat_text.len) |size| {
        const expected: ?u64 = if (size < usage_line_size) null else 76337674361;
        try std.testing.expectEqual(expected, parseCpuStat(cpu_stat_text[0..size]));
    }
}

test "parseCpuStat when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [cpu_stat_text.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, cpu_stat_text);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        const usage_usec = parseCpuStat(&text_buffer) orelse continue;
        _ = calculateCpuBusyCount(&.{
            .{ .time_ms = 0, .usage_usec = random.int(u64) },
            .{ .time_ms = 250, .usage_usec = usage_usec },
        });
    }
}

/// These lines come from a node's `memory.stat` of `monad-bft`, with some lines that montop skips.
const memory_stat_lines = [_][]const u8{
    "anon 334135296\n",
    "file 863453184\n",
    "kernel 436281344\n",
    "kernel_stack 458752\n",
    "pagetables 4685824\n",
    "percpu 544\n",
    "sock 8192\n",
    "vmalloc 0\n",
    "shmem 8192\n",
    "file_mapped 9043968\n",
    "slab_reclaimable 430512744\n",
    "slab_unreclaimable 446320\n",
    "slab 430959064\n",
    "numa_hint_faults 0\n",
};

fn joinLines(comptime lines: []const []const u8) []const u8 {
    var text: []const u8 = "";
    for (lines) |line| text = text ++ line;
    return text;
}

const memory_stat_text = joinLines(&memory_stat_lines);

const memory_stat_node: MemoryStat = .{
    .anon = 334135296,
    .file = 863453184,
    .kernel = 436281344,
    .sock = 8192,
    .shmem = 8192,
    .slab_reclaimable = 430512744,
};

test "parseMemoryStat" {
    try std.testing.expectEqual(memory_stat_node, parseMemoryStat(memory_stat_text));
}

test "parseMemoryStat when a key is missing or repeated" {
    inline for (memory_stat_lines, 0..) |line, index| {
        const is_read = @hasField(MemoryStat, std.mem.sliceTo(line, ' '));
        const expected: ?MemoryStat = if (is_read) null else memory_stat_node;
        const lines_missing = memory_stat_lines[0..index] ++ memory_stat_lines[index + 1 ..];
        const text_missing = comptime joinLines(lines_missing);
        try std.testing.expectEqual(expected, parseMemoryStat(text_missing));
        try std.testing.expectEqual(expected, parseMemoryStat(memory_stat_text ++ line));
    }
}

test "parseMemoryStat when the text is cut" {
    // This is the text up to the `slab_reclaimable` line, the last one that montop reads.
    const text_size_read = comptime joinLines(memory_stat_lines[0..11]).len;
    for (0..memory_stat_text.len) |size| {
        const expected: ?MemoryStat = if (size < text_size_read) null else memory_stat_node;
        try std.testing.expectEqual(expected, parseMemoryStat(memory_stat_text[0..size]));
    }
}

test "parseMemoryStat when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [memory_stat_text.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, memory_stat_text);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        const memory_stat = parseMemoryStat(&text_buffer) orelse continue;
        _ = Service.fromSamples(.monad_bft, &.{}, .{
            .memory_stat = memory_stat,
            .thread_count = 1,
        });
    }
}

test "Service.fromSamples" {
    const samples = [_]ServiceSample{
        .{ .time_ms = 0, .usage_usec = null },
        .{ .time_ms = 250, .usage_usec = 76_000_000_000 },
        .{ .time_ms = 1250, .usage_usec = 76_004_000_000 },
        .{ .time_ms = 2250, .usage_usec = 76_005_000_000 },
    };
    const service = Service.fromSamples(.monad_bft, &samples, .{
        .memory_stat = memory_stat_node,
        .thread_count = 29,
    });
    try std.testing.expectEqual(Service{
        .unit = .monad_bft,
        .cpu_busy_count = 250,
        .memory_size_used = 339920280,
        .memory_size_cache = 1293957736,
        .thread_count = 29,
    }, service);
}

test "Service.fromSamples when the window is full" {
    var samples: [constants.sample_count_max]ServiceSample = undefined;
    for (&samples, 0..) |*sample, index| {
        sample.* = .{ .time_ms = index * 250, .usage_usec = index * 250_000 };
    }
    const service = Service.fromSamples(.monad_bft, &samples, .{
        .memory_stat = null,
        .thread_count = 1,
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(100, service.cpu_busy_count);
}

test "Service.fromSamples when the unit is not running" {
    try std.testing.expectEqual(null, Service.fromSamples(.monad_bft, &.{}, .{
        .memory_stat = memory_stat_node,
        .thread_count = 0,
    }));
}

test "Service.fromSamples when a value is unknown" {
    const service = Service.fromSamples(.monad_rpc, &.{}, .{
        .memory_stat = null,
        .thread_count = null,
    });
    try std.testing.expectEqual(Service{
        .unit = .monad_rpc,
        .cpu_busy_count = null,
        .memory_size_used = null,
        .memory_size_cache = null,
        .thread_count = null,
    }, service);
}

test "Service.fromSamples when the CPU time is unknown" {
    for ([_][]const ServiceSample{
        &.{},
        &.{.{ .time_ms = 0, .usage_usec = 0 }},
        &.{
            .{ .time_ms = 0, .usage_usec = 0 },
            .{ .time_ms = 250, .usage_usec = null },
        },
        &.{
            .{ .time_ms = 0, .usage_usec = null },
            .{ .time_ms = 250, .usage_usec = 0 },
        },
        &.{
            .{ .time_ms = 0, .usage_usec = 0 },
            .{ .time_ms = 0, .usage_usec = 1000 },
        },
        &.{
            .{ .time_ms = 0, .usage_usec = 0 },
            .{ .time_ms = std.math.maxInt(u64), .usage_usec = 1000 },
        },
    }) |samples| {
        const service = Service.fromSamples(.monad_bft, samples, .{
            .memory_stat = null,
            .thread_count = 1,
        }) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(null, service.cpu_busy_count);
    }
}

test "Service.fromSamples when the CPU time goes down" {
    // The samples are 250 ms apart.
    const cases = [_]struct { usage_usec: []const ?u64, cpu_busy_count: ?u32 }{
        // Each gap after the drop has its own rate, so a window that starts one sample off fails.
        .{ .usage_usec = &.{ 900_000, 960_000, 10_000, 100_000, 130_000 }, .cpu_busy_count = 24 },
        .{ .usage_usec = &.{ 900_000, null, 10_000, 100_000, 130_000 }, .cpu_busy_count = 24 },
        // The last of two drops starts the window.
        .{ .usage_usec = &.{ 900_000, 20_000, 10_000, 100_000, 130_000 }, .cpu_busy_count = 24 },
        // The drop stays above the first sample.
        .{ .usage_usec = &.{ 100_000, 500_000, 200_000, 260_000 }, .cpu_busy_count = 24 },
        // The drop is the newest sample, so the window has no gap.
        .{ .usage_usec = &.{ 900_000, 960_000, 10_000 }, .cpu_busy_count = null },
        // An idle gap or an unknown sample is not a drop.
        .{ .usage_usec = &.{ 100_000, 100_000, 160_000 }, .cpu_busy_count = 12 },
        .{ .usage_usec = &.{ 100_000, null, 160_000 }, .cpu_busy_count = 12 },
    };
    for (cases) |case| {
        var sample_buffer: [constants.sample_count_max]ServiceSample = undefined;
        const samples = sample_buffer[0..case.usage_usec.len];
        for (samples, case.usage_usec, 0..) |*sample, usage_usec, index| {
            sample.* = .{ .time_ms = index * 250, .usage_usec = usage_usec };
        }
        const service = Service.fromSamples(.monad_bft, samples, .{
            .memory_stat = null,
            .thread_count = 1,
        }) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.cpu_busy_count, service.cpu_busy_count);
    }
}

test "Service.fromSamples when the busy count is too big" {
    const cases = [_]struct { usage_usec: u64, cpu_busy_count: ?u32 }{
        .{ .usage_usec = 42_949_672_950_000, .cpu_busy_count = std.math.maxInt(u32) },
        .{ .usage_usec = 42_949_672_960_000, .cpu_busy_count = null },
    };
    for (cases) |case| {
        const samples = [_]ServiceSample{
            .{ .time_ms = 0, .usage_usec = 0 },
            .{ .time_ms = 1000, .usage_usec = case.usage_usec },
        };
        const service = Service.fromSamples(.monad_bft, &samples, .{
            .memory_stat = null,
            .thread_count = 1,
        }) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.cpu_busy_count, service.cpu_busy_count);
    }
}

test "Service.fromSamples when the memory parts disagree" {
    const cases = [_]struct {
        shmem: u64,
        slab_reclaimable: u64,
        memory_size_used: u64,
        memory_size_cache: u64,
    }{
        // The slab exceeds the kernel memory.
        .{ .shmem = 4, .slab_reclaimable = 100, .memory_size_used = 8, .memory_size_cache = 106 },
        // The shared memory exceeds the file pages.
        .{ .shmem = 20, .slab_reclaimable = 1, .memory_size_used = 25, .memory_size_cache = 1 },
    };
    for (cases) |case| {
        const service = Service.fromSamples(.monad_bft, &.{}, .{
            .memory_stat = .{
                .anon = 1,
                .file = 10,
                .kernel = 2,
                .sock = 3,
                .shmem = case.shmem,
                .slab_reclaimable = case.slab_reclaimable,
            },
            .thread_count = 1,
        }) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.memory_size_used, service.memory_size_used);
        try std.testing.expectEqual(case.memory_size_cache, service.memory_size_cache);
    }
}

test "Service.fromSamples when the memory size is too big" {
    const max = std.math.maxInt(u64);
    const cases = [_]struct {
        anon: u64,
        file: u64,
        sock: u64,
        slab_reclaimable: u64,
        memory_size_used: ?u64,
        memory_size_cache: ?u64,
    }{
        .{
            .anon = max,
            .file = 0,
            .sock = 0,
            .slab_reclaimable = 0,
            .memory_size_used = max,
            .memory_size_cache = 0,
        },
        .{
            .anon = max,
            .file = max,
            .sock = 1,
            .slab_reclaimable = 0,
            .memory_size_used = null,
            .memory_size_cache = max,
        },
        .{
            .anon = 0,
            .file = max,
            .sock = 0,
            .slab_reclaimable = 1,
            .memory_size_used = 0,
            .memory_size_cache = null,
        },
    };
    for (cases) |case| {
        const service = Service.fromSamples(.monad_bft, &.{}, .{
            .memory_stat = .{
                .anon = case.anon,
                .file = case.file,
                .kernel = 0,
                .sock = case.sock,
                .shmem = 0,
                .slab_reclaimable = case.slab_reclaimable,
            },
            .thread_count = 1,
        }) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.memory_size_used, service.memory_size_used);
        try std.testing.expectEqual(case.memory_size_cache, service.memory_size_cache);
    }
}

fn buildServiceRow(options: struct { unit: Unit, cpu_busy_count: ?u32 }) Service {
    return .{
        .unit = options.unit,
        .cpu_busy_count = options.cpu_busy_count,
        .memory_size_used = 1000,
        .memory_size_cache = 0,
        .thread_count = 10,
    };
}

test "Others.fromServices" {
    const services = [_]Service{
        buildServiceRow(.{ .unit = .monad_bft, .cpu_busy_count = 250 }),
        buildServiceRow(.{ .unit = .monad_execution, .cpu_busy_count = 400 }),
    };
    const others = Others.fromServices(&services, .{
        .cpu_busy_count = 1000,
        .memory_size_used = 5000,
        .thread_count = 500,
    });
    try std.testing.expectEqual(Others{
        .cpu_busy_count = 350,
        .memory_size_used = 3000,
        .thread_count = 480,
    }, others);
}

test "Others.fromServices when there are no rows" {
    const others = Others.fromServices(&.{}, .{
        .cpu_busy_count = 1000,
        .memory_size_used = 5000,
        .thread_count = 500,
    });
    try std.testing.expectEqual(Others{
        .cpu_busy_count = 1000,
        .memory_size_used = 5000,
        .thread_count = 500,
    }, others);
}

test "Others.fromServices when a value is unknown" {
    const services = [_]Service{
        buildServiceRow(.{ .unit = .monad_bft, .cpu_busy_count = null }),
        buildServiceRow(.{ .unit = .monad_rpc, .cpu_busy_count = 100 }),
    };
    const others = Others.fromServices(&services, .{
        .cpu_busy_count = 1000,
        .memory_size_used = null,
        .thread_count = 500,
    });
    try std.testing.expectEqual(Others{
        .cpu_busy_count = null,
        .memory_size_used = null,
        .thread_count = 480,
    }, others);
}

test "Others.fromServices when the rows exceed the machine" {
    const services = [_]Service{
        buildServiceRow(.{ .unit = .monad_bft, .cpu_busy_count = 250 }),
    };
    const others = Others.fromServices(&services, .{
        .cpu_busy_count = 200,
        .memory_size_used = 999,
        .thread_count = 9,
    });
    try std.testing.expectEqual(Others{
        .cpu_busy_count = 0,
        .memory_size_used = 0,
        .thread_count = 0,
    }, others);
}

test "sort" {
    var services = [_]Service{
        buildServiceRow(.{ .unit = .monad_bft, .cpu_busy_count = 100 }),
        buildServiceRow(.{ .unit = .monad_execution, .cpu_busy_count = null }),
        buildServiceRow(.{ .unit = .monad_rpc, .cpu_busy_count = 300 }),
        buildServiceRow(.{ .unit = .monad_cruft, .cpu_busy_count = 0 }),
        buildServiceRow(.{ .unit = .monad_mpt, .cpu_busy_count = 100 }),
        buildServiceRow(.{ .unit = .set_hugepages, .cpu_busy_count = null }),
        buildServiceRow(.{ .unit = .monad_txgen, .cpu_busy_count = 0 }),
    };
    sort(&services);
    var units: [services.len]Unit = undefined;
    for (services, &units) |service, *unit| unit.* = service.unit;
    try std.testing.expectEqualSlices(Unit, &.{
        .monad_rpc,
        .monad_bft,
        .monad_mpt,
        .monad_cruft,
        .monad_txgen,
        .monad_execution,
        .set_hugepages,
    }, &units);
}

test "sort when there are few rows" {
    var services_none: [0]Service = .{};
    sort(&services_none);
    var services_one = [_]Service{buildServiceRow(.{ .unit = .monad_rpc, .cpu_busy_count = null })};
    sort(&services_one);
    try std.testing.expectEqual(Unit.monad_rpc, services_one[0].unit);
}

/// This returns one inotify event as the kernel writes it.
fn buildEvent(comptime options: struct { mask: u32, name: []const u8 }) []const u8 {
    comptime {
        const name_size =
            if (options.name.len == 0) 0 else calculateNameSizePadded(options.name.len);
        const event: linux.inotify_event = .{
            .wd = 1,
            .mask = options.mask,
            .cookie = 0,
            .len = name_size,
        };
        var bytes: [event_header_size + name_size]u8 = @splat(0);
        bytes[0..event_header_size].* = std.mem.toBytes(event);
        @memcpy(bytes[event_header_size..][0..options.name.len], options.name);
        const bytes_final = bytes;
        return &bytes_final;
    }
}

const mask_created = linux.IN.CREATE | linux.IN.ISDIR;

test "parseUnitEvents" {
    const events = comptime buildEvent(.{ .mask = mask_created, .name = "monad-bft.service" }) ++
        buildEvent(.{ .mask = mask_created, .name = "monad-execution.service" }) ++
        buildEvent(.{ .mask = mask_created, .name = "monad-bft.service" });
    try std.testing.expectEqual(UnitEvents{
        .units = .initMany(&.{ .monad_bft, .monad_execution }),
        .rescan = false,
    }, parseUnitEvents(events));
    try std.testing.expectEqual(
        UnitEvents{ .units = .empty, .rescan = false },
        parseUnitEvents(""),
    );
}

test "parseUnitEvents when an event has no name" {
    inline for ([_]u32{ linux.IN.Q_OVERFLOW, linux.IN.IGNORED }) |mask| {
        const events = comptime buildEvent(.{ .mask = mask, .name = "" }) ++
            buildEvent(.{ .mask = mask_created, .name = "monad-rpc.service" });
        try std.testing.expectEqual(UnitEvents{
            .units = .initOne(.monad_rpc),
            .rescan = true,
        }, parseUnitEvents(events));
    }
}

test "parseUnitEvents when an event is not a unit" {
    const events = comptime buildEvent(.{ .mask = linux.IN.CREATE, .name = "monad-bft.service" }) ++
        buildEvent(.{ .mask = mask_created, .name = "monad-local-metrics.socket" }) ++
        buildEvent(.{ .mask = mask_created, .name = "user.slice" });
    try std.testing.expectEqual(
        UnitEvents{ .units = .empty, .rescan = false },
        parseUnitEvents(events),
    );
}

/// This copies `event` into `event_buffer` until it is full, and returns the copies.
fn fillEvents(event_buffer: *[event_buffer_size]u8, event: []const u8) []const u8 {
    assert(event.len > 0);
    const event_count = event_buffer_size / event.len;
    for (0..event_count) |index| @memcpy(event_buffer[index * event.len ..][0..event.len], event);
    return event_buffer[0 .. event_count * event.len];
}

test "parseUnitEvents when the bytes are bad" {
    const event_good = comptime buildEvent(.{ .mask = mask_created, .name = "monad-rpc.service" });
    const event = comptime buildEvent(.{ .mask = mask_created, .name = "monad-bft.service" });
    var name_size_over = event[0..event.len].*;
    std.mem.bytesAsValue(linux.inotify_event, name_size_over[0..event_header_size]).len = 48;
    var event_buffer: [event_buffer_size]u8 = undefined;
    @memcpy(event_buffer[0..event_good.len], event_good);
    for ([_][]const u8{
        event[0 .. event_header_size - 1],
        event[0 .. event.len - 1],
        &name_size_over,
    }) |event_bad| {
        @memcpy(event_buffer[event_good.len..][0..event_bad.len], event_bad);
        const events = event_buffer[0 .. event_good.len + event_bad.len];
        try std.testing.expectEqual(UnitEvents{
            .units = .initOne(.monad_rpc),
            .rescan = true,
        }, parseUnitEvents(events));
    }
}

test "parseUnitEvents when the buffer is full" {
    var event_buffer: [event_buffer_size]u8 = undefined;
    const events = fillEvents(&event_buffer, comptime buildEvent(.{
        .mask = mask_created,
        .name = "monad-exec-events-uploader.service",
    }));
    try std.testing.expectEqual(event_buffer_size, events.len);
    try std.testing.expectEqual(UnitEvents{
        .units = .initOne(.monad_exec_events_uploader),
        .rescan = false,
    }, parseUnitEvents(events));

    const events_nameless = fillEvents(&event_buffer, comptime buildEvent(.{
        .mask = linux.IN.Q_OVERFLOW,
        .name = "",
    }));
    try std.testing.expectEqual(event_buffer_size, events_nameless.len);
    try std.testing.expectEqual(
        UnitEvents{ .units = .empty, .rescan = true },
        parseUnitEvents(events_nameless),
    );
}

test "parseUnitEvents when the bytes are damaged" {
    const events = comptime buildEvent(.{ .mask = mask_created, .name = "monad-bft.service" }) ++
        buildEvent(.{ .mask = mask_created, .name = "monad-execution-genesis.service" }) ++
        buildEvent(.{ .mask = linux.IN.Q_OVERFLOW, .name = "" });
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var event_buffer: [events.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&event_buffer, events);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            event_buffer[random.uintLessThan(usize, event_buffer.len)] = random.int(u8);
        }
        const size = random.uintAtMost(usize, event_buffer.len);
        const unit_events = parseUnitEvents(event_buffer[0..size]);
        // An event that names a unit takes a header and at least `monad-bft.service`.
        try std.testing.expect(unit_events.units.count() <= size / 33);
    }
}
