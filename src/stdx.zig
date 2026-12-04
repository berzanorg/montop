//! These are general helpers missing from the standard library.

const std = @import("std");
const assert = std.debug.assert;

const decimal_digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});

/// This returns `null` unless the text is only digits, with no leading zero.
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

/// This returns the number after `key`, like 65536 from `MemTotal:  65536 kB`.
/// The key is followed by a colon or a space, then any number of spaces.
/// The number may end in ` kB`.
/// A line without a final newline is ignored, because the read may have cut it.
/// The result is `null` when no line or more than one line has the key, or the number is bad.
/// Linux writes these lines in `/proc/meminfo` (`fs/proc/meminfo.c`), `memory.stat`
/// (`mm/memcontrol.c`), and `cpu.stat` (`kernel/cgroup/rstat.c`).
pub fn parseKeyValue(options: struct { text: []const u8, key: []const u8 }) ?u64 {
    assert(options.key.len > 0);
    assert(std.mem.findAny(u8, options.key, ": \n") == null);

    var value: ?u64 = null;
    var text = options.text;
    while (std.mem.cutScalar(u8, text, '\n')) |cut| {
        const line, text = cut;
        const rest = std.mem.cutPrefix(u8, line, options.key) orelse continue;
        if (rest.len == 0 or (rest[0] != ':' and rest[0] != ' ')) continue;
        if (value != null) return null;

        const field = std.mem.trimStart(u8, rest[1..], " ");
        const digits = std.mem.cutSuffix(u8, field, " kB") orelse field;
        value = parseDecimal(digits) orelse return null;
    }
    return value;
}

test "parseDecimal" {
    const accepted = [_]struct { text: []const u8, value: u64 }{
        .{ .text = "0", .value = 0 },
        .{ .text = "9143", .value = 9143 },
        .{ .text = "18446744073709551615", .value = std.math.maxInt(u64) },
    };
    for (accepted) |case| {
        try std.testing.expectEqual(case.value, parseDecimal(case.text));
    }

    const rejected = [_][]const u8{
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
    };
    for (rejected) |text| {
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
    const accepted = [_]struct { text: []const u8, value: u64 }{
        .{ .text = "0\n", .value = 0 },
        .{ .text = "9143\n", .value = 9143 },
    };
    for (accepted) |case| {
        try std.testing.expectEqual(case.value, parseDecimalLine(case.text));
    }

    const rejected = [_][]const u8{
        "",
        "\n",
        "9143",
        "9143\n\n",
        "9143\r\n",
    };
    for (rejected) |text| {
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

test "parseKeyValue" {
    const meminfo =
        \\MemTotal:       65536000 kB
        \\HugePages_Total:    2048
        \\ShadowCallStack:12345678 kB
        \\
    ;
    const memory_stat =
        \\anon 123456
        \\anon_thp 0
        \\file 789
        \\
    ;
    const cases = [_]struct { text: []const u8, key: []const u8, value: ?u64 }{
        .{ .text = meminfo, .key = "MemTotal", .value = 65536000 },
        .{ .text = meminfo, .key = "HugePages_Total", .value = 2048 },
        .{ .text = meminfo, .key = "ShadowCallStack", .value = 12345678 },
        .{ .text = meminfo, .key = "MemFree", .value = null },
        .{ .text = meminfo, .key = "Mem", .value = null },
        .{ .text = memory_stat, .key = "anon", .value = 123456 },
        .{ .text = memory_stat, .key = "anon_thp", .value = 0 },
        .{ .text = memory_stat, .key = "file", .value = 789 },
        .{ .text = "", .key = "anon", .value = null },
        .{ .text = "anon 1", .key = "anon", .value = null },
        .{ .text = "anon 1\nanon 2\n", .key = "anon", .value = null },
        .{ .text = "anon\n", .key = "anon", .value = null },
        .{ .text = "anon \n", .key = "anon", .value = null },
        .{ .text = "anon\t1\n", .key = "anon", .value = null },
        .{ .text = "anon 01\n", .key = "anon", .value = null },
        .{ .text = "anon 1 MB\n", .key = "anon", .value = null },
        .{ .text = "x anon 1\n", .key = "anon", .value = null },
    };
    for (cases) |case| {
        const value = parseKeyValue(.{ .text = case.text, .key = case.key });
        try std.testing.expectEqual(case.value, value);
    }
}

test "parseKeyValue when the text is random" {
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
        var anon_count: u32 = 0;
        var anon_value: ?u64 = null;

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

            if (key == .anon and damage != .bad_separator) {
                anon_count += 1;
                anon_value = if (damage == .none) value else null;
            }
        }
        // This adds `cut_line` with no newline, as if the read stopped early, so it must not count.
        if (random.boolean()) try writer.writeAll(cut_line);

        const expected = if (anon_count == 1) anon_value else null;
        const actual = parseKeyValue(.{ .text = writer.buffered(), .key = "anon" });
        try std.testing.expectEqual(expected, actual);
    }
}
