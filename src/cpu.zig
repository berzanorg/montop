//! This makes `Cpu` from `/proc/stat`, `/proc/loadavg`, `/proc/pressure/cpu`, CPUID,
//! and the k10temp and cpufreq files.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");

/// This is 64 cores of 2 threads, like a Threadripper PRO 7985WX.
pub const cpu_count_max = 64 * 2;

/// This makes 2100 mean 2.100 busy CPUs, so one step is 0.1 % of a CPU.
pub const busy_count_scale = 3;

/// This makes 450 mean 4.50 GHz, since the readings are too rough for a third decimal.
pub const frequency_ghz_scale = 2;

/// This makes 4512 mean 45.12 °C, at most 0.005 °C off the reading.
/// The sensor counts in steps of 0.125 °C (`get_raw_temp` in `drivers/hwmon/k10temp.c`).
pub const temperature_celsius_scale = 2;

/// This is 3 CPUID brand leaves of 16 bytes (`arch/x86/kernel/cpu/common.c`).
pub const brand_size_max = 3 * 16;

/// This is the `cpu` line and the `cpuN` lines of one `/proc/stat` read (`fs/proc/stat.c`).
pub const ProcStat = struct {
    /// This is time the CPUs spent working, in `USER_HZ` ticks of 1/100 s (`man 5 proc`).
    time_ticks_busy: u64,
    /// This is all time the CPUs spent, idle included.
    time_ticks_total: u64,
    /// This is the number of online CPUs, `null` when the `cpuN` lines are cut or bad.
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
    var cpu_number_min: u64 = 0;
    var rest = text;
    while (std.mem.cutPrefix(u8, rest, "cpu")) |after_cpu| {
        const line, rest = std.mem.cutScalar(u8, after_cpu, '\n') orelse return null;
        const cpu_text, const fields_text = std.mem.cutScalar(u8, line, ' ') orelse return null;
        const cpu_number = stdx.parseDecimal(cpu_text) orelse return null;
        if (cpu_number < cpu_number_min or cpu_number >= cpu_count_max) return null;
        cpu_time_ticks_busy[cpu_number] = (parseTimeTicks(fields_text) orelse return null).busy;
        cpu_number_min = cpu_number + 1;
        cpu_count += 1;
        assert(cpu_count <= cpu_count_max);
    }
    // The `intr` line comes after the last `cpuN` line, so the list is whole.
    return if (std.mem.startsWith(u8, rest, "intr ")) cpu_count else null;
}

/// This reads 10 fields and uses the first 8 (`man 5 proc`).
/// It counts `user`, `nice`, `system`, `irq`, `softirq`, and `steal` as busy.
/// It counts `idle` and `iowait` as idle.
/// The last 2, `guest` and `guest_nice`, are inside `user` and `nice` (`kernel/sched/cputime.c`).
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

/// This returns the machine's thread count, like 453 in `7/453` (`fs/proc/loadavg.c`).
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
/// A negative or 0 reading gives `null`.
/// Linux shows 0 for a Tctl below 0 and, from 6.11, for a failed read (`drivers/hwmon/k10temp.c`).
pub fn parseTemperature(text: []const u8) ?u32 {
    const temperature_millicelsius = stdx.parseDecimalLine(text) orelse return null;
    if (temperature_millicelsius == 0) return null;
    return std.math.cast(u32, temperature_millicelsius);
}

/// This returns the `some` line's total, the µs that some task waited for a CPU since boot.
/// Linux writes it with `%llu` (`psi_show` in `kernel/sched/psi.c`).
pub fn parsePressure(text: []const u8) ?u64 {
    const line, _ = std.mem.cutScalar(u8, text, '\n') orelse return null;
    const fields_text = std.mem.cutPrefix(u8, line, "some ") orelse return null;
    _, const total_text = std.mem.cut(u8, fields_text, " total=") orelse return null;
    return stdx.parseDecimal(total_text);
}

/// This returns a cpufreq frequency in kHz, like 2191312 in `2191312\n`.
/// The kernel writes it with `%u` (`drivers/cpufreq/cpufreq.c`).
pub fn parseFrequency(text: []const u8) ?u32 {
    return std.math.cast(u32, stdx.parseDecimalLine(text) orelse return null);
}

