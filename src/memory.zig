//! This reads the machine's memory from `/proc/meminfo` and the hugepage pools.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx.zig");

const page_size_2mib = 2 * stdx.MiB;
const page_size_1gib = 1 * stdx.GiB;

const value_kib_max = std.math.maxInt(u64) / stdx.KiB;

/// This holds `/proc/meminfo` values in KiB (`fs/proc/meminfo.c`).
pub const Meminfo = struct {
    MemTotal: u64,
    MemFree: u64,
    Buffers: u64,
    Cached: u64,
    SwapTotal: u64,
    SwapFree: u64,
    Shmem: u64,
    SReclaimable: u64,
    /// This covers every hugepage size, unlike `HugePages_Total` (`mm/hugetlb.c`).
    Hugetlb: u64,
};

/// This is `null` when a key is missing or repeated, or a value is bad or above `value_kib_max`.
pub fn parseMeminfo(text: []const u8) ?Meminfo {
    var meminfo: Meminfo = undefined;
    inline for (comptime std.meta.fieldNames(Meminfo)) |key| {
        const value_kib = stdx.parseKeyValue(.{ .text = text, .key = key }) orelse return null;
        if (value_kib > value_kib_max) return null;
        @field(meminfo, key) = value_kib;
    }
    return meminfo;
}

/// This splits `MemTotal` into four parts: used, hugepages, cache, and free.
pub const Memory = struct {
    size_total: u64,
    size_used: u64,
    size_cache: u64,
    size_free: u64,
    hugepage_size_total: u64,
    /// This counts a reserved hugepage as free until it is touched (`mm/hugetlb.c`).
    hugepage_size_used: ?u64,
    swap_size_total: u64,
    swap_size_used: ?u64,

    comptime {
        assert(@sizeOf(Memory) == 80);
    }

    pub fn fromMeminfo(meminfo: *const Meminfo, options: struct {
        hugepage_count_free_2mib: ?u64,
        hugepage_count_free_1gib: ?u64,
    }) Memory {
        inline for (comptime std.meta.fieldNames(Meminfo)) |key| {
            assert(@field(meminfo, key) <= value_kib_max);
        }

        // Shared memory is in `Cached`, but it is in use (`Documentation/filesystems/proc.rst`).
        const cache_kib = meminfo.Buffers + meminfo.Cached + meminfo.SReclaimable -| meminfo.Shmem;
        // The counters are read at different moments, so the parts can add up past `MemTotal`.
        const used_kib = meminfo.MemTotal -| meminfo.MemFree -| meminfo.Hugetlb -| cache_kib;
        const memory: Memory = .{
            .size_total = meminfo.MemTotal * stdx.KiB,
            .size_used = used_kib * stdx.KiB,
            .size_cache = @min(cache_kib, meminfo.MemTotal) * stdx.KiB,
            .size_free = meminfo.MemFree * stdx.KiB,
            .hugepage_size_total = meminfo.Hugetlb * stdx.KiB,
            .hugepage_size_used = calculateHugepageSizeUsed(.{
                .size_total = meminfo.Hugetlb * stdx.KiB,
                .count_free_2mib = options.hugepage_count_free_2mib,
                .count_free_1gib = options.hugepage_count_free_1gib,
            }),
            .swap_size_total = meminfo.SwapTotal * stdx.KiB,
            .swap_size_used = if (meminfo.SwapFree > meminfo.SwapTotal)
                null
            else
                (meminfo.SwapTotal - meminfo.SwapFree) * stdx.KiB,
        };
        assert(memory.size_used + memory.size_cache <= memory.size_total);
        if (memory.hugepage_size_used) |size| assert(size <= memory.hugepage_size_total);
        if (memory.swap_size_used) |size| assert(size <= memory.swap_size_total);
        return memory;
    }
};

