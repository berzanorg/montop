//! This reads the CPUs from `/proc/stat`, `/proc/loadavg`, the CPUID brand, and k10temp.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");

/// This fits 64 cores with 2 threads each, like a Threadripper PRO 7985WX.
pub const cpu_count_max = 128;

/// This makes 210 mean 2.10 busy CPUs.
pub const busy_count_scale = 2;

/// This is the longest CPUID brand, 3 leaves of 16 bytes (`arch/x86/kernel/cpu/common.c`).
pub const brand_size_max = 48;

/// This is the `cpu` line and the CPU count of one `/proc/stat` (`fs/proc/stat.c`).
pub const ProcStat = struct {
    /// This is time the CPUs spent working, in `USER_HZ` ticks of 1/100 s (`man 5 proc`).
    time_ticks_busy: u64,
    /// This is all time the CPUs spent, idle included.
    time_ticks_total: u64,
    /// This is `null` when the `cpuN` lines are cut or bad.
    cpu_count: ?u32,
};

/// This returns `null` without a whole `cpu` line.
/// A cut `cpuN` list only makes the count `null`.
pub fn parseProcStat(text: []const u8) ?ProcStat {
    const total_line, const rest = std.mem.cutScalar(u8, text, '\n') orelse return null;
    const fields = std.mem.cutPrefix(u8, total_line, "cpu ") orelse return null;
    const time_ticks = parseTimeTicks(fields) orelse return null;
    return .{
        .time_ticks_busy = time_ticks.busy,
        .time_ticks_total = time_ticks.total,
        .cpu_count = parseCpuCount(rest),
    };
}

/// This counts the `cpuN` lines, one per online CPU (`fs/proc/stat.c`).
/// The numbers rise and skip offline CPUs.
fn parseCpuCount(text: []const u8) ?u32 {
    var cpu_count: u32 = 0;
    var cpu_previous: ?u64 = null;
    var rest = text;
    while (std.mem.cutPrefix(u8, rest, "cpu")) |after_cpu| {
        const line, rest = std.mem.cutScalar(u8, after_cpu, '\n') orelse return null;
        const cpu_text, const fields = std.mem.cutScalar(u8, line, ' ') orelse return null;
        const cpu = stdx.parseDecimal(cpu_text) orelse return null;
        if (cpu >= cpu_count_max) return null;
        if (cpu_previous) |previous| {
            if (cpu <= previous) return null;
        }
        _ = parseTimeTicks(fields) orelse return null;
        cpu_previous = cpu;
        cpu_count += 1;
        assert(cpu_count <= cpu_count_max);
    }
    // The `intr` line comes after the last `cpuN` line, so the list is whole.
    return if (std.mem.startsWith(u8, rest, "intr ")) cpu_count else null;
}

/// This reads user, nice, system, idle, iowait, irq, softirq, and steal, the first 8 of 10 fields.
/// The last 2, guest time, are already inside user and nice (`fs/proc/stat.c`).
fn parseTimeTicks(fields_text: []const u8) ?struct { busy: u64, total: u64 } {
    var fields = std.mem.tokenizeScalar(u8, fields_text, ' ');
    var busy: u64 = 0;
    var idle: u64 = 0;
    for (1..11) |field_number| {
        const value = stdx.parseDecimal(fields.next() orelse return null) orelse return null;
        switch (field_number) {
            1, 2, 3, 6, 7, 8 => busy = std.math.add(u64, busy, value) catch return null,
            4, 5 => idle = std.math.add(u64, idle, value) catch return null,
            else => {},
        }
    }
    if (fields.next() != null) return null;
    return .{ .busy = busy, .total = std.math.add(u64, busy, idle) catch return null };
}