/// This shortens an AMD brand, like `AMD Ryzen 9 9955HX 16-Core Processor` to `Ryzen 9 9955HX`.
/// It keeps AMD's spelling, so a new family shows as AMD writes it.
/// The result points into `model_buffer`.
/// It is `null` for another vendor, a byte that is not printable, or no word left.
pub fn parseModel(brand: []const u8, model_buffer: *[brand_size_max]u8) ?[]const u8 {
    assert(brand.len <= brand_size_max);
    const text = std.mem.sliceTo(brand, 0);
    for (text) |character| {
        if (!std.ascii.isPrint(character)) return null;
    }
    const model_text = std.mem.cutPrefix(u8, text, "AMD ") orelse return null;

    var model_size: usize = 0;
    var words = std.mem.tokenizeScalar(u8, model_text, ' ');
    while (words.next()) |word| {
        if (isModelEnd(word)) break;
        if (model_size > 0) {
            model_buffer[model_size] = ' ';
            model_size += 1;
        }
        @memcpy(model_buffer[model_size..][0..word.len], word);
        model_size += word.len;
        assert(model_size <= model_text.len);
    }
    var model: []const u8 = model_buffer[0..model_size];
    if (std.mem.startsWith(u8, model, "Ryzen Threadripper")) model = model["Ryzen ".len..];
    return if (model.len == 0) null else model;
}

/// This is true for a word that ends the model name, like `16-Core`, `Processor`, `w/`, or `with`.
fn isModelEnd(word: []const u8) bool {
    if (std.mem.find(u8, word, "-Core") != null) return true;
    for ([_][]const u8{ "Processor", "w/", "with" }) |end| {
        if (std.mem.eql(u8, word, end)) return true;
    }
    return false;
}

/// These are what a CPU shows instead of its real frequency when it has not run for 20 ms.
/// Linux 6.8 shows `cpuinfo_min_freq`, and later versions show `scaling_min_freq`.
/// The sources are `arch/x86/kernel/cpu/aperfmperf.c` and `drivers/cpufreq/amd-pstate.c`.
pub const FrequencyPlaceholders = struct { scaling_min_freq: u32, cpuinfo_min_freq: u32 };

/// This is the most that one CPU may add to a sum in one tick.
/// It keeps a whole window below 2^64, so newest minus oldest is exact even after a wrap.
/// A real CPU adds about 10 `USER_HZ` ticks times 5,000,000 kHz in one tick.
const khz_time_ticks_max = std.math.maxInt(u64) / (cpu_count_max * constants.sample_count_max);

comptime {
    assert(khz_time_ticks_max * cpu_count_max * constants.sample_count_max <= std.math.maxInt(u64));
}

/// These are wrapping running sums of the counted `scaling_cur_freq` readings.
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

/// This is one tick's stall time from `/proc/pressure/cpu`.
pub const PressureSample = struct { time_ms: u64, stall_us: u64 };

/// This holds what the CPU panel shows, with `null` for an unknown value.
pub const Cpu = struct {
    model: ?[]const u8,
    count: ?u32,
    /// This is the number of busy CPUs, with `busy_count_scale` decimals.
    busy_count: ?u32,
    /// This is the share of time a task waited for a CPU, with `constants.percent_scale` decimals.
    pressure_percent: ?u32,
    /// This is the average frequency of the CPUs while busy, with `frequency_ghz_scale` decimals.
    frequency_ghz: ?u32,
    /// This is the Tctl temperature, with `temperature_celsius_scale` decimals.
    temperature_celsius: ?u32,
    thread_count: ?u32,

    comptime {
        assert(@sizeOf(Cpu) == 64);
    }

    pub fn fromSamples(samples: []const ?CpuSample, options: struct {
        model: ?[]const u8,
        count: ?u32,
        thread_count: ?u32,
        /// This is Tctl, the k10temp temperature of AMD node 0, as the sampler reads it.
        temperature_millicelsius: ?u32,
        pressure_samples: []const ?PressureSample,
    }) Cpu {
        return .{
            .model = options.model,
            .count = options.count,
            .busy_count = calculateBusyCount(samples, options.count),
            .pressure_percent = calculatePressurePercent(options.pressure_samples),
            .frequency_ghz = calculateFrequencyGhz(samples),
            .temperature_celsius = calculateTemperatureCelsius(options.temperature_millicelsius),
            .thread_count = options.thread_count,
        };
    }
};

