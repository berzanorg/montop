//! This runs the sampler against a fake machine from a seed, with no real time.
//! After each tick, the sample must match the machine.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const io_simulated = @import("io_simulated.zig");
const IO = io_simulated.IO;
const FakeFile = io_simulated.FakeFile;
const Chance = io_simulated.Chance;
const Sample = @import("history.zig").Sample;
const proc_stat_size_max = @import("sampler.zig").proc_stat_size_max;
const proc_stat_line_size_max = @import("sampler.zig").proc_stat_line_size_max;
const Sampler = @import("sampler.zig").SamplerType(IO);

/// This is the number of fields in a `cpu` line (`man 5 proc`).
const field_count = 10;

/// This ends the text, as the parser needs the `intr` line after the `cpuN` lines.
const intr_line = "intr 0\n";

/// This is the chance that a gone file comes back as a new file, each tick.
const back_chance: Chance = .{ .numerator = 1, .denominator = 8 };

comptime {
    // This makes `cpu127` the longest CPU name.
    assert(cpu.cpu_count_max == 128);
    // The longest line the writer makes is a `cpu127` line.
    // The `cpu` line is shorter.
    assert(proc_stat_line_size_max == "cpu127".len + field_count * (" ".len + 20) + "\n".len);
    // So every write fits the buffer.
    assert((cpu.cpu_count_max + 1) * proc_stat_line_size_max + intr_line.len <= proc_stat_size_max);
}

/// This is one run from a seed, with a fake machine, the fake kernel and the sampler.
/// The machine's `/proc/stat` changes every tick.
/// A change can cut the file or remove it.
/// A removed file can come back as a new file.
pub const Simulator = struct {
    generator: std.Random.DefaultPrng,
    cpu_count: u32,
    /// These are each CPU's fields in `USER_HZ` ticks.
    cpu_fields: [cpu.cpu_count_max][field_count]u64,
    cut_chance: Chance,
    gone_chance: Chance,
    text_buffer: [proc_stat_size_max]u8,
    /// This is the size of the whole text, before any cut.
    text_size: usize,
    /// This is the file table of the fake kernel.
    files: [1]FakeFile,
    io: IO,
    sampler: Sampler,
    /// This is the version of the file that the sampler opened.
    replace_count_opened: u32,
    value_count: u32,
    /// This counts the ticks without a read queued and done in that tick.
    late_count: u32,
    cut_count: u32,
    gone_count: u32,
    back_count: u32,

    /// This fills the run in place, as its file, fake kernel and sampler point into it.
    pub fn init(simulator: *Simulator, seed: u64) void {
        simulator.generator = .init(seed);
        const random = simulator.generator.random();
        simulator.cpu_count = random.intRangeAtMost(u32, 1, cpu.cpu_count_max);
        for (&simulator.cpu_fields) |*fields| {
            // This leaves room to grow, so no sum overflows.
            for (fields) |*field| field.* = random.uintLessThan(u64, 1 << 40);
        }
        simulator.cut_chance = .{ .numerator = random.uintAtMost(u32, 4), .denominator = 16 };
        // A gone file gives the sampler no more values.
        // So the file goes rarely.
        simulator.gone_chance = .{ .numerator = random.uintAtMost(u32, 1), .denominator = 512 };
        simulator.files = .{.{ .path = "/proc/stat", .contents = simulator.writeProcStat() }};
        simulator.io = IO.init(&simulator.files, faultOptions(random));
        simulator.sampler.init(&simulator.io);
        simulator.replace_count_opened = simulator.files[0].replace_count;
        simulator.value_count = 0;
        simulator.late_count = 0;
        simulator.cut_count = 0;
        simulator.gone_count = 0;
        simulator.back_count = 0;
    }

    /// This takes every pending read, then closes the files.
    pub fn deinit(simulator: *Simulator) void {
        finish(&simulator.io, &simulator.sampler);
        simulator.sampler.deinit(&simulator.io);
        simulator.io.deinit();
    }

    /// This runs one tick and checks the sample against the file.
    pub fn step(simulator: *Simulator) !void {
        const io = &simulator.io;
        simulator.change();
        // The fake kernel's counts show whether a read is pending.
        // The check does not trust the sampler's own state.
        // With no read pending, the sampler must queue one.
        const can_queue = readCount(io) == 0;
        const sample = tick(io, &simulator.sampler);
        const is_done = readCount(io) == 0;
        if (!can_queue or !is_done) simulator.late_count += 1;

        // The file changes only before the deadline work.
        // So a value must show this tick's file.
        const file = simulator.files[0];
        const is_same_file = file.replace_count == simulator.replace_count_opened;
        const contents = if (can_queue and is_done and is_same_file) file.contents else null;
        const expected = if (contents) |text| simulator.expectedProcStat(text) else null;
        try std.testing.expectEqual(expected, sample.proc_stat);
        if (sample.proc_stat != null) simulator.value_count += 1;

        io.submitAndWait(constants.tick_ms);
        drain(io, &simulator.sampler);
    }

    /// This moves the machine one tick ahead.
    fn change(simulator: *Simulator) void {
        const random = simulator.generator.random();
        for (simulator.cpu_fields[0..simulator.cpu_count]) |*fields| {
            // This draws 0 to 25 from the generator directly.
            // It skips the indirect call in `random.uintAtMost`, which is slow in Debug.
            for (fields) |*field| field.* += simulator.generator.next() % 26;
        }
        const text = simulator.writeProcStat();
        const file = &simulator.files[0];
        if (file.contents == null and !draw(random, back_chance)) return;
        file.change_count += 1;
        if (file.contents == null) {
            file.replace_count += 1;
            file.contents = text;
            simulator.back_count += 1;
        } else if (draw(random, simulator.gone_chance)) {
            file.contents = null;
            simulator.gone_count += 1;
        } else if (draw(random, simulator.cut_chance)) {
            file.contents = text[0..random.uintLessThan(usize, text.len)];
            simulator.cut_count += 1;
        } else {
            file.contents = text;
        }
    }

    /// This returns what `cpu.parseProcStat` must give for the file's text.
    /// For a whole text it adds up the machine's own counts.
    /// This way the check does not trust the parser.
    /// A cut text needs the parser, as its value depends on where the cut falls.
    pub fn expectedProcStat(simulator: *const Simulator, text: []const u8) ?cpu.ProcStat {
        assert(@intFromPtr(text.ptr) == @intFromPtr(&simulator.text_buffer));
        assert(text.len <= simulator.text_size);
        if (text.len < simulator.text_size) return cpu.parseProcStat(text);
        var expected: cpu.ProcStat = .{
            .time_ticks_busy = 0,
            .time_ticks_total = 0,
            .cpu_count = simulator.cpu_count,
            .cpu_time_ticks_busy = @splat(null),
        };
        for (simulator.cpu_fields[0..simulator.cpu_count], 0..) |fields, cpu_number| {
            // The fields are in the order of `man 5 proc`.
            // `guest` and `guest_nice` are not counted, as Linux counts them inside `user` and
            // `nice` (`kernel/sched/cputime.c`).
            const user, const nice, const system, const idle, const iowait = fields[0..5].*;
            const irq, const softirq, const steal = fields[5..8].*;
            const busy = user + nice + system + irq + softirq + steal;
            expected.cpu_time_ticks_busy[cpu_number] = busy;
            expected.time_ticks_busy += busy;
            expected.time_ticks_total += busy + idle + iowait;
        }
        return expected;
    }

    /// This writes `/proc/stat` as `fs/proc/stat.c` does, up to the `intr` line.
    fn writeProcStat(simulator: *Simulator) []const u8 {
        var writer: std.Io.Writer = .fixed(&simulator.text_buffer);
        const cpu_fields = simulator.cpu_fields[0..simulator.cpu_count];
        // The comptime asserts above show that the buffer holds the longest text.
        writeProcStatLines(&writer, cpu_fields) catch unreachable;
        const text = writer.buffered();
        simulator.text_size = text.len;
        return text;
    }
};