/// This returns the machine's thread count, like 453 in `6.19 6.26 6.26 7/453 281372`.
/// The kernel writes this line in `fs/proc/loadavg.c`.
pub fn parseThreadCount(text: []const u8) ?u32 {
    const line = std.mem.cutSuffix(u8, text, "\n") orelse return null;
    var fields = std.mem.splitScalar(u8, line, ' ');
    var field_list: [5][]const u8 = undefined;
    for (&field_list) |*field| field.* = fields.next() orelse return null;
    if (fields.next() != null) return null;

    const running_text, const total_text = std.mem.cutScalar(u8, field_list[3], '/') orelse
        return null;
    _ = stdx.parseDecimal(running_text) orelse return null;
    return std.math.cast(u32, stdx.parseDecimal(total_text) orelse return null);
}

/// This shortens the CPUID brand, like `AMD Ryzen 9 9955HX 16-Core Processor` to `Ryzen 9 9955HX`.
/// The result points into `model_buffer`.
/// It is `null` when a byte is not printable or no word is left.
pub fn parseModel(brand: []const u8, model_buffer: *[brand_size_max]u8) ?[]const u8 {
    assert(brand.len <= brand_size_max);
    const text = std.mem.trim(u8, std.mem.sliceTo(brand, 0), " ");
    for (text) |character| {
        if (!std.ascii.isPrint(character)) return null;
    }

    var model_size: usize = 0;
    var words = std.mem.tokenizeScalar(u8, text[vendorEnd(text)..], ' ');
    while (words.next()) |word_marked| {
        const word = withoutMark(word_marked);
        // This skips the word `CPU`, like in `Xeon(R) CPU E5-2680 v4`.
        if (word.len == 0 or std.mem.eql(u8, word, "CPU")) continue;
        if (isModelEnd(word)) break;
        if (model_size > 0) {
            model_buffer[model_size] = ' ';
            model_size += 1;
        }
        @memcpy(model_buffer[model_size..][0..word.len], word);
        model_size += word.len;
        assert(model_size <= text.len);
    }
    var model: []const u8 = model_buffer[0..model_size];
    if (std.mem.startsWith(u8, model, "Ryzen Threadripper")) model = model["Ryzen ".len..];
    return if (model.len == 0) null else model;
}

/// This returns where the vendor word ends, like after `13th Gen Intel(R)`, or 0 without one.
fn vendorEnd(text: []const u8) usize {
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        const name = withoutMark(word);
        if (std.mem.eql(u8, name, "AMD") or std.mem.eql(u8, name, "Intel")) return words.index;
    }
    return 0;
}

/// This drops a trademark mark, like `Core` from `Core(TM)`.
fn withoutMark(word: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, word, "(R)") orelse
        std.mem.cutSuffix(u8, word, "(TM)") orelse
        word;
}

/// This is a word where the model name ends, like `Processor`, `w/`, or `@`.
fn isModelEnd(word: []const u8) bool {
    if (std.mem.find(u8, word, "-Core") != null) return true;
    for ([_][]const u8{ "with", "w/", "Processor", "@" }) |end| {
        if (std.mem.eql(u8, word, end)) return true;
    }
    return false;
}

/// This is one reading of the `cpu` line.
pub const CpuSample = struct { time_ticks_busy: u64, time_ticks_total: u64 };

/// This holds what the CPU panel shows, each value `null` when unknown.
pub const Cpu = struct {
    model: ?[]const u8,
    count: ?u32,
    /// This is the number of busy CPUs, with `busy_count_scale` decimals.
    busy_count: ?u32,
    temperature_millicelsius: ?u32,
    thread_count: ?u32,

    comptime {
        assert(@sizeOf(Cpu) == 48);
    }

    pub fn fromSamples(samples: []const ?CpuSample, options: struct {
        model: ?[]const u8,
        count: ?u32,
        thread_count: ?u32,
        /// This holds Tctl, the `temp1_input` of each k10temp device (`drivers/hwmon/k10temp.c`).
        /// There is one device per CPU socket.
        temperatures_millicelsius: []const ?u32,
    }) Cpu {
        return .{
            .model = options.model,
            .count = options.count,
            .busy_count = busyCount(samples, options.count),
            .temperature_millicelsius = temperatureMax(options.temperatures_millicelsius),
            .thread_count = options.thread_count,
        };
    }
};