/// This returns the oldest known sample and the newest, which the rates are measured between.
/// It is `null` when the newest is unknown or no older sample is known.
fn findWindow(comptime T: type, samples: []const ?T) ?struct { oldest: T, newest: T } {
    assert(samples.len <= constants.sample_count_max);
    if (samples.len == 0) return null;
    const newest = samples[samples.len - 1] orelse return null;
    for (samples[0 .. samples.len - 1]) |sample| {
        if (sample) |oldest| return .{ .oldest = oldest, .newest = newest };
    }
    return null;
}

/// This is the busy share of the CPU time in the window, times the CPU count.
fn calculateBusyCount(samples: []const ?CpuSample, cpu_count: ?u32) ?u32 {
    const count = cpu_count orelse return null;
    assert(count <= cpu_count_max);
    const window = findWindow(CpuSample, samples) orelse return null;
    if (window.newest.time_ticks_busy < window.oldest.time_ticks_busy) return null;
    if (window.newest.time_ticks_total <= window.oldest.time_ticks_total) return null;
    const busy: u128 = window.newest.time_ticks_busy - window.oldest.time_ticks_busy;
    const total: u128 = window.newest.time_ticks_total - window.oldest.time_ticks_total;
    const busy_count_max: u32 = count * comptime std.math.pow(u32, 10, busy_count_scale);
    // The kernel's iowait can go down (`man 5 proc`), so the share can pass 1.
    const busy_count = @min(busy * busy_count_max / total, busy_count_max);
    assert(busy_count <= busy_count_max);
    return @intCast(busy_count);
}

/// This is the share of the window in which some task waited for a CPU.
/// A stall time that went down is bad, so it gives `null`.
fn calculatePressurePercent(samples: []const ?PressureSample) ?u32 {
    const window = findWindow(PressureSample, samples) orelse return null;
    assert(window.oldest.time_ms <= window.newest.time_ms);
    const elapsed_ms = window.newest.time_ms - window.oldest.time_ms;
    const stall_us_per_second = stdx.calculatePerSecond(.{
        .earlier = window.oldest.stall_us,
        .later = window.newest.stall_us,
        .elapsed_us = std.math.mul(u64, elapsed_ms, std.time.us_per_ms) catch return null,
        .scale = constants.percent_scale,
    }) orelse return null;
    // A stall in all of each second is 100 %, so 1 % is 10,000 µs per second.
    const pressure_percent = stall_us_per_second / (std.time.us_per_s / 100);
    const hundred_percent = 100 * comptime std.math.pow(u64, 10, constants.percent_scale);
    // A slow read can inflate the stall time, so the percent is capped.
    return @min(pressure_percent, hundred_percent);
}

/// This is the average reading in the window, each weighted by its CPU's busy time, rounded.
/// It is turbostat's `Bzy_MHz`, estimated without root.
fn calculateFrequencyGhz(samples: []const ?CpuSample) ?u32 {
    const window = findWindow(CpuSample, samples) orelse return null;
    const sums_oldest = window.oldest.frequency_sums;
    const sums_newest = window.newest.frequency_sums;
    const time_ticks: u128 = sums_newest.time_ticks -% sums_oldest.time_ticks;
    if (time_ticks == 0) return null;
    const khz_time_ticks: u128 = sums_newest.khz_time_ticks -% sums_oldest.khz_time_ticks;
    // Each counted reading is from 1 kHz to `maxInt(u32)` kHz, so the average is too.
    assert(khz_time_ticks >= time_ticks);
    assert(khz_time_ticks <= time_ticks * std.math.maxInt(u32));
    const khz_per_ghz = 1_000_000;
    const step_khz = khz_per_ghz / comptime std.math.pow(u128, 10, frequency_ghz_scale);
    const divisor = time_ticks * step_khz;
    // Adding half the divisor rounds to the nearest step.
    const frequency_ghz = (khz_time_ticks + divisor / 2) / divisor;
    assert(frequency_ghz <= (std.math.maxInt(u32) + step_khz / 2) / step_khz);
    return @intCast(frequency_ghz);
}

