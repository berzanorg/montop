//! This turns amounts into the short texts the screen shows, like `3.00 GiB` and `21d 22h`.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx.zig");

/// A number has at most four characters, like `9999` and `0.97`.
pub const size_text_size_max = "9999 GiB".len;

/// The day count has the most digits at `maxInt(u64)` seconds.
pub const duration_text_size_max = std.fmt.count("{d}d 00h", .{
    std.math.maxInt(u64) / std.time.s_per_day,
});

/// These are the size units, smallest first, as `findSizeUnit` returns the first that fits.
const SizeUnit = enum(u64) {
    B = 1,
    KiB = stdx.KiB,
    MiB = stdx.MiB,
    GiB = stdx.GiB,
    TiB = stdx.GiB << 10,
    PiB = stdx.GiB << 20,
    EiB = stdx.GiB << 30,
};

/// These are the duration units, largest first, as `formatDuration` starts at the first that fits.
const DurationUnit = enum(u64) {
    d = std.time.s_per_day,
    h = std.time.s_per_hour,
    m = std.time.s_per_min,
    s = 1,
};

/// This shows a size in the smallest unit that keeps it under 1000, like `0.97 KiB`.
pub fn formatSize(text_buffer: *[size_text_size_max]u8, size: u64) []const u8 {
    return formatSizeIn(text_buffer, size, findSizeUnit(size));
}

/// This shows a memory size in GiB from `0.10 GiB` to `9999 GiB`, else as `formatSize`.
pub fn formatMemorySize(text_buffer: *[size_text_size_max]u8, size: u64) []const u8 {
    const unit: SizeUnit = if (@as(u128, size) * 10 >= stdx.GiB and size < 10_000 * stdx.GiB)
        .GiB
    else
        findSizeUnit(size);
    return formatSizeIn(text_buffer, size, unit);
}

fn findSizeUnit(size: u64) SizeUnit {
    for (std.enums.values(SizeUnit)) |unit| {
        if (size / @backingInt(unit) < 1000) return unit;
    }
    comptime assert(std.math.maxInt(u64) / @backingInt(SizeUnit.EiB) < 1000);
    unreachable;
}

fn formatSizeIn(text_buffer: *[size_text_size_max]u8, size: u64, unit: SizeUnit) []const u8 {
    const unit_size = @backingInt(unit);
    const unit_count = size / unit_size;
    // Bytes are whole, so they show no decimals.
    const scale: u8 = if (unit == .B) 0 else switch (unit_count) {
        0...9 => 2,
        10...99 => 1,
        else => 0,
    };
    const value = @as(u128, size) * std.math.pow(u64, 10, scale) / unit_size;
    assert(value < 10_000);

    var decimal_buffer: [stdx.format_decimal_size_max]u8 = undefined;
    var text: std.ArrayList(u8) = .initBuffer(text_buffer);
    text.appendSliceAssumeCapacity(
        stdx.formatDecimal(&decimal_buffer, .{ .value = @intCast(value), .scale = scale }),
    );
    text.appendAssumeCapacity(' ');
    text.appendSliceAssumeCapacity(@tagName(unit));
    return text.items;
}

/// This shows the largest unit that fits and the next in two digits, like `3h 07m`.
/// A duration under a minute shows only seconds, like `59 s`.
pub fn formatDuration(text_buffer: *[duration_text_size_max]u8, seconds: u64) []const u8 {
    var decimal_buffer: [stdx.format_decimal_size_max]u8 = undefined;
    var text: std.ArrayList(u8) = .initBuffer(text_buffer);
    const units = std.enums.values(DurationUnit);
    for (units[0 .. units.len - 1], units[1..]) |unit, unit_next| {
        const unit_seconds = @backingInt(unit);
        if (seconds < unit_seconds) continue;

        const unit_count = seconds / unit_seconds;
        const unit_next_count = seconds % unit_seconds / @backingInt(unit_next);
        assert(unit_next_count < 60);

        text.appendSliceAssumeCapacity(
            stdx.formatDecimal(&decimal_buffer, .{ .value = unit_count, .scale = 0 }),
        );
        text.appendSliceAssumeCapacity(@tagName(unit));
        text.appendAssumeCapacity(' ');
        text.appendSliceAssumeCapacity(&std.fmt.digits2(@intCast(unit_next_count)));
        text.appendSliceAssumeCapacity(@tagName(unit_next));
        return text.items;
    }
    text.appendSliceAssumeCapacity(
        stdx.formatDecimal(&decimal_buffer, .{ .value = seconds, .scale = 0 }),
    );
    text.appendSliceAssumeCapacity(" s");
    return text.items;
}

