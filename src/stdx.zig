//! These are general helpers missing from the standard library.

const std = @import("std");
const assert = std.debug.assert;

/// These are sizes in bytes, named as their unit symbols.
pub const KiB = 1 << 10;
pub const MiB = 1 << 20;
pub const GiB = 1 << 30;

const decimal_digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});

/// This returns `null` unless the text is only digits, has no leading zero, and fits a `u64`.
pub fn parseDecimal(text: []const u8) ?u64 {
    if (text.len == 0 or text.len > decimal_digit_count_max) return null;
    if (text.len > 1 and text[0] == '0') return null;

    var value: u64 = 0;
    for (text) |character| {
        if (!std.ascii.isDigit(character)) return null;
        value = std.math.mul(u64, value, 10) catch return null;
        value = std.math.add(u64, value, character - '0') catch return null;
    }
    return value;
}

/// This is `parseDecimal` for text that ends in exactly one newline.
pub fn parseDecimalLine(text: []const u8) ?u64 {
    return parseDecimal(std.mem.cutSuffix(u8, text, "\n") orelse return null);
}

/// Each field of `T` comes from the line with its name, like `MemTotal:  65536 kB` or `anon 42`.
/// Lines with other names are skipped.
/// A last line without a newline is ignored, because the read may have cut it.
/// The result is `null` when a field is missing or repeated or its number is bad.
/// Linux writes these lines in `/proc/meminfo` (`fs/proc/meminfo.c`), `memory.stat`
/// (`mm/memcontrol.c`), and `cpu.stat` (`kernel/cgroup/rstat.c`).
pub fn parseKeyValues(comptime T: type, text: []const u8) ?T {
    const Key = std.meta.FieldEnum(T);
    comptime {
        const info = @typeInfo(T).@"struct";
        assert(info.field_names.len > 0);
        for (info.field_names, info.field_types) |name, field_type| {
            assert(field_type == u64);
            assert(std.mem.findAny(u8, name, ": \n") == null);
        }
    }

    var values: T = undefined;
    var keys_found: std.EnumSet(Key) = .empty;
    var rest = text;
    while (std.mem.cutScalar(u8, rest, '\n')) |cut| {
        const line, rest = cut;
        const separator_index = std.mem.findAny(u8, line, ": ") orelse continue;
        const key = std.meta.stringToEnum(Key, line[0..separator_index]) orelse continue;
        if (keys_found.contains(key)) return null;
        keys_found.insert(key);

        const value_text = std.mem.trimStart(u8, line[separator_index + 1 ..], " ");
        const digits = std.mem.cutSuffix(u8, value_text, " kB") orelse value_text;
        const value = parseDecimal(digits) orelse return null;
        switch (key) {
            inline else => |key_comptime| @field(values, @tagName(key_comptime)) = value,
        }
    }
    if (!keys_found.eql(.full)) return null;
    return values;
}

/// This is the largest `scale` whose `calculatePerSecond` math fits in a `u128`.
const per_second_scale_max = 13;

comptime {
    const growth_max = std.math.maxInt(u64);
    // This is a `comptime_int`, so `product_max * 10` can exceed a `u128`.
    const power_max: comptime_int = std.math.pow(u128, 10, per_second_scale_max);
    const product_max = growth_max * power_max * std.time.us_per_s;
    assert(product_max <= std.math.maxInt(u128));
    assert(product_max * 10 > std.math.maxInt(u128));
}

/// This returns a counter's growth per second times 10 to the power `scale`, rounded down.
/// The result is `null` when the counter went down, `elapsed_us` is 0, or the rate overflows.
pub fn calculatePerSecond(options: struct {
    earlier: u64,
    later: u64,
    elapsed_us: u64,
    scale: u8,
}) ?u64 {
    assert(options.scale <= per_second_scale_max);
    if (options.later < options.earlier or options.elapsed_us == 0) return null;

    const growth: u128 = options.later - options.earlier;
    const multiplier = std.math.pow(u128, 10, options.scale) * std.time.us_per_s;
    return std.math.cast(u64, growth * multiplier / options.elapsed_us);
}

pub fn calculateSum(values: []const ?u64) ?u64 {
    var sum: u64 = 0;
    for (values) |value| {
        sum = std.math.add(u64, sum, value orelse return null) catch return null;
    }
    return sum;
}

/// This is the size of the longest `formatDecimal` result, like `0.0000000000000000001`.
pub const format_decimal_size_max = decimal_digit_count_max + 1;

