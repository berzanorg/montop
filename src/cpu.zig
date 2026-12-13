//! This makes `Cpu` from `/proc/stat`, `/proc/loadavg`, CPUID, and the k10temp and cpufreq files.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");

/// This fits 64 cores with 2 threads each, like a Threadripper PRO 7985WX.
pub const cpu_count_max = 128;

/// This makes 210 mean 2.10 busy CPUs.
pub const busy_count_scale = 2;

/// This makes 450 mean 4.50 GHz, since the readings are too rough for a third decimal.
pub const frequency_ghz_scale = 2;

/// This makes 4512 mean 45.12 °C, at most 0.005 °C off the reading.
/// The sensor counts in steps of 0.125 °C (`get_raw_temp` in `drivers/hwmon/k10temp.c`).
pub const temperature_celsius_scale = 2;

/// This is the longest CPUID brand, 3 leaves of 16 bytes (`arch/x86/kernel/cpu/common.c`).
pub const brand_size_max = 48;

/// This is the `cpu` line and the `cpuN` lines of one `/proc/stat` read (`fs/proc/stat.c`).
pub const ProcStat = struct {
    /// This is time the CPUs spent working, in `USER_HZ` ticks of 1/100 s (`man 5 proc`).
    time_ticks_busy: u64,
    /// This is all time the CPUs spent, idle included.
    time_ticks_total: u64,
    /// This is the number of online CPUs (`fs/proc/stat.c`).
    /// It is `null` when the `cpuN` lines are cut or bad.
    cpu_count: ?u32,
    /// This is each CPU's busy time by CPU number, `null` for an offline CPU or a bad list.
    cpu_time_ticks_busy: [cpu_count_max]?u64,
};

/// This returns `null` without a whole `cpu` line.
/// A cut or bad `cpuN` list still gives the `cpu` line, with `cpu_count` and each CPU `null`.
pub fn parseProcStat(text: []const u8) ?ProcStat {
    const total_line, const rest = std.mem.cutScalar(u8, text, '\n') orelse return null;
    const fields_text = std.mem.cutPrefix(u8, total_line, "cpu ") orelse return null;
    const time_ticks = parseTimeTicks(fields_text) orelse return null;
    var cpu_time_ticks_busy: [cpu_count_max]?u64 = @splat(null);
    const cpu_count = parseCpuLines(rest, &cpu_time_ticks_busy);
    if (cpu_count == null) cpu_time_ticks_busy = @splat(null);
    return .{
        .time_ticks_busy = time_ticks.busy,
        .time_ticks_total = time_ticks.total,
        .cpu_count = cpu_count,
        .cpu_time_ticks_busy = cpu_time_ticks_busy,
    };
}

/// This reads the `cpuN` lines, one per online CPU (`fs/proc/stat.c`), and returns their count.
/// The numbers rise and skip offline CPUs.
/// It sets only the CPUs it reads.
fn parseCpuLines(text: []const u8, cpu_time_ticks_busy: *[cpu_count_max]?u64) ?u32 {
    var cpu_count: u32 = 0;
    var cpu_previous: ?u64 = null;
    var rest = text;
    while (std.mem.cutPrefix(u8, rest, "cpu")) |after_cpu| {
        const line, rest = std.mem.cutScalar(u8, after_cpu, '\n') orelse return null;
        const cpu_text, const fields_text = std.mem.cutScalar(u8, line, ' ') orelse return null;
        const cpu_number = stdx.parseDecimal(cpu_text) orelse return null;
        if (cpu_number >= cpu_count_max) return null;
        if (cpu_previous) |previous| {
            if (cpu_number <= previous) return null;
        }
        cpu_time_ticks_busy[cpu_number] = (parseTimeTicks(fields_text) orelse return null).busy;
        cpu_previous = cpu_number;
        cpu_count += 1;
        assert(cpu_count <= cpu_count_max);
    }
    // The `intr` line comes after the last `cpuN` line, so the list is whole.
    return if (std.mem.startsWith(u8, rest, "intr ")) cpu_count else null;
}