test "formatSize" {
    const TiB = stdx.GiB << 10;
    const PiB = TiB << 10;
    const cases = [_]struct { size: u64, text: []const u8 }{
        .{ .size = 0, .text = "0 B" },
        .{ .size = 999, .text = "999 B" },
        .{ .size = 1000, .text = "0.97 KiB" },
        .{ .size = 1023, .text = "0.99 KiB" },
        .{ .size = 1024, .text = "1.00 KiB" },
        .{ .size = 10 * stdx.KiB - 1, .text = "9.99 KiB" },
        .{ .size = 10 * stdx.KiB, .text = "10.0 KiB" },
        .{ .size = 100 * stdx.KiB - 1, .text = "99.9 KiB" },
        .{ .size = 100 * stdx.KiB, .text = "100 KiB" },
        .{ .size = 588 * stdx.KiB, .text = "588 KiB" },
        .{ .size = 1000 * stdx.KiB - 1, .text = "999 KiB" },
        .{ .size = 1000 * stdx.KiB, .text = "0.97 MiB" },
        .{ .size = 1000 * stdx.MiB - 1, .text = "999 MiB" },
        .{ .size = 1000 * stdx.MiB, .text = "0.97 GiB" },
        .{ .size = 1000 * stdx.GiB - 1, .text = "999 GiB" },
        .{ .size = 1000 * stdx.GiB, .text = "0.97 TiB" },
        .{ .size = 1229 * stdx.GiB, .text = "1.20 TiB" },
        .{ .size = 1864 * stdx.GiB, .text = "1.82 TiB" },
        .{ .size = 1000 * TiB - 1, .text = "999 TiB" },
        .{ .size = 1000 * TiB, .text = "0.97 PiB" },
        .{ .size = 1000 * PiB - 1, .text = "999 PiB" },
        .{ .size = 1000 * PiB, .text = "0.97 EiB" },
    };
    var text_buffer: [size_text_size_max]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.text, formatSize(&text_buffer, case.size));
    }
}

test "formatSize when the size is largest" {
    var text_buffer: [size_text_size_max]u8 = undefined;
    const text = formatSize(&text_buffer, std.math.maxInt(u64));
    try std.testing.expectEqualStrings("15.9 EiB", text);
    try std.testing.expectEqual(size_text_size_max, text.len);
}

/// This checks that `text` is `size` in its unit, rounded down to its last digit.
fn expectSize(size: u64, text: []const u8) !void {
    const number_text, const symbol = std.mem.cutScalar(u8, text, ' ') orelse
        return error.TestUnexpectedResult;
    const unit = std.meta.stringToEnum(SizeUnit, symbol) orelse return error.TestUnexpectedResult;
    const unit_size: u128 = @backingInt(unit);

    const integer_text, const fraction_text =
        std.mem.cutScalar(u8, number_text, '.') orelse .{ number_text, "" };
    const denominator = std.math.pow(u128, 10, fraction_text.len);
    const integer: u128 = stdx.parseDecimal(integer_text) orelse return error.TestUnexpectedResult;
    const fraction: u128 =
        if (fraction_text.len == 0) 0 else try std.fmt.parseInt(u64, fraction_text, 10);
    const value = integer * denominator + fraction;
    try std.testing.expect(value * unit_size <= size * denominator);
    try std.testing.expect(size * denominator < (value + 1) * unit_size);
}