/// This drops the third decimal, like 45125 to 4512.
/// Rounding would be no closer, since every reading is a multiple of 125.
fn calculateTemperatureCelsius(temperature_millicelsius: ?u32) ?u32 {
    const millicelsius = temperature_millicelsius orelse return null;
    comptime assert(temperature_celsius_scale <= 3);
    return millicelsius / comptime std.math.pow(u32, 10, 3 - temperature_celsius_scale);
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

test "parseProcStat when a CPU is offline" {
    const fields_text = " 1 2 3 4 5 6 7 8 9 10\n";
    const total_line = "cpu " ++ fields_text;
    var cpu_time_ticks_busy_last: [cpu_count_max]?u64 = @splat(null);
    cpu_time_ticks_busy_last[cpu_count_max - 1] = 27;
    var cpu_time_ticks_busy_gap: [cpu_count_max]?u64 = @splat(null);
    cpu_time_ticks_busy_gap[0] = 27;
    cpu_time_ticks_busy_gap[2] = 2;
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
        .{
            .text = total_line ++ "cpu0" ++ fields_text ++ "cpu2 2 0 0 0 0 0 0 0 0 0\nintr 0\n",
            .cpu_count = 2,
            .cpu_time_ticks_busy = cpu_time_ticks_busy_gap,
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
}

test "parseProcStat when a line is bad" {
    const total_line = "cpu  1 2 3 4 5 6 7 8 9 10\n";
    const fields_text_zero = " 0 0 0 0 0 0 0 0 0 0\n";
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

test "parseProcStat when the CPU count is at a limit" {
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

/// These are a node's `/proc/pressure/cpu` lines, written by Linux 6.12.
const pressure_text =
    \\some avg10=0.00 avg60=0.00 avg300=0.00 total=4738535881
    \\full avg10=0.00 avg60=0.00 avg300=0.00 total=0
    \\
;

test "parsePressure" {
    const line_start = "some avg10=0.00 avg60=0.00 avg300=0.00 total=";
    const cases = [_]struct { text: []const u8, stall_us: u64 }{
        .{ .text = pressure_text, .stall_us = 4738535881 },
        .{ .text = line_start ++ "0\n", .stall_us = 0 },
        .{ .text = line_start ++ "18446744073709551615\n", .stall_us = std.math.maxInt(u64) },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.stall_us, parsePressure(case.text));
    }

    try std.testing.expectEqual(null, parsePressure(line_start ++ "18446744073709551616\n"));
}

test "parsePressure when a line is bad" {
    const averages = "avg10=0.00 avg60=0.00 avg300=0.00";
    for ([_][]const u8{
        "",
        averages ++ " total=5\n",
        "full " ++ averages ++ " total=0\nsome " ++ averages ++ " total=5\n",
        "some " ++ averages ++ "\n",
        "some " ++ averages ++ " total=+5\n",
        "some " ++ averages ++ " total= 5\n",
        "some " ++ averages ++ " total=5 total=6\n",
    }) |text| try std.testing.expectEqual(null, parsePressure(text));
}

test "parsePressure when the text is cut" {
    const some_line_size = comptime std.mem.findScalar(u8, pressure_text, '\n').? + 1;
    for (0..pressure_text.len) |size| {
        const expected: ?u64 = if (size < some_line_size) null else 4738535881;
        try std.testing.expectEqual(expected, parsePressure(pressure_text[0..size]));
    }
}

test "parsePressure when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [pressure_text.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, pressure_text);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        const stall_us = parsePressure(&text_buffer) orelse continue;
        const cpu = Cpu.fromSamples(&.{}, .{
            .model = null,
            .count = null,
            .thread_count = null,
            .temperature_millicelsius = null,
            .pressure_samples = &.{
                .{ .time_ms = 0, .stall_us = 0 },
                .{ .time_ms = 100, .stall_us = stall_us },
            },
        });
        try std.testing.expect((cpu.pressure_percent orelse 0) <= 10_000);
    }
}

test "parseFrequency" {
    const cases = [_]struct { text: []const u8, frequency_khz: u32 }{
        .{ .text = "2191312\n", .frequency_khz = 2191312 },
        .{ .text = "0\n", .frequency_khz = 0 },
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
        .{ .brand = "AMD Ryzen 9 9950X 16-Core Processor\x00\x00\x00", .model = "Ryzen 9 9950X" },
        .{ .brand = "AMD EPYC 9654 96-Core Processor", .model = "EPYC 9654" },
        .{
            .brand = "AMD Ryzen Threadripper PRO 7985WX 64-Cores",
            .model = "Threadripper PRO 7985WX",
        },
        .{ .brand = "AMD RYZEN AI MAX+ 395 w/ Radeon 8060S", .model = "RYZEN AI MAX+ 395" },
        .{ .brand = "AMD Ryzen 5 5600G with Radeon Graphics", .model = "Ryzen 5 5600G" },
    };
    var model_buffer: [brand_size_max]u8 = undefined;
    for (cases) |case| {
        const model = parseModel(case.brand, &model_buffer) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.model, model);
    }

    for ([_][]const u8{
        "\x00\x00\x00\x00",
        "AMD Ryzen 9\x01",
        "AMD Processor",
        "AMD",
        "Intel(R) Xeon(R) Platinum 8375C CPU @ 2.90GHz",
    }) |brand| {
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
    // The window starts at the oldest known sample, so the middle one changes nothing.
    const pressure_samples = [_]?PressureSample{
        null,
        .{ .time_ms = 100, .stall_us = 5_000_000 },
        .{ .time_ms = 600, .stall_us = 5_012_300 },
        .{ .time_ms = 1100, .stall_us = 5_012_300 },
    };
    const cpu = Cpu.fromSamples(&samples, .{
        .model = "Ryzen 9 9955HX",
        .count = 16,
        .thread_count = 453,
        .temperature_millicelsius = 51000,
        .pressure_samples = &pressure_samples,
    });
    const model = cpu.model orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Ryzen 9 9955HX", model);
    try std.testing.expectEqual(16, cpu.count);
    try std.testing.expectEqual(8400, cpu.busy_count);
    // This is 12,300 µs of stall in 1,000 ms.
    try std.testing.expectEqual(123, cpu.pressure_percent);
    try std.testing.expectEqual(450, cpu.frequency_ghz);
    try std.testing.expectEqual(5100, cpu.temperature_celsius);
    try std.testing.expectEqual(453, cpu.thread_count);
}

test "Cpu.fromSamples when a value is unknown" {
    for ([_][]const ?CpuSample{
        &.{},
        &.{.{ .time_ticks_busy = 1, .time_ticks_total = 2, .frequency_sums = sums_zero }},
        &.{ .{ .time_ticks_busy = 0, .time_ticks_total = 0, .frequency_sums = sums_zero }, null },
        &.{ null, .{ .time_ticks_busy = 1, .time_ticks_total = 2, .frequency_sums = sums_zero } },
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
            .pressure_samples = &.{},
        });
        try std.testing.expectEqual(null, cpu.busy_count);
        try std.testing.expectEqual(null, cpu.frequency_ghz);
        try std.testing.expectEqual(null, cpu.temperature_celsius);
    }

    const cpu = Cpu.fromSamples(&.{
        .{ .time_ticks_busy = 0, .time_ticks_total = 0, .frequency_sums = sums_zero },
        .{ .time_ticks_busy = 50, .time_ticks_total = 200, .frequency_sums = sums_zero },
    }, .{
        .model = null,
        .count = null,
        .thread_count = null,
        .temperature_millicelsius = null,
        .pressure_samples = &.{},
    });
    try std.testing.expectEqual(null, cpu.busy_count);
}