fn calculateHugepageSizeUsed(options: struct {
    size_total: u64,
    count_free_2mib: ?u64,
    count_free_1gib: ?u64,
}) ?u64 {
    const count_free_2mib = options.count_free_2mib orelse return null;
    const count_free_1gib = options.count_free_1gib orelse return null;
    const size_free_2mib = std.math.mul(u64, count_free_2mib, page_size_2mib) catch return null;
    const size_free_1gib = std.math.mul(u64, count_free_1gib, page_size_1gib) catch return null;
    const size_free = std.math.add(u64, size_free_2mib, size_free_1gib) catch return null;
    // The free counts come from other files read later, so they can exceed `Hugetlb`.
    return std.math.sub(u64, options.size_total, size_free) catch null;
}

/// These lines come from a node's `/proc/meminfo`.
const meminfo_lines = [_][]const u8{
    "MemTotal:       31491200 kB\n",
    "MemFree:          261896 kB\n",
    "Buffers:        14252880 kB\n",
    "Cached:          2924984 kB\n",
    "SwapCached:       201012 kB\n",
    "SwapTotal:      32161788 kB\n",
    "SwapFree:       28420740 kB\n",
    "Shmem:            253940 kB\n",
    "SReclaimable:    2838548 kB\n",
    "ShmemHugePages:        0 kB\n",
    "HugePages_Total:    2048\n",
    "Hugetlb:         8388608 kB\n",
};

const meminfo_text = stdx.joinLines(&meminfo_lines);

const meminfo_node: Meminfo = .{
    .MemTotal = 31491200,
    .MemFree = 261896,
    .Buffers = 14252880,
    .Cached = 2924984,
    .SwapTotal = 32161788,
    .SwapFree = 28420740,
    .Shmem = 253940,
    .SReclaimable = 2838548,
    .Hugetlb = 8388608,
};

test "parseMeminfo" {
    try std.testing.expectEqual(meminfo_node, parseMeminfo(meminfo_text));
}

test "parseMeminfo when a key is missing or repeated" {
    comptime assert(meminfo_lines.len == std.meta.fieldNames(Meminfo).len + 3);
    inline for (meminfo_lines, 0..) |line, index| {
        const is_read = @hasField(Meminfo, std.mem.sliceTo(line, ':'));
        const expected: ?Meminfo = if (is_read) null else meminfo_node;
        const lines_missing = meminfo_lines[0..index] ++ meminfo_lines[index + 1 ..];
        const text_missing = comptime stdx.joinLines(lines_missing);
        try std.testing.expectEqual(expected, parseMeminfo(text_missing));
        try std.testing.expectEqual(expected, parseMeminfo(meminfo_text ++ line));
    }
}

test "parseMeminfo when a value is too big" {
    const rest = comptime stdx.joinLines(meminfo_lines[1..]);
    const text_max = std.fmt.comptimePrint("MemTotal: {d} kB\n", .{value_kib_max}) ++ rest;
    const text_over = std.fmt.comptimePrint("MemTotal: {d} kB\n", .{value_kib_max + 1}) ++ rest;
    var expected = meminfo_node;
    expected.MemTotal = value_kib_max;
    try std.testing.expectEqual(expected, parseMeminfo(text_max));
    try std.testing.expectEqual(null, parseMeminfo(text_over));
}

test "parseMeminfo when the text is cut" {
    for (0..meminfo_text.len) |size| {
        try std.testing.expectEqual(null, parseMeminfo(meminfo_text[0..size]));
    }
}

test "parseMeminfo when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [meminfo_text.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, meminfo_text);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        const meminfo = parseMeminfo(&text_buffer) orelse continue;
        inline for (comptime std.meta.fieldNames(Meminfo)) |key| {
            try std.testing.expect(@field(meminfo, key) <= value_kib_max);
        }
    }
}