/// This returns `value` with `scale` digits after a point, like `2.10` for 210 at scale 2.
pub fn formatDecimal(
    text_buffer: *[format_decimal_size_max]u8,
    options: struct { value: u64, scale: u8 },
) []const u8 {
    assert(options.scale < decimal_digit_count_max);
    const digits = "0123456789";

    var index: usize = text_buffer.len;
    var rest = options.value;
    for (0..decimal_digit_count_max) |digit_index| {
        if (digit_index == options.scale and digit_index > 0) {
            index -= 1;
            text_buffer[index] = '.';
        }
        index -= 1;
        text_buffer[index] = digits[rest % 10];
        rest /= 10;
        if (rest == 0 and digit_index >= options.scale) break;
    }
    assert(rest == 0);
    return text_buffer[index..];
}

/// This joins lines that end in a newline into one text, at comptime.
pub fn joinLines(comptime lines: []const []const u8) []const u8 {
    var text: []const u8 = "";
    for (lines) |line| text = text ++ line;
    return text;
}

test "parseDecimal" {
    const cases = [_]struct { text: []const u8, value: u64 }{
        .{ .text = "0", .value = 0 },
        .{ .text = "9143", .value = 9143 },
        .{ .text = "18446744073709551615", .value = std.math.maxInt(u64) },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.value, parseDecimal(case.text));
    }

    for ([_][]const u8{
        "",
        "01",
        "+1",
        "-1",
        "1_000",
        " 1",
        "1\n",
        "0x1a",
        "18446744073709551616",
        "100000000000000000000",
    }) |text| {
        try std.testing.expectEqual(null, parseDecimal(text));
    }
}

test "parseDecimal when the text is random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    const digits = "0123456789";
    const non_digits = "+-_ \n\xff";

    var text_buffer: [decimal_digit_count_max + 1]u8 = undefined;
    for (0..10_000) |_| {
        const text = text_buffer[0..random.uintAtMost(usize, text_buffer.len)];
        for (text) |*character| {
            const is_digit = random.uintLessThan(u8, 16) > 0;
            const alphabet: []const u8 = if (is_digit) digits else non_digits;
            character.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        }

        const is_well_formed = text.len > 0 and std.mem.findNone(u8, text, digits) == null and
            (text.len == 1 or text[0] != '0');
        const parsed = std.fmt.parseInt(u64, text, 10) catch null;
        try std.testing.expectEqual(if (is_well_formed) parsed else null, parseDecimal(text));
    }
}

test "parseDecimalLine" {
    const cases = [_]struct { text: []const u8, value: u64 }{
        .{ .text = "0\n", .value = 0 },
        .{ .text = "9143\n", .value = 9143 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.value, parseDecimalLine(case.text));
    }

    for ([_][]const u8{
        "",
        "\n",
        "9143",
        "9143\n\n",
        "9143\r\n",
    }) |text| {
        try std.testing.expectEqual(null, parseDecimalLine(text));
    }
}

test "parseDecimalLine when the text is random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    const alphabet = "0123456789\n";

    var text_buffer: [decimal_digit_count_max + 2]u8 = undefined;
    for (0..10_000) |_| {
        const text = text_buffer[0..random.uintAtMost(usize, text_buffer.len)];
        for (text) |*character| {
            character.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        }

        const value = parseDecimalLine(text) orelse continue;
        try std.testing.expectFmt(text, "{d}\n", .{value});
    }
}

test "parseKeyValues" {
    const meminfo =
        \\MemTotal:       65536000 kB
        \\HugePages_Total:    2048
        \\ShadowCallStack:12345678 kB
        \\
    ;
    const Meminfo = struct { MemTotal: u64, HugePages_Total: u64, ShadowCallStack: u64 };
    try std.testing.expectEqual(
        @as(?Meminfo, .{
            .MemTotal = 65536000,
            .HugePages_Total = 2048,
            .ShadowCallStack = 12345678,
        }),
        parseKeyValues(Meminfo, meminfo),
    );
    const MemFree = struct { MemTotal: u64, MemFree: u64 };
    try std.testing.expectEqual(null, parseKeyValues(MemFree, meminfo));

    const Anon = struct { anon: u64 };
    const cases = [_]struct { text: []const u8, value: ?u64 }{
        .{ .text = "anon 1\n", .value = 1 },
        .{ .text = "anon: 1 kB\n", .value = 1 },
        .{ .text = "anon:1\n", .value = 1 },
        .{ .text = "anon_thp 2\nanon 1\nfile 3\n", .value = 1 },
        .{ .text = "anon 1\nfile x\nx anon 2\nanon\nanon\t2\n", .value = 1 },
        .{ .text = "anon 1\nanon 2", .value = 1 },
        .{ .text = "", .value = null },
        .{ .text = "anon 1", .value = null },
        .{ .text = "file 1\n", .value = null },
        .{ .text = "anon 1\nanon 2\n", .value = null },
        .{ .text = "anon 1\nanon: 1\n", .value = null },
        .{ .text = "anon \n", .value = null },
        .{ .text = "anon 01\n", .value = null },
        .{ .text = "anon 1 MB\n", .value = null },
    };
    for (cases) |case| {
        const anon = parseKeyValues(Anon, case.text);
        try std.testing.expectEqual(case.value, if (anon) |value| value.anon else null);
    }
}