/// This is the busy share of the CPU time in the window, times the CPU count.
fn busyCount(samples: []const ?CpuSample, cpu_count: ?u32) ?u32 {
    assert(samples.len <= constants.sample_count_max);
    const count = cpu_count orelse return null;
    assert(count <= cpu_count_max);

    if (samples.len == 0) return null;
    const newest = samples[samples.len - 1] orelse return null;
    for (samples[0 .. samples.len - 1]) |sample| {
        const oldest = sample orelse continue;
        if (newest.time_ticks_busy < oldest.time_ticks_busy) return null;
        if (newest.time_ticks_total <= oldest.time_ticks_total) return null;
        const busy: u128 = newest.time_ticks_busy - oldest.time_ticks_busy;
        const total: u128 = newest.time_ticks_total - oldest.time_ticks_total;
        const busy_count_max: u32 = count * comptime std.math.pow(u32, 10, busy_count_scale);
        // The kernel's iowait can go down (`man 5 proc`), so the share can pass 1.
        const busy_count = @min(busy * busy_count_max / total, busy_count_max);
        // The clamp keeps this at most `busy_count_max`, which is a `u32`.
        return @intCast(busy_count);
    }
    return null;
}

/// This returns the hottest sensor, or `null` when one failed or there is none.
fn temperatureMax(temperatures_millicelsius: []const ?u32) ?u32 {
    var temperature_max: ?u32 = null;
    for (temperatures_millicelsius) |temperature| {
        const value = temperature orelse return null;
        temperature_max = @max(temperature_max orelse 0, value);
    }
    return temperature_max;
}

/// These are a node's `/proc/stat` lines, with the `intr` line cut short.
const proc_stat_text =
    \\cpu  535836247 222 120611099 931121361 106039696 0 9470089 0 0 0
    \\cpu0 111484 180 403658 107108780 76238 0 6145005 0 0 0
    \\cpu1 1187 0 107989706 1824 1 0 25551 0 0 0
    \\cpu2 105625359 0 2349234 11543 6233 0 22915 0 0 0
    \\cpu3 105552536 0 2428173 6287 6321 0 22224 0 0 0
    \\cpu4 105669990 0 2311877 6643 6447 0 20218 0 0 0
    \\cpu5 105514874 0 2463731 7932 6261 0 22391 0 0 0
    \\cpu6 107162561 0 504316 238744 53552 0 20859 0 0 0
    \\cpu7 575045 13 374199 89041658 78064 0 19912 0 0 0
    \\cpu8 1227151 1 345908 69490320 36427774 0 1888150 0 0 0
    \\cpu9 1210234 0 299857 83654825 22338123 0 506991 0 0 0
    \\cpu10 1366583 3 297600 87905021 17941769 0 159628 0 0 0
    \\cpu11 1420719 5 324763 76317134 29071569 0 435724 0 0 0
    \\cpu12 115220 12 132593 104346682 11352 0 17173 0 0 0
    \\cpu13 105833 3 123063 104383254 11541 0 14462 0 0 0
    \\cpu14 86426 1 141647 104209449 2053 0 133108 0 0 0
    \\cpu15 91038 2 120770 104391258 2390 0 15773 0 0 0
    \\intr 42581824224 36 5 0 0 0
    \\
;

const proc_stat_node: ProcStat = .{
    .time_ticks_busy = 665917657,
    .time_ticks_total = 1703078714,
    .cpu_count = 16,
};

test "parseProcStat" {
    try std.testing.expectEqual(proc_stat_node, parseProcStat(proc_stat_text));
}