/// This reads 10 fields and uses the first 8 (`man 5 proc`).
/// This counts `user`, `nice`, `system`, `irq`, `softirq`, and `steal` as busy.
/// It counts `idle` and `iowait` as idle.
/// The last 2, `guest` and `guest_nice`, are already inside `user` and `nice`
/// (`kernel/sched/cputime.c`).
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
pub fn parseLoadavg(text: []const u8) ?u32 {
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

/// This returns the Tctl reading in millidegrees Celsius, like 45125 in `45125\n`.
/// The kernel writes it with `%ld` (`drivers/hwmon/hwmon.c`).
/// A negative text gives `null`.
/// A 0 reading gives `null`.
/// Linux shows 0 for a Tctl below 0 (`k10temp_read_temp` in `drivers/hwmon/k10temp.c`).
/// Linux 6.12 and newer also show 0 when the sensor read fails (`read_tempreg_nb_zen`).
pub fn parseTemperature(text: []const u8) ?u32 {
    const temperature_millicelsius = stdx.parseDecimalLine(text) orelse return null;
    if (temperature_millicelsius == 0) return null;
    return std.math.cast(u32, temperature_millicelsius);
}

/// This returns a cpufreq frequency in kHz, like 2191312 in `2191312\n`.
/// The kernel writes it with `%u` (`drivers/cpufreq/cpufreq.c`).
pub fn parseFrequency(text: []const u8) ?u32 {
    return std.math.cast(u32, stdx.parseDecimalLine(text) orelse return null);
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
    var words = std.mem.tokenizeScalar(u8, text[findVendorEnd(text)..], ' ');
    while (words.next()) |word_marked| {
        const word = cutMark(word_marked);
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
fn findVendorEnd(text: []const u8) usize {
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        const name = cutMark(word);
        if (std.mem.eql(u8, name, "AMD") or std.mem.eql(u8, name, "Intel")) return words.index;
    }
    return 0;
}

/// This drops a final `(R)` or `(TM)`, like in `Core(TM)`.
fn cutMark(word: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, word, "(R)") orelse
        std.mem.cutSuffix(u8, word, "(TM)") orelse
        word;
}

/// This is true for a word that ends the model name, like `Processor`, `w/`, or `16-Core`.
fn isModelEnd(word: []const u8) bool {
    if (std.mem.find(u8, word, "-Core") != null) return true;
    for ([_][]const u8{ "with", "w/", "Processor", "@" }) |end| {
        if (std.mem.eql(u8, word, end)) return true;
    }
    return false;
}

/// A CPU that has not run for 20 ms shows one of these instead of its real frequency.
/// Linux 6.8 shows `cpuinfo_min_freq`, and later versions show `scaling_min_freq`.
/// The sources are `arch/x86/kernel/cpu/aperfmperf.c` and `drivers/cpufreq/amd-pstate.c`.
pub const FrequencyPlaceholders = struct { scaling_min_freq: u32, cpuinfo_min_freq: u32 };

/// This is the most that one CPU may add to a sum in one 250 ms tick.
/// A window has at most `sample_count_max` samples of at most `cpu_count_max` CPUs.
/// So a window adds less than 2^64, and newest minus oldest is exact even after a wrap.
/// A real CPU adds about 25 `USER_HZ` ticks times 5,000,000 kHz in one tick.
const khz_time_ticks_max = std.math.maxInt(u64) / (cpu_count_max * constants.sample_count_max);

comptime {
    assert(khz_time_ticks_max * cpu_count_max * constants.sample_count_max <= std.math.maxInt(u64));
}

/// These are running sums of the counted `scaling_cur_freq` readings.
/// They wrap, so a long run never overflows.
pub const FrequencySums = struct {
    /// This is the busy time of the counted readings.
    time_ticks: u64,
    /// This is each counted reading in kHz times its busy time.
    khz_time_ticks: u64,

    /// This adds each CPU's reading, weighted by its busy time since the previous tick.
    pub fn add(frequency_sums: FrequencySums, options: struct {
        proc_stat_previous: *const ProcStat,
        proc_stat: *const ProcStat,
        frequencies_khz: *const [cpu_count_max]?u32,
        /// This is all `null` on a machine without `amd-pstate-epp`, so nothing is counted.
        placeholders: *const [cpu_count_max]?FrequencyPlaceholders,
    }) FrequencySums {
        var frequency_sums_next = frequency_sums;
        for (0..cpu_count_max) |cpu_number| {
            const time_ticks_busy =
                options.proc_stat.cpu_time_ticks_busy[cpu_number] orelse continue;
            const time_ticks_busy_previous =
                options.proc_stat_previous.cpu_time_ticks_busy[cpu_number] orelse continue;
            const frequency_khz = options.frequencies_khz[cpu_number] orelse continue;
            const placeholders = options.placeholders[cpu_number] orelse continue;
            // A 0 reading is bad.
            if (frequency_khz == 0) continue;
            if (frequency_khz == placeholders.scaling_min_freq) continue;
            if (frequency_khz == placeholders.cpuinfo_min_freq) continue;

            // A busy time that went down is bad, so the CPU is skipped.
            const time_ticks =
                std.math.sub(u64, time_ticks_busy, time_ticks_busy_previous) catch continue;
            const khz_time_ticks = std.math.mul(u64, time_ticks, frequency_khz) catch continue;
            if (khz_time_ticks > khz_time_ticks_max) continue;
            assert(time_ticks <= khz_time_ticks);
            frequency_sums_next.time_ticks +%= time_ticks;
            frequency_sums_next.khz_time_ticks +%= khz_time_ticks;
        }
        return frequency_sums_next;
    }
};

/// This is one tick's `cpu` line and frequency sums.
pub const CpuSample = struct {
    time_ticks_busy: u64,
    time_ticks_total: u64,
    frequency_sums: FrequencySums,
};

/// This holds what the CPU panel shows, with `null` for an unknown value.
pub const Cpu = struct {
    model: ?[]const u8,
    count: ?u32,
    /// This is the number of busy CPUs, with `busy_count_scale` decimals.
    busy_count: ?u32,
    /// This is the average frequency of the CPUs while busy, with `frequency_ghz_scale` decimals.
    frequency_ghz: ?u32,
    /// This is the Tctl temperature, with `temperature_celsius_scale` decimals.
    temperature_celsius: ?u32,
    thread_count: ?u32,

    comptime {
        assert(@sizeOf(Cpu) == 56);
    }

    pub fn fromSamples(samples: []const ?CpuSample, options: struct {
        model: ?[]const u8,
        count: ?u32,
        thread_count: ?u32,
        /// This is Tctl, the `temp1_input` of the k10temp device (`drivers/hwmon/k10temp.c`).
        /// That device belongs to AMD node 0, PCI device `0000:00:18.3`.
        /// The kernel makes one k10temp device per AMD node (`k10temp_probe` in the same file).
        /// It is `null` when k10temp also serves AMD node 1, PCI device `0000:00:19.3`.
        /// With k10temp on AMD node 0 only, it shows node 0 even on two sockets.
        /// It is `null` below CPU family 19h.
        /// An Intel CPU has no k10temp device (`k10temp_id_table`), so it shows `null`.
        temperature_millicelsius: ?u32,
    }) Cpu {
        return .{
            .model = options.model,
            .count = options.count,
            .busy_count = calculateBusyCount(samples, options.count),
            .frequency_ghz = calculateFrequencyGhz(samples),
            .temperature_celsius = calculateTemperatureCelsius(options.temperature_millicelsius),
            .thread_count = options.thread_count,
        };
    }
};

/// This is the busy share of the CPU time in the window, times the CPU count.
fn calculateBusyCount(samples: []const ?CpuSample, cpu_count: ?u32) ?u32 {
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

/// This is the average reading in the window, each weighted by its CPU's busy time, rounded.
/// It is turbostat's `Bzy_MHz`, estimated without root.
fn calculateFrequencyGhz(samples: []const ?CpuSample) ?u32 {
    assert(samples.len <= constants.sample_count_max);
    if (samples.len == 0) return null;
    const newest = samples[samples.len - 1] orelse return null;
    for (samples[0 .. samples.len - 1]) |sample| {
        const oldest = sample orelse continue;
        const time_ticks: u128 =
            newest.frequency_sums.time_ticks -% oldest.frequency_sums.time_ticks;
        if (time_ticks == 0) return null;
        const khz_time_ticks: u128 =
            newest.frequency_sums.khz_time_ticks -% oldest.frequency_sums.khz_time_ticks;
        // Each counted reading is from 1 kHz to `maxInt(u32)` kHz, so the average is too.
        assert(khz_time_ticks >= time_ticks);
        assert(khz_time_ticks <= time_ticks * std.math.maxInt(u32));
        const khz_per_ghz = 1_000_000;
        const step_khz = khz_per_ghz / comptime std.math.pow(u128, 10, frequency_ghz_scale);
        const divisor = time_ticks * step_khz;
        // Adding half the divisor rounds to the nearest step.
        // The asserts keep the result at most 429497, which fits a `u32`.
        return @intCast((khz_time_ticks + divisor / 2) / divisor);
    }
    return null;
}

/// This drops the third decimal, like 45125 to 4512.
/// Rounding would be no closer, since every reading is a multiple of 125.
fn calculateTemperatureCelsius(temperature_millicelsius: ?u32) ?u32 {
    const millicelsius = temperature_millicelsius orelse return null;
    comptime assert(temperature_celsius_scale <= 3);
    return millicelsius / comptime std.math.pow(u32, 10, 3 - temperature_celsius_scale);
}

test "calculateTemperatureCelsius" {
    const cases = [_]struct { millicelsius: ?u32, celsius: ?u32 }{
        .{ .millicelsius = 45_125, .celsius = 4512 },
        .{ .millicelsius = 0, .celsius = 0 },
        .{ .millicelsius = std.math.maxInt(u32), .celsius = 429_496_729 },
        .{ .millicelsius = null, .celsius = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.celsius, calculateTemperatureCelsius(case.millicelsius));
    }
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
    .cpu_time_ticks_busy = buildCpuArray(u64, &.{
        6660327, 108016444, 107997508, 108002933, 108002085, 108000996, 107687736, 969169,
        3461210, 2017082,   1823814,   2181211,   264998,    243361,    361182,    227583,
    }),
};

/// This fills the first CPUs with `values` and the rest with `null`.
fn buildCpuArray(comptime T: type, values: []const ?T) [cpu_count_max]?T {
    assert(values.len <= cpu_count_max);
    var array: [cpu_count_max]?T = @splat(null);
    @memcpy(array[0..values.len], values);
    return array;
}

test "parseProcStat" {
    try std.testing.expectEqual(proc_stat_node, parseProcStat(proc_stat_text));
}

test "parseProcStat when a line is bad" {
    const fields_text = " 1 2 3 4 5 6 7 8 9 10\n";
    const total_line = "cpu " ++ fields_text;
    const fields_text_zero = " 0 0 0 0 0 0 0 0 0 0\n";
    var cpu_time_ticks_busy_last: [cpu_count_max]?u64 = @splat(null);
    cpu_time_ticks_busy_last[cpu_count_max - 1] = 27;
    const cases = [_]struct {
        text: []const u8,
        cpu_count: u32,
        cpu_time_ticks_busy: [cpu_count_max]?u64,
    }{
        .{ .text = total_line ++ "intr 0\n", .cpu_count = 0, .cpu_time_ticks_busy = @splat(null) },
        .{
            .text = total_line ++ "cpu127" ++ fields_text ++ "intr 0\n",
            .cpu_count = 1,
            .cpu_time_ticks_busy = cpu_time_ticks_busy_last,
        },
    };
    for (cases) |case| {
        const expected: ProcStat = .{
            .time_ticks_busy = 27,
            .time_ticks_total = 36,
            .cpu_count = case.cpu_count,
            .cpu_time_ticks_busy = case.cpu_time_ticks_busy,
        };
        try std.testing.expectEqual(expected, parseProcStat(case.text));
    }

    for ([_][]const u8{
        total_line ++ "cpu128" ++ fields_text_zero ++ "intr 0\n",
        total_line ++ "cpu1" ++ fields_text_zero ++ "cpu1" ++ fields_text_zero ++ "intr 0\n",
        total_line ++ "cpu2" ++ fields_text_zero ++ "cpu1" ++ fields_text_zero ++ "intr 0\n",
        total_line ++ "cpu00" ++ fields_text_zero ++ "intr 0\n",
        total_line ++ "cpu0 0 0 0 0 0 0 0 0 0\nintr 0\n",
        total_line ++ "cpu0" ++ fields_text_zero ++ "intr",
        total_line ++ "cpu0" ++ fields_text_zero ++ "ctxt 0\n",
    }) |text| {
        const expected: ProcStat = .{
            .time_ticks_busy = 27,
            .time_ticks_total = 36,
            .cpu_count = null,
            .cpu_time_ticks_busy = @splat(null),
        };
        try std.testing.expectEqual(expected, parseProcStat(text));
    }

    for ([_][]const u8{
        "cpu  1 2 3 4 5 6 7 8 9\nintr 0\n",
        "cpu  1 2 3 4 5 6 7 8 9 10 11\nintr 0\n",
        "cpu  1 2 3 4 5 6 7 8 9 x\nintr 0\n",
        "cpu0 1 2 3 4 5 6 7 8 9 10\nintr 0\n",
        "cpu0 1 2 3 4 5 6 7 8 9\nintr 0\n",
        "cpu  18446744073709551615 1 0 0 0 0 0 0 0 0\nintr 0\n",
        "cpu  0 0 0 18446744073709551615 1 0 0 0 0 0\nintr 0\n",
        "cpu  18446744073709551615 0 0 1 0 0 0 0 0 0\nintr 0\n",
    }) |text| try std.testing.expectEqual(null, parseProcStat(text));
}

test "parseProcStat when the text is cut" {
    var proc_stat_cut = proc_stat_node;
    proc_stat_cut.cpu_count = null;
    proc_stat_cut.cpu_time_ticks_busy = @splat(null);
    const total_line_size = comptime std.mem.findScalar(u8, proc_stat_text, '\n').? + 1;
    const intr_start = comptime std.mem.find(u8, proc_stat_text, "intr ").?;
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
        var cpu_count: u32 = 0;
        for (proc_stat.cpu_time_ticks_busy) |busy| {
            if (busy != null) cpu_count += 1;
        }
        try std.testing.expectEqual(proc_stat.cpu_count orelse 0, cpu_count);
    }
}

test "parseProcStat when the CPU count is at its limit" {
    // Each CPU's busy time is its number, so a line read into the wrong slot fails the test.
    const text = comptime text: {
        @setEvalBranchQuota(100_000);
        var text: []const u8 = "cpu  8128 0 0 0 0 0 0 0 0 0\n";
        for (0..cpu_count_max) |cpu_number| {
            text = text ++ std.fmt.comptimePrint(
                "cpu{d} {d} 0 0 0 0 0 0 0 0 0\n",
                .{ cpu_number, cpu_number },
            );
        }
        break :text text ++ "intr 0\n";
    };
    const proc_stat = parseProcStat(text) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(8128, proc_stat.time_ticks_busy);
    try std.testing.expectEqual(cpu_count_max, proc_stat.cpu_count);
    for (proc_stat.cpu_time_ticks_busy, 0..) |time_ticks_busy, cpu_number| {
        try std.testing.expectEqual(cpu_number, time_ticks_busy);
    }
}

test "parseLoadavg" {
    const cases = [_]struct { text: []const u8, thread_count: u32 }{
        .{ .text = "6.19 6.26 6.26 7/453 281372\n", .thread_count = 453 },
        .{ .text = "0.00 0.00 0.00 0/1 1\n", .thread_count = 1 },
        .{ .text = "0.52 0.58 0.59 3/4294967295 56789\n", .thread_count = 4294967295 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.thread_count, parseLoadavg(case.text));
    }

    for ([_][]const u8{
        "0.52 0.58 0.59 3/4294967296 56789\n",
        "6.19 6.26 6.26 7/453 281372",
        "6.19 6.26 6.26 7/453\n",
        "6.19 6.26 6.26 7/453 281372 7\n",
        "6.19 6.26 6.26 453 281372\n",
        "6.19 6.26 6.26 x/453 281372\n",
        "6.19 6.26 6.26 7/ 281372\n",
        "",
    }) |text| {
        try std.testing.expectEqual(null, parseLoadavg(text));
    }
}

test "parseTemperature" {
    const cases = [_]struct { text: []const u8, temperature_millicelsius: u32 }{
        .{ .text = "45125\n", .temperature_millicelsius = 45125 },
        .{ .text = "1\n", .temperature_millicelsius = 1 },
        .{ .text = "4294967295\n", .temperature_millicelsius = 4294967295 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.temperature_millicelsius, parseTemperature(case.text));
    }

    for ([_][]const u8{ "0\n", "4294967296\n", "-1000\n", "45125" }) |text| {
        try std.testing.expectEqual(null, parseTemperature(text));
    }
}

test "parseFrequency" {
    const cases = [_]struct { text: []const u8, frequency_khz: u32 }{
        .{ .text = "2191312\n", .frequency_khz = 2191312 },
        .{ .text = "4294967295\n", .frequency_khz = 4294967295 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.frequency_khz, parseFrequency(case.text));
    }

    for ([_][]const u8{ "4294967296\n", "2191312" }) |text| {
        try std.testing.expectEqual(null, parseFrequency(text));
    }
}

test "parseModel" {
    const cases = [_]struct { brand: []const u8, model: []const u8 }{
        .{ .brand = "AMD Ryzen 9 9955HX 16-Core Processor            ", .model = "Ryzen 9 9955HX" },
        .{
            .brand = "AMD Ryzen Threadripper PRO 7985WX 64-Cores",
            .model = "Threadripper PRO 7985WX",
        },
        .{ .brand = "AMD EPYC 9575F 64-Core Processor", .model = "EPYC 9575F" },
        .{ .brand = "AMD Ryzen 7 2700X Eight-Core Processor", .model = "Ryzen 7 2700X" },
        .{ .brand = "AMD Ryzen 7 7840HS w/ Radeon 780M Graphics", .model = "Ryzen 7 7840HS" },
        .{ .brand = "AMD Ryzen 5 3600 6-Core Processor\x00\x00\x00", .model = "Ryzen 5 3600" },
        .{
            .brand = "Intel(R) Xeon(R) Platinum 8375C CPU @ 2.90GHz",
            .model = "Xeon Platinum 8375C",
        },
        .{ .brand = "Intel(R) Xeon(R) CPU E5-2680 v4 @ 2.40GHz", .model = "Xeon E5-2680 v4" },
        .{ .brand = "      Intel(R) Xeon(R) CPU E5520  @ 2.27GHz", .model = "Xeon E5520" },
        .{ .brand = "13th Gen Intel(R) Core(TM) i9-13900K", .model = "Core i9-13900K" },
        .{ .brand = "Intel(R) Core(TM) Ultra 9 285K", .model = "Core Ultra 9 285K" },
        .{ .brand = "AMD Ryzen (TM) 9 9955HX", .model = "Ryzen 9 9955HX" },
    };
    var model_buffer: [brand_size_max]u8 = undefined;
    for (cases) |case| {
        const model = parseModel(case.brand, &model_buffer) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.model, model);
    }

    for ([_][]const u8{ "\x00\x00\x00\x00", "AMD Ryzen 9\x01", "AMD Processor" }) |brand| {
        try std.testing.expectEqual(null, parseModel(brand, &model_buffer));
    }
}