test "parseKeyValues when the text is random" {
    const Values = struct { anon: u64, anon_thp: u64 };
    const Key = enum { anon, anon_thp, file };
    const Damage = enum { none, bad_value, bad_separator };
    const line_count_max = 8;
    const line_size_max = 64;
    const space_count_max = 3;
    const cut_line = "anon: 7";

    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [line_count_max * line_size_max + cut_line.len]u8 = undefined;
    for (0..10_000) |_| {
        var writer: std.Io.Writer = .fixed(&text_buffer);
        var counts: std.EnumArray(Key, u32) = .initFill(0);
        var damaged = false;
        var expected: Values = undefined;

        const line_count = random.uintAtMost(u32, line_count_max);
        for (0..line_count) |_| {
            const key = random.enumValue(Key);
            const value = random.int(u64);
            const damage: Damage = switch (random.uintLessThan(u32, 16)) {
                0 => .bad_value,
                1 => .bad_separator,
                else => .none,
            };
            const separators: []const u8 = if (damage == .bad_separator) "\t" else ": ";
            const separator = separators[random.uintLessThan(usize, separators.len)];
            const unit: []const u8 =
                if (damage == .bad_value) " MB" else if (random.boolean()) " kB" else "";

            try writer.print("{s}{c}", .{ @tagName(key), separator });
            try writer.splatByteAll(' ', random.uintAtMost(usize, space_count_max));
            try writer.print("{d}{s}\n", .{ value, unit });

            if (damage != .bad_separator) {
                counts.getPtr(key).* += 1;
                switch (key) {
                    .anon => expected.anon = value,
                    .anon_thp => expected.anon_thp = value,
                    .file => continue,
                }
                if (damage == .bad_value) damaged = true;
            }
        }
        // This adds `cut_line` with no newline, as if the read stopped early, so it must not count.
        if (random.boolean()) try writer.writeAll(cut_line);

        const complete = counts.get(.anon) == 1 and counts.get(.anon_thp) == 1;
        const actual = parseKeyValues(Values, writer.buffered());
        try std.testing.expectEqual(if (complete and !damaged) expected else null, actual);
    }
}

test "calculatePerSecond" {
    const u64_max = std.math.maxInt(u64);
    const cases = [_]struct { earlier: u64, later: u64, elapsed_us: u64, scale: u8, value: ?u64 }{
        .{ .earlier = 1000, .later = 1007, .elapsed_us = 3_000_000, .scale = 0, .value = 2 },
        .{ .earlier = 1000, .later = 1007, .elapsed_us = 3_000_000, .scale = 1, .value = 23 },
        .{ .earlier = 1000, .later = 1007, .elapsed_us = 3_000_000, .scale = 2, .value = 233 },
        .{ .earlier = 1000, .later = 1002, .elapsed_us = 3_000_000, .scale = 1, .value = 6 },
        .{ .earlier = 1000, .later = 3000, .elapsed_us = 500_000, .scale = 0, .value = 4000 },
        .{ .earlier = 5, .later = 5, .elapsed_us = 250_000, .scale = 0, .value = 0 },
        .{ .earlier = 0, .later = u64_max, .elapsed_us = 1_000_000, .scale = 0, .value = u64_max },
        .{ .earlier = 0, .later = u64_max, .elapsed_us = 1e19, .scale = 13, .value = u64_max },
        .{ .earlier = 2, .later = 1, .elapsed_us = 250_000, .scale = 0, .value = null },
        .{ .earlier = 1, .later = 2, .elapsed_us = 0, .scale = 0, .value = null },
        .{ .earlier = 5, .later = 5, .elapsed_us = 0, .scale = 0, .value = null },
        .{ .earlier = 0, .later = u64_max, .elapsed_us = 999_999, .scale = 0, .value = null },
    };
    for (cases) |case| {
        const value = calculatePerSecond(.{
            .earlier = case.earlier,
            .later = case.later,
            .elapsed_us = case.elapsed_us,
            .scale = case.scale,
        });
        try std.testing.expectEqual(case.value, value);
    }
}