test "parseProcStat when a line is bad" {
    const total = "cpu  1 2 3 4 5 6 7 8 9 10\n";
    const zeros = " 0 0 0 0 0 0 0 0 0 0\n";
    const cases = [_]struct { []const u8, ?u32 }{
        .{ total ++ "intr 0\n", 0 },
        .{ total ++ "cpu127" ++ zeros ++ "intr 0\n", 1 },
        .{ total ++ "cpu128" ++ zeros ++ "intr 0\n", null },
        .{ total ++ "cpu1" ++ zeros ++ "cpu1" ++ zeros ++ "intr 0\n", null },
        .{ total ++ "cpu2" ++ zeros ++ "cpu1" ++ zeros ++ "intr 0\n", null },
        .{ total ++ "cpu00" ++ zeros ++ "intr 0\n", null },
        .{ total ++ "cpu0 0 0 0 0 0 0 0 0 0\nintr 0\n", null },
        .{ total ++ "cpu0" ++ zeros ++ "intr", null },
        .{ total ++ "cpu0" ++ zeros ++ "ctxt 0\n", null },
    };
    for (cases) |case| {
        const text, const cpu_count = case;
        const expected: ProcStat = .{
            .time_ticks_busy = 27,
            .time_ticks_total = 36,
            .cpu_count = cpu_count,
        };
        try std.testing.expectEqual(expected, parseProcStat(text));
    }

    const totals_bad = [_][]const u8{
        "cpu  1 2 3 4 5 6 7 8 9\nintr 0\n",
        "cpu  1 2 3 4 5 6 7 8 9 10 11\nintr 0\n",
        "cpu  1 2 3 4 5 6 7 8 9 x\nintr 0\n",
        "cpu0 1 2 3 4 5 6 7 8 9 10\nintr 0\n",
        "cpu0 1 2 3 4 5 6 7 8 9\nintr 0\n",
        "cpu  18446744073709551615 1 0 0 0 0 0 0 0 0\nintr 0\n",
        "cpu  0 0 0 18446744073709551615 1 0 0 0 0 0\nintr 0\n",
        "cpu  18446744073709551615 0 0 1 0 0 0 0 0 0\nintr 0\n",
    };
    for (totals_bad) |text| try std.testing.expectEqual(null, parseProcStat(text));
}

test "parseProcStat when the text is cut" {
    var proc_stat_cut = proc_stat_node;
    proc_stat_cut.cpu_count = null;
    const total_line_size = std.mem.findScalar(u8, proc_stat_text, '\n').? + 1;
    const intr_start = std.mem.find(u8, proc_stat_text, "intr ").?;
    for (0..proc_stat_text.len) |size| {
        const expected: ?ProcStat = if (size < total_line_size)
            null
        else if (size < intr_start + "intr ".len)
            proc_stat_cut
        else
            proc_stat_node;
        try std.testing.expectEqual(expected, parseProcStat(proc_stat_text[0..size]));
    }
}

test "parseProcStat when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [proc_stat_text.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, proc_stat_text);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        const proc_stat = parseProcStat(&text_buffer) orelse continue;
        try std.testing.expect(proc_stat.time_ticks_busy <= proc_stat.time_ticks_total);
        try std.testing.expect((proc_stat.cpu_count orelse 0) <= cpu_count_max);
    }
}

test "parseThreadCount" {
    const cases = [_]struct { []const u8, ?u32 }{
        .{ "6.19 6.26 6.26 7/453 281372\n", 453 },
        .{ "0.00 0.00 0.00 0/1 1\n", 1 },
        .{ "0.52 0.58 0.59 3/4294967295 56789\n", 4294967295 },
        .{ "0.52 0.58 0.59 3/4294967296 56789\n", null },
        .{ "6.19 6.26 6.26 7/453 281372", null },
        .{ "6.19 6.26 6.26 7/453\n", null },
        .{ "6.19 6.26 6.26 7/453 281372 7\n", null },
        .{ "6.19 6.26 6.26 453 281372\n", null },
        .{ "6.19 6.26 6.26 x/453 281372\n", null },
        .{ "6.19 6.26 6.26 7/ 281372\n", null },
        .{ "", null },
    };
    for (cases) |case| {
        const text, const thread_count = case;
        try std.testing.expectEqual(thread_count, parseThreadCount(text));
    }
}