test "formatSize when the size is random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();

    var text_buffer: [size_text_size_max]u8 = undefined;
    for (0..10_000) |_| {
        // This shift makes every unit common, since most `u64` values are in EiB.
        const size = random.int(u64) >> random.int(u6);
        try expectSize(size, formatSize(&text_buffer, size));
    }
}

test "formatMemorySize" {
    const cases = [_]struct { size: u64, text: []const u8 }{
        .{ .size = 0, .text = "0 B" },
        .{ .size = 999, .text = "999 B" },
        .{ .size = 1000, .text = "0.97 KiB" },
        .{ .size = 4608 * stdx.KiB, .text = "4.50 MiB" },
        .{ .size = 107_374_182, .text = "102 MiB" },
        .{ .size = 107_374_183, .text = "0.10 GiB" },
        .{ .size = 287 * stdx.MiB, .text = "0.28 GiB" },
        .{ .size = stdx.GiB - 1, .text = "0.99 GiB" },
        .{ .size = stdx.GiB, .text = "1.00 GiB" },
        .{ .size = 3 * stdx.GiB, .text = "3.00 GiB" },
        .{ .size = 10 * stdx.GiB - 1, .text = "9.99 GiB" },
        .{ .size = 10 * stdx.GiB, .text = "10.0 GiB" },
        .{ .size = 19252 * stdx.MiB, .text = "18.8 GiB" },
        .{ .size = 30 * stdx.GiB, .text = "30.0 GiB" },
        .{ .size = 100 * stdx.GiB - 1, .text = "99.9 GiB" },
        .{ .size = 100 * stdx.GiB, .text = "100 GiB" },
        .{ .size = 1000 * stdx.GiB - 1, .text = "999 GiB" },
        .{ .size = 1000 * stdx.GiB, .text = "1000 GiB" },
        .{ .size = 10_000 * stdx.GiB - 1, .text = "9999 GiB" },
        .{ .size = 10_000 * stdx.GiB, .text = "9.76 TiB" },
    };
    var text_buffer: [size_text_size_max]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.text, formatMemorySize(&text_buffer, case.size));
    }
}

test "formatMemorySize when the size is largest" {
    var text_buffer: [size_text_size_max]u8 = undefined;
    const text = formatMemorySize(&text_buffer, std.math.maxInt(u64));
    try std.testing.expectEqualStrings("15.9 EiB", text);
    try std.testing.expectEqual(size_text_size_max, text.len);
}

test "formatMemorySize when the size is random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();

    var text_buffer: [size_text_size_max]u8 = undefined;
    for (0..10_000) |_| {
        // This shift makes every unit common, since most `u64` values are in EiB.
        const size = random.int(u64) >> random.int(u6);
        try expectSize(size, formatMemorySize(&text_buffer, size));
    }
}

test "formatDuration" {
    const day = std.time.s_per_day;
    const hour = std.time.s_per_hour;
    const minute = std.time.s_per_min;
    const cases = [_]struct { seconds: u64, text: []const u8 }{
        .{ .seconds = 0, .text = "0 s" },
        .{ .seconds = minute - 1, .text = "59 s" },
        .{ .seconds = minute, .text = "1m 00s" },
        .{ .seconds = 65, .text = "1m 05s" },
        .{ .seconds = hour - 1, .text = "59m 59s" },
        .{ .seconds = hour, .text = "1h 00m" },
        .{ .seconds = 3 * hour + 7 * minute + 59, .text = "3h 07m" },
        .{ .seconds = day - 1, .text = "23h 59m" },
        .{ .seconds = day, .text = "1d 00h" },
        .{ .seconds = 21 * day + 5 * hour - 1, .text = "21d 04h" },
        .{ .seconds = 21 * day + 22 * hour, .text = "21d 22h" },
    };
    var text_buffer: [duration_text_size_max]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.text, formatDuration(&text_buffer, case.seconds));
    }
}

test "formatDuration when the seconds are largest" {
    var text_buffer: [duration_text_size_max]u8 = undefined;
    const text = formatDuration(&text_buffer, std.math.maxInt(u64));
    try std.testing.expectEqualStrings("213503982334601d 07h", text);
    try std.testing.expectEqual(duration_text_size_max, text.len);
}