test "calculatePerSecond when the options are random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    for (0..10_000) |_| {
        const earlier = random.int(u64);
        const later = switch (random.uintLessThan(u32, 4)) {
            0 => earlier,
            1 => random.int(u64),
            else => earlier +| random.int(u32),
        };
        const elapsed_us = if (random.uintLessThan(u32, 16) == 0) 0 else random.int(u32);
        const scale = random.uintAtMost(u8, per_second_scale_max);

        const value = calculatePerSecond(.{
            .earlier = earlier,
            .later = later,
            .elapsed_us = elapsed_us,
            .scale = scale,
        });
        if (later < earlier or elapsed_us == 0) {
            try std.testing.expectEqual(null, value);
            continue;
        }

        const growth: u128 = later - earlier;
        const growth_scaled = growth * std.math.pow(u128, 10, scale) * std.time.us_per_s;
        const is_in_range = growth_scaled / elapsed_us <= std.math.maxInt(u64);
        try std.testing.expectEqual(is_in_range, value != null);

        // This checks that `rate` is `growth_scaled / elapsed_us` rounded down.
        const rate: u128 = value orelse continue;
        try std.testing.expect(rate * elapsed_us <= growth_scaled);
        try std.testing.expect(growth_scaled < (rate + 1) * elapsed_us);
    }
}

test "calculateSum" {
    const count_max = std.math.maxInt(u64);
    const cases = [_]struct { values: []const ?u64, sum: ?u64 }{
        .{ .values = &.{ 1, 2, 3 }, .sum = 6 },
        .{ .values = &.{}, .sum = 0 },
        .{ .values = &.{null}, .sum = null },
        .{ .values = &.{ 1, null }, .sum = null },
        .{ .values = &.{ count_max - 1, 1 }, .sum = count_max },
        .{ .values = &.{ count_max, 1 }, .sum = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.sum, calculateSum(case.values));
    }
}

test "formatDecimal" {
    const u64_max = std.math.maxInt(u64);
    const cases = [_]struct { value: u64, scale: u8, text: []const u8 }{
        .{ .value = 0, .scale = 0, .text = "0" },
        .{ .value = 9143, .scale = 0, .text = "9143" },
        .{ .value = 233, .scale = 1, .text = "23.3" },
        .{ .value = 210, .scale = 2, .text = "2.10" },
        .{ .value = 100, .scale = 2, .text = "1.00" },
        .{ .value = 6, .scale = 2, .text = "0.06" },
        .{ .value = 0, .scale = 2, .text = "0.00" },
        .{ .value = 1, .scale = 19, .text = "0.0000000000000000001" },
        .{ .value = u64_max, .scale = 0, .text = "18446744073709551615" },
        .{ .value = u64_max, .scale = 19, .text = "1.8446744073709551615" },
    };
    var text_buffer: [format_decimal_size_max]u8 = undefined;
    for (cases) |case| {
        const text = formatDecimal(&text_buffer, .{ .value = case.value, .scale = case.scale });
        try std.testing.expectEqualStrings(case.text, text);
    }
}

test "formatDecimal when the options are random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();

    var text_buffer: [format_decimal_size_max]u8 = undefined;
    for (0..10_000) |_| {
        // This shift makes results like `0.06` common, since most `u64` values are long.
        const value = random.int(u64) >> random.int(u6);
        const scale = random.uintLessThan(u8, decimal_digit_count_max);
        const text = formatDecimal(&text_buffer, .{ .value = value, .scale = scale });

        const has_point = std.mem.findScalar(u8, text, '.') != null;
        try std.testing.expectEqual(scale > 0, has_point);

        const integer_text, const fraction_text =
            std.mem.cutScalar(u8, text, '.') orelse .{ text, "" };
        try std.testing.expectEqual(@as(usize, scale), fraction_text.len);
        try std.testing.expectEqual(null, std.mem.findNone(u8, fraction_text, "0123456789"));

        const integer: u128 = parseDecimal(integer_text) orelse return error.TestUnexpectedResult;
        const fraction: u128 = if (scale == 0) 0 else try std.fmt.parseInt(u64, fraction_text, 10);
        try std.testing.expectEqual(value, integer * std.math.pow(u128, 10, scale) + fraction);
    }
}