test "Cpu.fromSamples when the busy share is at a limit" {
    const sample_oldest: CpuSample = .{
        .time_ticks_busy = 0,
        .time_ticks_total = 0,
        .frequency_sums = sums_zero,
    };
    const cases = [_]struct { time_ticks_busy: u64, busy_count: u32 }{
        .{ .time_ticks_busy = 0, .busy_count = 0 },
        .{ .time_ticks_busy = 200, .busy_count = 2000 },
        .{ .time_ticks_busy = 250, .busy_count = 2000 },
    };
    for (cases) |case| {
        const sample_newest: CpuSample = .{
            .time_ticks_busy = case.time_ticks_busy,
            .time_ticks_total = 200,
            .frequency_sums = sums_zero,
        };
        const cpu = Cpu.fromSamples(&.{ sample_oldest, sample_newest }, .{
            .model = null,
            .count = 2,
            .thread_count = null,
            .temperature_millicelsius = null,
            .pressure_samples = &.{},
        });
        try std.testing.expectEqual(case.busy_count, cpu.busy_count);
    }
}

/// This returns the pressure of two samples 1 s apart.
fn calculatePressurePercentOverSecond(options: struct {
    stall_us_oldest: u64,
    stall_us: u64,
}) ?u32 {
    const cpu = Cpu.fromSamples(&.{}, .{
        .model = null,
        .count = null,
        .thread_count = null,
        .temperature_millicelsius = null,
        .pressure_samples = &.{
            .{ .time_ms = 0, .stall_us = options.stall_us_oldest },
            .{ .time_ms = 1000, .stall_us = options.stall_us },
        },
    });
    return cpu.pressure_percent;
}

