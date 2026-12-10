//! This runs the sampler against a fake machine from a seed, with no real time.
//! After each tick, the sample must match the machine.
//! Run it with `zig build simulator -- --ticks=N --seed=N`.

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
const stdx = @import("stdx.zig");

/// This is the number of fields in a `cpu` line (`man 5 proc`).
const field_count = 10;

/// This ends the text, as the parser needs the `intr` line after the `cpuN` lines.
const intr_line = "intr 0\n";

/// This is the chance that a gone file comes back as a new file, each tick.
const back_chance: Chance = .{ .numerator = 1, .denominator = 8 };

/// This is the number of ticks in one simulated day.
const tick_count_default = std.time.ms_per_day / constants.tick_ms;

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
pub fn drain(io: *IO, sampler: *Sampler) void {
    var completion_count: u32 = 0;
    while (io.take()) |completion| : (completion_count += 1) {
        // Each file and the inotify instance have at most one read pending.
        assert(completion_count < sampler.files.len + 1);
        sampler.complete(io, completion);
    }
}

/// This counts the reads that the fake kernel holds.
/// A read counts from its queueing until its completion is taken.
fn readCount(io: *const IO) u32 {
    return io.queued_count + io.running_count + io.completed_count;
}

/// This turns off the faults that delay a read, then takes every pending read.
/// Only the read of the inotify instance can stay pending, as it waits for an event.
/// Then `Sampler.deinit` can close the files.
pub fn finish(io: *IO, sampler: *Sampler) void {
    io.options.read_slow = .never;
    io.options.submit_partial = .never;
    io.options.wait_early = .never;
    // A slow read is done at most 2 ticks after the kernel takes it.
    // Each wait takes a completion or a tick.
    // So `files.len + 2` waits are enough.
    for (0..sampler.files.len + 2) |_| {
        io.submitAndWait(constants.tick_ms);
        drain(io, sampler);
        if (std.mem.allEqual(bool, io.slots_pending.getPtrConst(.file_read), false)) return;
    }
    unreachable;
}

pub const Parsed = union(enum) {
    arguments: Arguments,
    bad_argument: BadArgument,
};

pub const Arguments = struct {
    /// This limit keeps the `u32` counts of the run from overflowing.
    /// Each count starts at zero and grows by at most one per tick.
    tick_count: u32,
    /// This is `null` when the run draws its own seed.
    seed: ?u64,
};

/// This holds the whole argument, like `--ticks=0`, for the error message.
pub const BadArgument = struct {
    reason: enum { unexpected_argument, duplicate_argument, bad_tick_count, bad_seed },
    argument: []const u8,
};

/// This returns the arguments, or the first bad argument.
pub fn parseArguments(arguments: []const [*:0]const u8) Parsed {
    var tick_count: ?u32 = null;
    var seed: ?u64 = null;
    for (arguments) |argument_pointer| {
        const argument = std.mem.span(argument_pointer);
        const flag, const value = std.mem.cutScalar(u8, argument, '=') orelse .{ argument, "" };
        if (std.mem.eql(u8, flag, "--ticks")) {
            if (tick_count != null) return badArgument(.duplicate_argument, argument);
            tick_count = parseTickCount(value) orelse
                return badArgument(.bad_tick_count, argument);
        } else if (std.mem.eql(u8, flag, "--seed")) {
            if (seed != null) return badArgument(.duplicate_argument, argument);
            seed = stdx.parseDecimal(value) orelse return badArgument(.bad_seed, argument);
        } else {
            return badArgument(.unexpected_argument, argument);
        }
    }
    return .{ .arguments = .{ .tick_count = tick_count orelse tick_count_default, .seed = seed } };
}

fn badArgument(reason: @FieldType(BadArgument, "reason"), argument: []const u8) Parsed {
    return .{ .bad_argument = .{ .reason = reason, .argument = argument } };
}

fn parseTickCount(text: []const u8) ?u32 {
    const decimal = stdx.parseDecimal(text) orelse return null;
    const tick_count = std.math.cast(u32, decimal) orelse return null;
    return if (tick_count == 0) null else tick_count;
}

fn printBadArgument(bad_argument: BadArgument) void {
    const argument = bad_argument.argument;
    const flag, const value = std.mem.cutScalar(u8, argument, '=') orelse .{ argument, "" };
    switch (bad_argument.reason) {
        .unexpected_argument => std.debug.print("error: unexpected argument: '{s}'\n", .{argument}),
        .duplicate_argument => std.debug.print("error: {s}: duplicate argument\n", .{flag}),
        .bad_tick_count => std.debug.print(
            "error: {s}: expected an integer from 1 to {d}, but found '{s}'\n",
            .{ flag, std.math.maxInt(u32), value },
        ),
        .bad_seed => std.debug.print(
            "error: {s}: expected an integer from 0 to {d}, but found '{s}'\n",
            .{ flag, std.math.maxInt(u64), value },
        ),
    }
}

/// This holds the inputs needed to replay a run.
const Replay = struct { tick_count: u32, seed: u64 };

fn printReplay(replay: Replay) void {
    std.debug.print("replay: zig build simulator -- --ticks={d} --seed={d}\n", .{
        replay.tick_count, replay.seed,
    });
}

/// This gives the panic handler the current run's inputs.
var replay_running: ?Replay = null;

/// This prints the replay command before Zig reports the panic.
pub const panic = std.debug.FullPanic(panicWithReplay);

fn panicWithReplay(message: []const u8, address: ?usize) noreturn {
    if (replay_running) |replay| {
        // A second panic skips the replay line.
        replay_running = null;
        printReplay(replay);
    }
    std.debug.defaultPanic(message, address);
}

/// This runs one seed and exits with a non-zero code when it fails.
pub fn main(init: std.process.Init.Minimal) !void {
    const vector = init.args.vector;
    // This skips the program name, when there is one.
    const arguments = switch (parseArguments(vector[@min(1, vector.len)..])) {
        .arguments => |value| value,
        .bad_argument => |bad_argument| {
            printBadArgument(bad_argument);
            std.process.exit(1);
        },
    };
    const seed = arguments.seed orelse seed: {
        var seed_random: u64 = undefined;
        std.Io.Threaded.global_single_threaded.io().random(std.mem.asBytes(&seed_random));
        break :seed seed_random;
    };
    std.debug.print("seed={d}\n", .{seed});

    const replay: Replay = .{ .tick_count = arguments.tick_count, .seed = seed };
    replay_running = replay;
    var simulator: Simulator = undefined;
    simulator.init(seed);
    errdefer printReplay(replay);
    for (0..arguments.tick_count) |_| try simulator.step();
    simulator.deinit();
    std.debug.print("ticks={d} values={d} late={d} cut={d} gone={d} back={d}\n", .{
        arguments.tick_count,
        simulator.value_count,
        simulator.late_count,
        simulator.cut_count,
        simulator.gone_count,
        simulator.back_count,
    });
}
