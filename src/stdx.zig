//! These are general helpers missing from the standard library.

const std = @import("std");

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