test "parseModel" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "AMD Ryzen 9 9955HX 16-Core Processor            ", "Ryzen 9 9955HX" },
        .{ "AMD Ryzen Threadripper PRO 7985WX 64-Cores", "Threadripper PRO 7985WX" },
        .{ "AMD EPYC 9575F 64-Core Processor", "EPYC 9575F" },
        .{ "AMD Ryzen 7 2700X Eight-Core Processor", "Ryzen 7 2700X" },
        .{ "AMD Ryzen 7 7840HS w/ Radeon 780M Graphics", "Ryzen 7 7840HS" },
        .{ "AMD Ryzen 5 3600 6-Core Processor\x00\x00\x00", "Ryzen 5 3600" },
        .{ "Intel(R) Xeon(R) Platinum 8375C CPU @ 2.90GHz", "Xeon Platinum 8375C" },
        .{ "Intel(R) Xeon(R) CPU E5-2680 v4 @ 2.40GHz", "Xeon E5-2680 v4" },
        .{ "      Intel(R) Xeon(R) CPU E5520  @ 2.27GHz", "Xeon E5520" },
        .{ "13th Gen Intel(R) Core(TM) i9-13900K", "Core i9-13900K" },
        .{ "Intel(R) Core(TM) Ultra 9 285K", "Core Ultra 9 285K" },
        .{ "AMD Ryzen (TM) 9 9955HX", "Ryzen 9 9955HX" },
        .{ "\x00\x00\x00\x00", null },
        .{ "AMD Ryzen 9\x01", null },
        .{ "AMD Processor", null },
    };
    var model_buffer: [brand_size_max]u8 = undefined;
    for (cases) |case| {
        const brand, const model = case;
        const result = parseModel(brand, &model_buffer);
        if (model) |expected| {
            const actual = result orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(expected, actual);
        } else {
            try std.testing.expectEqual(null, result);
        }
    }
}

test "Cpu.fromSamples" {
    const samples = [_]?CpuSample{
        null,
        .{ .time_ticks_busy = 1000, .time_ticks_total = 4000 },
        .{ .time_ticks_busy = 1200, .time_ticks_total = 4400 },
        .{ .time_ticks_busy = 1630, .time_ticks_total = 5200 },
    };
    const cpu = Cpu.fromSamples(&samples, .{
        .model = "Ryzen 9 9955HX",
        .count = 16,
        .thread_count = 453,
        .temperatures_millicelsius = &.{ 48125, 51000 },
    });
    const model = cpu.model orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Ryzen 9 9955HX", model);
    try std.testing.expectEqual(16, cpu.count);
    try std.testing.expectEqual(840, cpu.busy_count);
    try std.testing.expectEqual(51000, cpu.temperature_millicelsius);
    try std.testing.expectEqual(453, cpu.thread_count);
}

fn cpuSample(busy: u64, total: u64) ?CpuSample {
    return .{ .time_ticks_busy = busy, .time_ticks_total = total };
}

test "Cpu.fromSamples when a value is unknown" {
    const cases = [_]struct { []const ?CpuSample, ?u32, []const ?u32, ?u32, ?u32 }{
        .{ &.{}, 2, &.{}, null, null },
        .{ &.{cpuSample(1, 2)}, 2, &.{null}, null, null },
        .{ &.{ cpuSample(0, 0), null }, 2, &.{ 1, null }, null, null },
        .{ &.{ cpuSample(0, 0), cpuSample(50, 200) }, 2, &.{40000}, 50, 40000 },
        .{ &.{ cpuSample(0, 0), cpuSample(50, 200) }, null, &.{}, null, null },
        .{ &.{ cpuSample(0, 0), cpuSample(250, 200) }, 2, &.{}, 200, null },
        .{ &.{ cpuSample(9, 9), cpuSample(5, 20) }, 2, &.{}, null, null },
        .{ &.{ cpuSample(0, 9), cpuSample(5, 9) }, 2, &.{}, null, null },
    };
    for (cases) |case| {
        const samples, const count, const temperatures, const busy_count, const temperature = case;
        const cpu = Cpu.fromSamples(samples, .{
            .model = null,
            .count = count,
            .thread_count = null,
            .temperatures_millicelsius = temperatures,
        });
        try std.testing.expectEqual(busy_count, cpu.busy_count);
        try std.testing.expectEqual(temperature, cpu.temperature_millicelsius);
    }
}