/// These are a node's placeholders, the same for every CPU.
const placeholders_node: FrequencyPlaceholders = .{
    .scaling_min_freq = 600_000,
    .cpuinfo_min_freq = 600_000,
};

const sums_zero: FrequencySums = .{ .time_ticks = 0, .khz_time_ticks = 0 };

const sums_max: FrequencySums = .{
    .time_ticks = std.math.maxInt(u64),
    .khz_time_ticks = std.math.maxInt(u64),
};

test "FrequencySums.add" {
    // These are two ticks of the node, 270 ms apart.
    // CPU 0 was busy but shows its placeholder.
    // CPUs 9, 11, 12, 14, and 15 were not busy.
    const proc_stat_previous: ProcStat = .{
        .time_ticks_busy = 0,
        .time_ticks_total = 0,
        .cpu_count = 16,
        .cpu_time_ticks_busy = buildCpuArray(u64, &.{
            7030368, 114905627, 114885532, 114891130, 114890306, 114889213, 114560877, 1014868,
            3649015, 2119631,   1917665,   2291079,   278445,    255442,    376663,    238459,
        }),
    };
    const proc_stat: ProcStat = .{
        .time_ticks_busy = 0,
        .time_ticks_total = 0,
        .cpu_count = 16,
        .cpu_time_ticks_busy = buildCpuArray(u64, &.{
            7030370, 114905654, 114885558, 114891156, 114890331, 114889239, 114560903, 1014869,
            3649018, 2119631,   1917666,   2291079,   278445,    255444,    376663,    238459,
        }),
    };
    const frequencies_khz = buildCpuArray(u32, &.{
        600000,  4557314, 4557316, 4557298, 4557299, 4557291, 4557297, 4553942,
        1866551, 4263502, 3359515, 4313461, 4310680, 4310775, 4312517, 4312273,
    });
    const placeholders_online: [16]?FrequencyPlaceholders = @splat(placeholders_node);
    const placeholders = buildCpuArray(FrequencyPlaceholders, &placeholders_online);
    // The node ran at 4.50 GHz.
    const cases = [_]struct { sums: FrequencySums, sums_next: FrequencySums }{
        .{ .sums = sums_zero, .sums_next = .{ .time_ticks = 163, .khz_time_ticks = 733073865 } },
        .{ .sums = sums_max, .sums_next = .{ .time_ticks = 162, .khz_time_ticks = 733073864 } },
    };
    for (cases) |case| {
        const sums_next = case.sums.add(.{
            .proc_stat_previous = &proc_stat_previous,
            .proc_stat = &proc_stat,
            .frequencies_khz = &frequencies_khz,
            .placeholders = &placeholders,
        });
        try std.testing.expectEqual(case.sums_next, sums_next);
    }
}