fn writeProcStatLines(
    writer: *std.Io.Writer,
    cpu_fields: []const [field_count]u64,
) std.Io.Writer.Error!void {
    assert(cpu_fields.len <= cpu.cpu_count_max);
    var totals: [field_count]u64 = @splat(0);
    for (cpu_fields) |fields| {
        for (&totals, fields) |*total, field| total.* += field;
    }
    try writer.writeAll("cpu ");
    for (totals) |total| try writer.print(" {d}", .{total});
    try writer.writeAll("\n");
    for (cpu_fields, 0..) |fields, cpu_number| {
        try writer.print("cpu{d}", .{cpu_number});
        for (fields) |field| try writer.print(" {d}", .{field});
        try writer.writeAll("\n");
    }
    try writer.writeAll(intr_line);
}

/// This draws whether an event happens.
fn draw(random: std.Random, chance: Chance) bool {
    assert(chance.denominator > 0);
    assert(chance.numerator <= chance.denominator);
    return random.uintLessThan(u32, chance.denominator) < chance.numerator;
}

/// This draws the chance of each fault of the fake kernel.
fn faultOptions(random: std.Random) io_simulated.Options {
    return .{
        .seed = random.int(u64),
        .read_slow = faultChance(random),
        .submit_partial = faultChance(random),
        .wait_early = faultChance(random),
        .wait_late = faultChance(random),
        .clock_jump = faultChance(random),
        .completion_shuffle = faultChance(random),
    };
}

/// This draws a chance from never to 1 in 4.
fn faultChance(random: std.Random) Chance {
    return .{ .numerator = random.uintAtMost(u32, 4), .denominator = 16 };
}

/// This runs the work of one deadline: queue, submit, take every completion, sample.
pub fn tick(io: *IO, sampler: *Sampler) Sample {
    sampler.queue(io);
    io.submit();
    drain(io, sampler);
    return sampler.sample(io.clockMs());
}

/// This takes every ready completion.
fn drain(io: *IO, sampler: *Sampler) void {
    var completion_count: u32 = 0;
    while (io.take()) |completion| : (completion_count += 1) {
        // Each file has at most one read pending.
        assert(completion_count < sampler.files.len);
        sampler.complete(completion);
    }
}

/// This counts the reads that the fake kernel holds.
/// A read counts from its queueing until its completion is taken.
fn readCount(io: *const IO) u32 {
    return io.queued_count + io.running_count + io.completed_count;
}

/// This turns off the faults that delay a read, then takes every pending read.
/// Then `Sampler.deinit` can close the files.
pub fn finish(io: *IO, sampler: *Sampler) void {
    io.options.read_slow = .never;
    io.options.submit_partial = .never;
    io.options.wait_early = .never;
    // A slow read is done at most 2 ticks after the kernel takes it.
    io.submitAndWait(constants.tick_ms);
    io.submitAndWait(constants.tick_ms);
    drain(io, sampler);
    assert(readCount(io) == 0);
}