test "Memory.fromMeminfo" {
    const memory = Memory.fromMeminfo(&meminfo_node, .{
        .hugepage_count_free_2mib = 1894,
        .hugepage_count_free_1gib = 4,
    });
    try std.testing.expectEqual(Memory{
        .size_total = 32246988800,
        .size_used = 3152101376,
        .size_cache = 20236771328,
        .size_free = 268181504,
        .hugepage_size_total = 8589934592,
        .hugepage_size_used = 322961408,
        .swap_size_total = 32933670912,
        .swap_size_used = 3830833152,
    }, memory);
    const size_parts =
        memory.size_used + memory.hugepage_size_total + memory.size_cache + memory.size_free;
    try std.testing.expectEqual(memory.size_total, size_parts);
}

test "Memory.fromMeminfo when the swap is free" {
    var meminfo = meminfo_node;
    meminfo.SwapFree = meminfo.SwapTotal;
    const memory = Memory.fromMeminfo(&meminfo, .{
        .hugepage_count_free_2mib = 1894,
        .hugepage_count_free_1gib = 4,
    });
    try std.testing.expectEqual(0, memory.swap_size_used);
}

test "Memory.fromMeminfo when the hugepages are free" {
    const memory = Memory.fromMeminfo(&meminfo_node, .{
        .hugepage_count_free_2mib = 2048,
        .hugepage_count_free_1gib = 4,
    });
    try std.testing.expectEqual(0, memory.hugepage_size_used);
}

test "Memory.fromMeminfo when the readings disagree" {
    var meminfo = meminfo_node;
    meminfo.Shmem = 100_000_000;
    meminfo.SwapFree = meminfo.SwapTotal + 1;
    var memory = Memory.fromMeminfo(&meminfo, .{
        .hugepage_count_free_2mib = 2049,
        .hugepage_count_free_1gib = 4,
    });
    try std.testing.expectEqual(0, memory.size_cache);
    try std.testing.expectEqual(null, memory.swap_size_used);
    try std.testing.expectEqual(null, memory.hugepage_size_used);

    meminfo = meminfo_node;
    meminfo.Buffers = meminfo.MemTotal;
    memory = Memory.fromMeminfo(&meminfo, .{
        .hugepage_count_free_2mib = 1894,
        .hugepage_count_free_1gib = 4,
    });
    try std.testing.expectEqual(meminfo.MemTotal * stdx.KiB, memory.size_cache);
    try std.testing.expectEqual(0, memory.size_used);
}

test "Memory.fromMeminfo when a hugepage count is unknown" {
    var memory = Memory.fromMeminfo(&meminfo_node, .{
        .hugepage_count_free_2mib = null,
        .hugepage_count_free_1gib = 4,
    });
    try std.testing.expectEqual(null, memory.hugepage_size_used);

    memory = Memory.fromMeminfo(&meminfo_node, .{
        .hugepage_count_free_2mib = 1894,
        .hugepage_count_free_1gib = null,
    });
    try std.testing.expectEqual(null, memory.hugepage_size_used);
}

test "Memory.fromMeminfo when a free hugepage size overflows" {
    const count_max = std.math.maxInt(u64);
    var memory = Memory.fromMeminfo(&meminfo_node, .{
        .hugepage_count_free_2mib = count_max,
        .hugepage_count_free_1gib = 0,
    });
    try std.testing.expectEqual(null, memory.hugepage_size_used);

    memory = Memory.fromMeminfo(&meminfo_node, .{
        .hugepage_count_free_2mib = 0,
        .hugepage_count_free_1gib = count_max,
    });
    try std.testing.expectEqual(null, memory.hugepage_size_used);

    const count_2mib = count_max / page_size_2mib;
    const count_1gib = count_max / page_size_1gib;
    comptime assert(count_2mib * page_size_2mib + count_1gib * page_size_1gib > count_max);
    memory = Memory.fromMeminfo(&meminfo_node, .{
        .hugepage_count_free_2mib = count_2mib,
        .hugepage_count_free_1gib = count_1gib,
    });
    try std.testing.expectEqual(null, memory.hugepage_size_used);
}