test "FrequencySums.add when a CPU is skipped" {
    // CPU 1 counts in every case: 2 ticks at 4.50 GHz.
    const sums_cpu_1: FrequencySums = .{ .time_ticks = 2, .khz_time_ticks = 9_000_000 };
    const frequency_khz = 4_500_000;

    // CPU 0 adds nothing when it is offline or its busy time did not grow.
    for ([_]struct { time_ticks_busy_previous: ?u64, time_ticks_busy: ?u64 }{
        .{ .time_ticks_busy_previous = null, .time_ticks_busy = 12 },
        .{ .time_ticks_busy_previous = 10, .time_ticks_busy = null },
        .{ .time_ticks_busy_previous = 12, .time_ticks_busy = 12 },
        .{ .time_ticks_busy_previous = 12, .time_ticks_busy = 10 },
    }) |busy| {
        const sums = addTwoCpus(.{
            .time_ticks_busy_previous = busy.time_ticks_busy_previous,
            .time_ticks_busy = busy.time_ticks_busy,
            .frequency_khz = frequency_khz,
            .placeholders = placeholders_node,
        });
        try std.testing.expectEqual(sums_cpu_1, sums);
    }

    // The reading is missing, 0, or one of two different placeholders.
    for ([_]?u32{ null, 0, 700_000, 600_000 }) |reading_khz| {
        const sums = addTwoCpus(.{
            .time_ticks_busy_previous = 10,
            .time_ticks_busy = 12,
            .frequency_khz = reading_khz,
            .placeholders = .{ .scaling_min_freq = 700_000, .cpuinfo_min_freq = 600_000 },
        });
        try std.testing.expectEqual(sums_cpu_1, sums);
    }

    // The CPU has no placeholders, as on a machine that is not supported.
    const sums_unsupported = addTwoCpus(.{
        .time_ticks_busy_previous = 10,
        .time_ticks_busy = 12,
        .frequency_khz = frequency_khz,
        .placeholders = null,
    });
    try std.testing.expectEqual(sums_cpu_1, sums_unsupported);

    // The product of busy time and reading is over the limit or a `u64`.
    for ([_]struct { time_ticks_busy: u64, frequency_khz: u32 }{
        .{ .time_ticks_busy = khz_time_ticks_max + 1, .frequency_khz = 1 },
        .{ .time_ticks_busy = std.math.maxInt(u64), .frequency_khz = 2 },
    }) |reading| {
        const sums = addTwoCpus(.{
            .time_ticks_busy_previous = 0,
            .time_ticks_busy = reading.time_ticks_busy,
            .frequency_khz = reading.frequency_khz,
            .placeholders = placeholders_node,
        });
        try std.testing.expectEqual(sums_cpu_1, sums);
    }

    // A product exactly at the limit still counts.
    const sums_max_counted = addTwoCpus(.{
        .time_ticks_busy_previous = 0,
        .time_ticks_busy = khz_time_ticks_max,
        .frequency_khz = 1,
        .placeholders = placeholders_node,
    });
    const sums_max_expected: FrequencySums = .{
        .time_ticks = khz_time_ticks_max + 2,
        .khz_time_ticks = khz_time_ticks_max + 9_000_000,
    };
    try std.testing.expectEqual(sums_max_expected, sums_max_counted);
}

