//! This holds the simulation tests.

const std = @import("std");
const assert = std.debug.assert;
const cpu = @import("cpu.zig");
const io_simulated = @import("io_simulated.zig");
const IO = io_simulated.IO;
const FakeFile = io_simulated.FakeFile;
const FakeCpuidLeaf = io_simulated.FakeCpuidLeaf;
const proc_stat_size_max = @import("sampler.zig").proc_stat_size_max;
const loadavg_size_max = @import("sampler.zig").loadavg_size_max;
const file_index_proc_stat = @import("sampler.zig").file_index_proc_stat;
const Sampler = @import("sampler.zig").SamplerType(IO);
const Simulator = @import("simulator.zig").Simulator;
const tick = @import("simulator.zig").tick;
const finish = @import("simulator.zig").finish;
const testing = std.testing;

/// These are the seeds that `zig build test` runs.
const seeds = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8 };

/// This is enough ticks for a file to go and come back in some seed.
const tick_count = 400;

test "Simulator.step" {
    var value_count: u32 = 0;
    var late_count: u32 = 0;
    var cut_count: u32 = 0;
    var gone_count: u32 = 0;
    var back_count: u32 = 0;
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
    }
    // Together the seeds reach every case below.
    try testing.expect(value_count > 0);
    try testing.expect(late_count > 0);
    try testing.expect(cut_count > 0);
    try testing.expect(gone_count > 0);
    try testing.expect(back_count > 0);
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

test "Sampler.sample" {
    var files = [_]FakeFile{
        .{ .path = "/proc/stat", .contents = proc_stat_text },
        .{ .path = "/proc/loadavg", .contents = "6.19 6.26 6.26 7/453 281372\n" },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    const first = tick(&io, &sampler);
    try testing.expectEqual(io.clockMs(), first.time_ms);
    try testing.expectEqual(proc_stat, first.proc_stat);
    try testing.expectEqual(453, first.thread_count);
    for (first.frequency_placeholders) |placeholders| try testing.expectEqual(null, placeholders);
    // The next tick reads each file again.
    files[0].contents = proc_stat_text_later;
    files[1].contents = "6.20 6.26 6.26 3/455 281380\n";
    const second = tick(&io, &sampler);
    try testing.expectEqual(proc_stat_later, second.proc_stat);
    try testing.expectEqual(455, second.thread_count);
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
    try testing.expectEqual(null, sampler.sample(io.clockMs()).proc_stat);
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
fn testCpuidLeaves(leaf_max: u32, brand: []const u8) [4]FakeCpuidLeaf {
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
    const brand_last: [cpu.brand_size_max]u8 = spaces[1..].* ++ "X".*;
    // This checks the byte order.
    // The low byte of `eax` holds the `A` of `AMD `.
    try testing.expectEqual(0x20444d41, testCpuidLeaves(0x80000004, brand)[1].registers.eax);
    const cases = [_]struct { leaf_max: u32, brand: []const u8, cpu_model: ?[]const u8 }{
        .{ .leaf_max = 0x80000004, .brand = brand, .cpu_model = "Ryzen 9 9955HX" },
        .{ .leaf_max = 0x80000003, .brand = brand, .cpu_model = null },
        .{ .leaf_max = 0x80000008, .brand = brand, .cpu_model = "Ryzen 9 9955HX" },
        .{ .leaf_max = 0x80000004, .brand = &brand_last, .cpu_model = "X" },
        // Intel pads its brand with leading spaces.
        .{
            .leaf_max = 0x80000004,
            .brand = "      Intel(R) Xeon(R) CPU E5520  @ 2.27GHz",
            .cpu_model = "Xeon E5520",
        },
        .{ .leaf_max = 0x80000004, .brand = "", .cpu_model = null },
        .{ .leaf_max = 0x80000004, .brand = &spaces, .cpu_model = null },
        // This gives 0 in every register.
        // The real IO gives the same on a CPU that is not x86_64.
        .{ .leaf_max = 0, .brand = "", .cpu_model = null },
    };
    for (cases) |case| {
        const leaves = testCpuidLeaves(case.leaf_max, case.brand);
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

test "Sampler.init when the file is missing" {
    var files = [_]FakeFile{.{ .path = "/proc/stat", .contents = null }};
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var sampler: Sampler = undefined;
    sampler.init(&io);
    defer sampler.deinit(&io);

    try testing.expectEqual(null, tick(&io, &sampler).proc_stat);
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
    const file = &sampler.files[file_index_proc_stat];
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
    const file = &sampler.files[file_index_proc_stat];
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