test "Cpu.fromSamples when the pressure is at a limit" {
    // One step of 0.01 % is 100 µs of stall in 1 s.
    // A part of a step is dropped.
    const cases = [_]struct { stall_us: u64, pressure_percent: u32 }{
        .{ .stall_us = 0, .pressure_percent = 0 },
        .{ .stall_us = 1, .pressure_percent = 0 },
        .{ .stall_us = 99, .pressure_percent = 0 },
        .{ .stall_us = 100, .pressure_percent = 1 },
        .{ .stall_us = 500_000, .pressure_percent = 5000 },
        .{ .stall_us = 999_999, .pressure_percent = 9999 },
        .{ .stall_us = 1_000_000, .pressure_percent = 10_000 },
        .{ .stall_us = 1_000_100, .pressure_percent = 10_000 },
    };
    for (cases) |case| {
        const pressure_percent = calculatePressurePercentOverSecond(.{
            .stall_us_oldest = 0,
            .stall_us = case.stall_us,
        });
        try std.testing.expectEqual(case.pressure_percent, pressure_percent);
    }
}

test "Cpu.fromSamples when the pressure is unknown" {
    const known: PressureSample = .{ .time_ms = 0, .stall_us = 0 };
    for ([_][]const ?PressureSample{
        &.{},
        &.{known},
        &.{ known, null },
        &.{ null, .{ .time_ms = 100, .stall_us = 0 } },
    }) |pressure_samples| {
        const cpu = Cpu.fromSamples(&.{}, .{
            .model = null,
            .count = null,
            .thread_count = null,
            .temperature_millicelsius = null,
            .pressure_samples = pressure_samples,
        });
        try std.testing.expectEqual(null, cpu.pressure_percent);
    }
}

test "Cpu.fromSamples when the stall time goes down" {
    const cases = [_]struct { stall_us: u64, pressure_percent: ?u32 }{
        .{ .stall_us = 1_000_000, .pressure_percent = 0 },
        .{ .stall_us = 999_999, .pressure_percent = null },
    };
    for (cases) |case| {
        const pressure_percent = calculatePressurePercentOverSecond(.{
            .stall_us_oldest = 1_000_000,
            .stall_us = case.stall_us,
        });
        try std.testing.expectEqual(case.pressure_percent, pressure_percent);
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
            .pressure_samples = &.{},
        });
        try std.testing.expectEqual(case.frequency_ghz, cpu.frequency_ghz);
    }
}

test "Cpu.fromSamples when the temperature is at a limit" {
    const cases = [_]struct { temperature_millicelsius: u32, temperature_celsius: u32 }{
        .{ .temperature_millicelsius = 0, .temperature_celsius = 0 },
        .{ .temperature_millicelsius = 45_125, .temperature_celsius = 4512 },
        .{ .temperature_millicelsius = std.math.maxInt(u32), .temperature_celsius = 429_496_729 },
    };
    for (cases) |case| {
        const cpu = Cpu.fromSamples(&.{}, .{
            .model = null,
            .count = null,
            .thread_count = null,
            .temperature_millicelsius = case.temperature_millicelsius,
            .pressure_samples = &.{},
        });
        try std.testing.expectEqual(case.temperature_celsius, cpu.temperature_celsius);
    }
}

test "Cpu.fromSamples when the window is full" {
    // The rate must use the oldest and newest sample.
    comptime assert(constants.sample_count_max == 11);
    const time_ticks_gap = cpu_count_max * 10;
    var samples: [constants.sample_count_max]?CpuSample = undefined;
    for (&samples, 0..) |*sample, index| {
        const gap_count_busy: u64 = @min(index, 5);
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
        .pressure_samples = &.{},
    });
    try std.testing.expectEqual(64_000, cpu.busy_count);
    try std.testing.expectEqual(420, cpu.frequency_ghz);
}