/// This returns the sums of CPU 0 from `options` and CPU 1, which always counts.
fn addTwoCpus(options: struct {
    time_ticks_busy_previous: ?u64,
    time_ticks_busy: ?u64,
    frequency_khz: ?u32,
    placeholders: ?FrequencyPlaceholders,
}) FrequencySums {
    const proc_stat_previous: ProcStat = .{
        .time_ticks_busy = 0,
        .time_ticks_total = 0,
        .cpu_count = 2,
        .cpu_time_ticks_busy = buildCpuArray(u64, &.{ options.time_ticks_busy_previous, 10 }),
    };
    const proc_stat: ProcStat = .{
        .time_ticks_busy = 0,
        .time_ticks_total = 0,
        .cpu_count = 2,
        .cpu_time_ticks_busy = buildCpuArray(u64, &.{ options.time_ticks_busy, 12 }),
    };
    const frequencies_khz = buildCpuArray(u32, &.{ options.frequency_khz, 4_500_000 });
    const placeholders = buildCpuArray(
        FrequencyPlaceholders,
        &.{ options.placeholders, placeholders_node },
    );
    return sums_zero.add(.{
        .proc_stat_previous = &proc_stat_previous,
        .proc_stat = &proc_stat,
        .frequencies_khz = &frequencies_khz,
        .placeholders = &placeholders,
    });
}

test "Cpu.fromSamples" {
    const samples = [_]?CpuSample{
        null,
        .{
            .time_ticks_busy = 1000,
            .time_ticks_total = 4000,
            .frequency_sums = .{ .time_ticks = 100, .khz_time_ticks = 400_000_000 },
        },
        null,
        .{
            .time_ticks_busy = 1630,
            .time_ticks_total = 5200,
            .frequency_sums = .{ .time_ticks = 300, .khz_time_ticks = 1_300_000_000 },
        },
    };
    const cpu = Cpu.fromSamples(&samples, .{
        .model = "Ryzen 9 9955HX",
        .count = 16,
        .thread_count = 453,
        .temperature_millicelsius = 51000,
    });
    const model = cpu.model orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Ryzen 9 9955HX", model);
    try std.testing.expectEqual(16, cpu.count);
    try std.testing.expectEqual(840, cpu.busy_count);
    try std.testing.expectEqual(450, cpu.frequency_ghz);
    try std.testing.expectEqual(5100, cpu.temperature_celsius);
    try std.testing.expectEqual(453, cpu.thread_count);
}

test "Cpu.fromSamples when a value is unknown" {
    for ([_][]const ?CpuSample{
        &.{},
        &.{.{ .time_ticks_busy = 1, .time_ticks_total = 2, .frequency_sums = sums_zero }},
        &.{ .{ .time_ticks_busy = 0, .time_ticks_total = 0, .frequency_sums = sums_zero }, null },
        &.{
            .{ .time_ticks_busy = 9, .time_ticks_total = 9, .frequency_sums = sums_zero },
            .{ .time_ticks_busy = 5, .time_ticks_total = 20, .frequency_sums = sums_zero },
        },
        &.{
            .{ .time_ticks_busy = 0, .time_ticks_total = 9, .frequency_sums = sums_zero },
            .{ .time_ticks_busy = 5, .time_ticks_total = 9, .frequency_sums = sums_zero },
        },
    }) |samples| {
        const cpu = Cpu.fromSamples(samples, .{
            .model = null,
            .count = 2,
            .thread_count = null,
            .temperature_millicelsius = null,
        });
        try std.testing.expectEqual(null, cpu.busy_count);
        try std.testing.expectEqual(null, cpu.frequency_ghz);
    }

    const sample_oldest: CpuSample = .{
        .time_ticks_busy = 0,
        .time_ticks_total = 0,
        .frequency_sums = sums_zero,
    };
    const time_ticks_total = 200;
    const cases = [_]struct { time_ticks_busy: u64, count: ?u32, busy_count: ?u32 }{
        .{ .time_ticks_busy = 0, .count = 2, .busy_count = 0 },
        .{ .time_ticks_busy = 50, .count = 2, .busy_count = 50 },
        .{ .time_ticks_busy = 50, .count = null, .busy_count = null },
        .{ .time_ticks_busy = 250, .count = 2, .busy_count = 200 },
    };
    for (cases) |case| {
        const sample_newest: CpuSample = .{
            .time_ticks_busy = case.time_ticks_busy,
            .time_ticks_total = time_ticks_total,
            .frequency_sums = sums_zero,
        };
        const cpu = Cpu.fromSamples(&.{ sample_oldest, sample_newest }, .{
            .model = null,
            .count = case.count,
            .thread_count = null,
            .temperature_millicelsius = null,
        });
        try std.testing.expectEqual(case.busy_count, cpu.busy_count);
    }
}

test "Cpu.fromSamples when the frequency is at a limit" {
    const cases = [_]struct {
        sums_oldest: FrequencySums,
        sums_newest: FrequencySums,
        frequency_ghz: ?u32,
    }{
        .{
            .sums_oldest = sums_zero,
            .sums_newest = .{ .time_ticks = 1, .khz_time_ticks = 4_494_999 },
            .frequency_ghz = 449,
        },
        .{
            .sums_oldest = sums_zero,
            .sums_newest = .{ .time_ticks = 1, .khz_time_ticks = 4_495_000 },
            .frequency_ghz = 450,
        },
        .{
            .sums_oldest = sums_max,
            .sums_newest = .{ .time_ticks = 0, .khz_time_ticks = 4_499_999 },
            .frequency_ghz = 450,
        },
        .{
            .sums_oldest = sums_zero,
            .sums_newest = .{ .time_ticks = 0, .khz_time_ticks = 4_500_000 },
            .frequency_ghz = null,
        },
        .{
            .sums_oldest = sums_zero,
            .sums_newest = .{ .time_ticks = 1, .khz_time_ticks = std.math.maxInt(u32) },
            .frequency_ghz = 429_497,
        },
    };
    for (cases) |case| {
        const cpu = Cpu.fromSamples(&.{
            .{ .time_ticks_busy = 0, .time_ticks_total = 0, .frequency_sums = case.sums_oldest },
            .{ .time_ticks_busy = 0, .time_ticks_total = 0, .frequency_sums = case.sums_newest },
        }, .{
            .model = null,
            .count = null,
            .thread_count = null,
            .temperature_millicelsius = null,
        });
        try std.testing.expectEqual(case.frequency_ghz, cpu.frequency_ghz);
    }
}

test "Cpu.fromSamples when the window is full" {
    // The CPUs work in the first 6 of 12 gaps only, at 3 GHz in the first gap and 4.5 GHz after.
    // So a rate that does not span the whole window fails the test.
    comptime assert(constants.sample_count_max == 13);
    const time_ticks_gap = cpu_count_max * 25;
    var samples: [constants.sample_count_max]?CpuSample = undefined;
    for (&samples, 0..) |*sample, index| {
        const gap_count_busy: u64 = @min(index, 6);
        const time_ticks_busy = gap_count_busy * time_ticks_gap;
        sample.* = .{
            .time_ticks_busy = time_ticks_busy,
            .time_ticks_total = index * time_ticks_gap,
            .frequency_sums = .{
                .time_ticks = time_ticks_busy,
                .khz_time_ticks = time_ticks_busy * 4_500_000 -| time_ticks_gap * 1_500_000,
            },
        };
    }
    const cpu = Cpu.fromSamples(&samples, .{
        .model = null,
        .count = cpu_count_max,
        .thread_count = null,
        .temperature_millicelsius = null,
    });
    try std.testing.expectEqual(6400, cpu.busy_count);
    try std.testing.expectEqual(425, cpu.frequency_ghz);
}
