//! This runs the sampler against a fake machine from a seed, with no real time.
//! The machine has `/proc/stat` and the Monad units, which start, stop and restart.
//! After each tick, the sample must match the machine.
//! Run it with `zig build simulator -- --ticks=N --seed=N`.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const io_simulated = @import("io_simulated.zig");
const service = @import("service.zig");
const stdx = @import("stdx.zig");
const cgroup_open_try_count_max = @import("sampler.zig").cgroup_open_try_count_max;
const cgroup_system_slice_path = @import("sampler.zig").cgroup_system_slice_path;
const proc_stat_line_size_max = @import("sampler.zig").proc_stat_line_size_max;
const proc_stat_size_max = @import("sampler.zig").proc_stat_size_max;
const CgroupFileKind = @import("sampler.zig").CgroupFileKind;
const Chance = io_simulated.Chance;
const FakeCpuidLeaf = io_simulated.FakeCpuidLeaf;
const FakeFile = io_simulated.FakeFile;
const IO = io_simulated.IO;
const Sample = @import("history.zig").Sample;
const Sampler = @import("sampler.zig").SamplerType(IO);
const Unit = service.Unit;

/// This is the number of fields in a `cpu` line (`man 5 proc`).
const field_count = 10;

/// This ends the text, as the parser needs the `intr` line after the `cpuN` lines.
const intr_line = "intr 0\n";

/// This is the chance that a gone file comes back as a new file, each tick.
const back_chance: Chance = .{ .numerator = 1, .denominator = 8 };

/// These are the chances of each unit change, per tick.
/// Fewer stops than starts keep most units running.
/// Yet enough stay down for a burst to overflow the inotify queue.
const unit_start_chance: Chance = .{ .numerator = 1, .denominator = 16 };
const unit_stop_chance: Chance = .{ .numerator = 1, .denominator = 32 };
const unit_restart_chance: Chance = .{ .numerator = 1, .denominator = 64 };
/// This is the chance that every stopped unit starts in the same tick.
const unit_burst_chance: Chance = .{ .numerator = 1, .denominator = 64 };
/// This is the chance, at each start, that one file of the unit stays missing.
const unit_missing_file_chance: Chance = .{ .numerator = 1, .denominator = 8 };
/// This is the chance that the foreign folder is made again.
const foreign_start_chance: Chance = .{ .numerator = 1, .denominator = 16 };

/// This is the most ticks after a start at which a missing file appears.
/// Twice the tries lets some files come after the last try.
const missing_tick_count_max = 2 * cgroup_open_try_count_max;

/// This is the most free deadlines of an unchanged unit before the sampler must read it.
/// A deadline is free when no read of the unit is pending and the fake kernel holds no event.
/// A slow read keeps the unit's files busy for many ticks, and a late event comes in a later tick.
/// At the first free deadline, the old files fail to read, or the unit opens.
/// Once all old reads finish, the next free deadline can open the files.
/// Open files give a reading even while their new reads are pending.
/// Two free deadlines are enough.
/// The third is a spare.
const free_deadline_count_max = 3;

/// This is the row of `system.slice` in the file table, after `/proc/stat`.
const cgroup_system_slice_row = 1;

/// This is the number of rows of a unit: its folder, then its files.
const unit_row_count = 1 + CgroupFileKind.count;

/// This is the row of the first unit's folder.
const unit_row_first = 2;

/// This is the row of a folder made in `system.slice` that is not a unit.
const foreign_row = unit_row_first + service.service_count * unit_row_count;

/// This is the number of rows of the file table.
const row_count = foreign_row + 1;

/// This is the path of each row of the file table.
const row_paths: [row_count][:0]const u8 = paths: {
    var paths: [row_count][:0]const u8 = undefined;
    paths[0] = "/proc/stat";
    paths[cgroup_system_slice_row] = cgroup_system_slice_path;
    for (std.enums.values(Unit)) |unit| {
        const folder = std.fmt.comptimePrint(
            cgroup_system_slice_path ++ "/{s}.service",
            .{unit.name()},
        );
        const row_first = calculateRowFirstForUnit(unit);
        paths[row_first] = folder;
        for (std.enums.values(CgroupFileKind), 1..) |file, offset| {
            paths[row_first + offset] = std.fmt.comptimePrint("{s}/{s}", .{ folder, file.name() });
        }
    }
    paths[foreign_row] = cgroup_system_slice_path ++ "/foreign.service";
    break :paths paths;
};

/// This returns the first row of the unit, its folder.
fn calculateRowFirstForUnit(unit: Unit) usize {
    return unit_row_first + @as(usize, @backingInt(unit)) * unit_row_count;
}

/// This is the most bytes of a unit's file that the machine writes.
const unit_text_size_max = 256;

comptime {
    // The longest text is `memory.stat`.
    // Each line has a key, a space, up to 20 digits and a newline.
    var size: usize = 0;
    for (std.meta.fieldNames(service.MemoryStat)) |key| {
        size += key.len + " ".len + 20 + "\n".len;
    }
    assert(size <= unit_text_size_max);
    // `expectUnits` and `writeUnit` take the files in this order.
    assert(std.mem.eql(
        CgroupFileKind,
        std.enums.values(CgroupFileKind),
        &.{ .cpu_stat, .memory_stat, .pids_current },
    ));
}

/// This is a unit of the fake machine: what its files say, and when a missing file appears.
const FakeUnit = struct {
    usage_usec: u64,
    memory_stat: service.MemoryStat,
    thread_count: u32,
    /// This is the number of ticks until the missing file appears, or 0 when no file is missing.
    missing_tick_count_remaining: u32,
    /// This is the number of free deadlines before the sampler must read the unit.
    /// It is `null` when the sampler may never open the unit.
    free_deadline_count_remaining: ?u32,
    /// These hold the text of each file, in the order of `CgroupFileKind`.
    text_buffers: [CgroupFileKind.count][unit_text_size_max]u8,
};

/// This counts what happened in the run, to show that each case was reached.
pub const Coverage = struct {
    /// This counts the `/proc/stat` readings with a value.
    proc_stat_value_count: u64 = 0,
    /// This counts the ticks without a `/proc/stat` read queued and done in that tick.
    proc_stat_late_count: u64 = 0,
    proc_stat_cut_count: u64 = 0,
    proc_stat_gone_count: u64 = 0,
    proc_stat_back_count: u64 = 0,
    /// This counts the unit readings with CPU time.
    unit_value_count: u64 = 0,
    /// This counts the readings that must exist, as the unit has no free deadlines left.
    unit_liveness_check_count: u64 = 0,
    unit_start_count: u64 = 0,
    unit_stop_count: u64 = 0,
    unit_restart_count: u64 = 0,
    /// This counts the starts where a file stays missing.
    unit_missing_file_count: u64 = 0,
    /// This counts the missing files that appear after the start.
    unit_missing_file_appear_count: u64 = 0,
    /// This counts the starts of a folder that is not a unit.
    foreign_start_count: u64 = 0,
    /// This counts the ticks that end with a closed inotify instance.
    inotify_closed_tick_count: u64 = 0,
};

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
/// A stopped unit has no folder.
/// A started unit has a new one.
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
    files: [row_count]FakeFile,
    units: std.EnumArray(Unit, FakeUnit),
    coverage: Coverage,
    harness: SamplerHarness,
    /// This is the version of the file that the sampler opened.
    replace_count_opened: u32,

    /// This fills the run in place, as its file, fake kernel and sampler point into it.
    pub fn init(simulator: *Simulator, seed: u64) void {
        simulator.generator = .init(seed);
        const random = simulator.generator.random();
        simulator.cpu_count = random.intRangeAtMost(u32, 1, cpu.cpu_count_max);
        for (&simulator.cpu_fields) |*fields| {
            // This leaves room to grow, so no sum overflows.
            for (fields) |*field| field.* = random.uintLessThan(u64, 1 << 40);
        }
        simulator.cut_chance = drawFaultChance(random);
        // A gone file gives the sampler no more values.
        // So the file goes rarely.
        simulator.gone_chance = .{ .numerator = random.uintAtMost(u32, 1), .denominator = 512 };
        for (&simulator.files, row_paths) |*file, path| {
            file.* = .{ .path = path, .contents = null };
        }
        simulator.files[0].contents = simulator.writeProcStat();
        simulator.files[cgroup_system_slice_row].contents = "";
        simulator.files[foreign_row].contents = "";
        simulator.units = .initUndefined();
        simulator.coverage = .{};
        for (std.enums.values(Unit)) |unit| {
            if (random.boolean()) simulator.startUnit(unit, false);
        }
        simulator.harness.init(&simulator.files, .{ .io = drawFaultOptions(random) });
        // The late check in `step` takes slot 0 as the slot of `/proc/stat`.
        const sampler = &simulator.harness.sampler;
        assert(sampler.getFile(.proc_stat) == &sampler.files[0]);
        simulator.replace_count_opened = simulator.files[0].replace_count;
    }

    /// This takes every pending read, then closes the files.
    pub fn deinit(simulator: *Simulator) void {
        simulator.harness.deinit();
    }

    /// This runs one tick and checks the sample against the machine.
    pub fn step(simulator: *Simulator) !void {
        const io = &simulator.harness.io;
        simulator.change();
        simulator.changeUnits();
        // The fake kernel's flag shows whether the read of `/proc/stat` is pending.
        // The check does not trust the sampler's own state.
        // With no read pending, the sampler must queue one.
        const slots_pending_before = io.slots_pending.get(.file_read);
        const can_queue = !slots_pending_before[0];
        const sample = simulator.harness.sample();
        const is_done = !io.slots_pending.getPtrConst(.file_read)[0];
        if (!can_queue or !is_done) simulator.coverage.proc_stat_late_count += 1;

        // The file changes only before the deadline work.
        // So a value must show this tick's file.
        const file = simulator.files[0];
        const is_same_file = file.replace_count == simulator.replace_count_opened;
        const contents = if (can_queue and is_done and is_same_file) file.contents else null;
        const expected = if (contents) |text| simulator.calculateExpectedProcStat(text) else null;
        try std.testing.expectEqual(expected, sample.proc_stat);
        if (sample.proc_stat != null) simulator.coverage.proc_stat_value_count += 1;
        try simulator.expectUnits(sample, &slots_pending_before);

        io.submitAndWait(constants.tick_ms);
        simulator.harness.drain();
        if (io.inotify == null) simulator.coverage.inotify_closed_tick_count += 1;
    }

    /// This checks each unit's reading against the machine.
    /// Only a read queued and finished at this deadline can give a value.
    fn expectUnits(
        simulator: *Simulator,
        sample: Sample,
        slots_pending_before: *const [constants.submission_entry_count]bool,
    ) !void {
        const slots_pending = simulator.harness.io.slots_pending.getPtrConst(.file_read);
        for (std.enums.values(Unit)) |unit| {
            const rows = simulator.files[calculateRowFirstForUnit(unit)..][0..unit_row_count];
            const reading = sample.services.get(unit);
            if (rows[0].contents == null) {
                if (reading) |unit_reading| {
                    try std.testing.expect(simulator.isUnitReadPending(unit));
                    try std.testing.expectEqual(null, unit_reading.usage_usec);
                    try std.testing.expectEqual(null, unit_reading.memory_stat);
                    try std.testing.expectEqual(null, unit_reading.thread_count);
                }
                continue;
            }
            const fake_unit = simulator.units.getPtrConst(unit);
            if (fake_unit.free_deadline_count_remaining == 0) {
                try std.testing.expect(reading != null);
                simulator.coverage.unit_liveness_check_count += 1;
            }
            const unit_reading = reading orelse continue;
            const slot_first = Sampler.calculateSlotFirstForUnit(unit);
            inline for (.{ "usage_usec", "memory_stat", "thread_count" }, 0..) |field, index| {
                const slot = slot_first + index;
                const is_current = !slots_pending_before[slot] and !slots_pending[slot];
                const expected = if (is_current and rows[1 + index].contents != null)
                    @field(fake_unit, field)
                else
                    null;
                try std.testing.expectEqual(expected, @field(unit_reading, field));
            }
            if (unit_reading.usage_usec != null) simulator.coverage.unit_value_count += 1;
        }
    }

    /// This is true while a read of any file of the unit is pending in the fake kernel.
    fn isUnitReadPending(simulator: *const Simulator, unit: Unit) bool {
        const slot_first = Sampler.calculateSlotFirstForUnit(unit);
        const slots_pending = simulator.harness.io.slots_pending.getPtrConst(.file_read);
        const slots_pending_for_unit = slots_pending[slot_first..][0..CgroupFileKind.count];
        return !std.mem.allEqual(bool, slots_pending_for_unit, false);
    }

    /// This counts a free deadline down for a unit that the sampler must read.
    fn countFreeDeadline(simulator: *Simulator, unit: Unit) void {
        assert(simulator.units.getPtrConst(unit).missing_tick_count_remaining == 0);
        if (simulator.harness.io.inotify) |*inotify| {
            if (inotify.event_count > 0) return;
        }
        if (simulator.isUnitReadPending(unit)) return;
        if (simulator.units.getPtr(unit).free_deadline_count_remaining) |*count| count.* -|= 1;
    }

    /// This moves the units one tick ahead.
    /// A running unit grows, stops or restarts.
    /// A stopped unit starts, alone or with every other stopped unit in a burst.
    fn changeUnits(simulator: *Simulator) void {
        const random = simulator.generator.random();
        const is_burst = draw(random, unit_burst_chance);
        for (std.enums.values(Unit)) |unit| {
            const rows = simulator.files[calculateRowFirstForUnit(unit)..][0..unit_row_count];
            if (rows[0].contents == null) {
                if (!is_burst and !draw(random, unit_start_chance)) continue;
                simulator.startUnit(unit, simulator.harness.io.inotify != null);
                simulator.coverage.unit_start_count += 1;
            } else if (draw(random, unit_stop_chance)) {
                for (rows) |*row| row.contents = null;
                simulator.coverage.unit_stop_count += 1;
            } else if (draw(random, unit_restart_chance)) {
                simulator.startUnit(unit, simulator.harness.io.inotify != null);
                simulator.coverage.unit_restart_count += 1;
            } else {
                const fake_unit = simulator.units.getPtr(unit);
                fake_unit.usage_usec += simulator.generator.next() % 1000;
                fake_unit.memory_stat.anon += simulator.generator.next() % 4096;
                if (fake_unit.missing_tick_count_remaining > 0) {
                    fake_unit.missing_tick_count_remaining -= 1;
                } else {
                    simulator.countFreeDeadline(unit);
                }
                simulator.writeUnit(unit);
            }
        }
        if (!draw(random, foreign_start_chance)) return;
        // A folder made again gives an event, as a start does.
        simulator.files[foreign_row].replace_count += 1;
        simulator.coverage.foreign_start_count += 1;
    }

    /// This makes the unit's folder and files new, as when systemd starts the unit.
    /// A new cgroup's CPU time starts at 0 (`cgroup_create` in `kernel/cgroup/cgroup.c`).
    /// One file can stay missing for a while, as when a controller is turned on after the folder.
    fn startUnit(simulator: *Simulator, unit: Unit, is_watched: bool) void {
        const random = simulator.generator.random();
        const fake_unit = simulator.units.getPtr(unit);
        fake_unit.usage_usec = 0;
        fake_unit.thread_count = random.intRangeAtMost(u32, 1, 64);
        fake_unit.missing_tick_count_remaining = 0;
        fake_unit.free_deadline_count_remaining = free_deadline_count_max;
        inline for (comptime std.meta.fieldNames(service.MemoryStat)) |key| {
            @field(fake_unit.memory_stat, key) = random.uintLessThan(u64, 1 << 40);
        }
        const rows = simulator.files[calculateRowFirstForUnit(unit)..][0..unit_row_count];
        for (rows) |*row| {
            row.contents = "";
            row.replace_count += 1;
        }
        simulator.writeUnit(unit);
        if (!draw(random, unit_missing_file_chance)) return;
        rows[1 + random.uintLessThan(usize, CgroupFileKind.count)].contents = null;
        const missing_tick_count = random.intRangeAtMost(u32, 1, missing_tick_count_max);
        fake_unit.missing_tick_count_remaining = missing_tick_count;
        // A watched start gets its tries at the deadlines after the event.
        // An unwatched start gets them from a scan at this deadline, one tick sooner.
        const missing_tick_count_tried_max: u32 = if (is_watched)
            cgroup_open_try_count_max
        else
            cgroup_open_try_count_max - 1;
        if (missing_tick_count > missing_tick_count_tried_max) {
            fake_unit.free_deadline_count_remaining = null;
        }
        simulator.coverage.unit_missing_file_count += 1;
    }

    /// This writes the text of each file of the unit.
    /// A missing file stays missing until its ticks are over, then it appears as a new file.
    fn writeUnit(simulator: *Simulator, unit: Unit) void {
        const row_first = calculateRowFirstForUnit(unit);
        assert(simulator.files[row_first].contents != null);
        const fake_unit = simulator.units.getPtr(unit);
        const files = simulator.files[row_first + 1 ..][0..CgroupFileKind.count];
        const buffers = &fake_unit.text_buffers;
        // Each text fits its buffer, as the comptime check of `unit_text_size_max` shows.
        const cpu_stat = std.fmt.bufPrint(
            &buffers[0],
            "usage_usec {d}\nuser_usec 0\n",
            .{fake_unit.usage_usec},
        ) catch unreachable;
        var writer: std.Io.Writer = .fixed(&buffers[1]);
        inline for (comptime std.meta.fieldNames(service.MemoryStat)) |key| {
            const value = @field(fake_unit.memory_stat, key);
            writer.print("{s} {d}\n", .{ key, value }) catch unreachable;
        }
        const pids_current = std.fmt.bufPrint(
            &buffers[2],
            "{d}\n",
            .{fake_unit.thread_count},
        ) catch unreachable;
        const texts = [_][]const u8{ cpu_stat, writer.buffered(), pids_current };
        for (files, texts) |*file, text| {
            if (file.contents == null) {
                if (fake_unit.missing_tick_count_remaining > 0) continue;
                file.replace_count += 1;
                simulator.coverage.unit_missing_file_appear_count += 1;
            }
            file.contents = text;
        }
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
        if (file.contents == null) {
            if (!draw(random, back_chance)) return;
            file.replace_count += 1;
            file.contents = text;
            simulator.coverage.proc_stat_back_count += 1;
        } else if (draw(random, simulator.gone_chance)) {
            file.contents = null;
            simulator.coverage.proc_stat_gone_count += 1;
        } else if (draw(random, simulator.cut_chance)) {
            file.contents = text[0..random.uintLessThan(usize, text.len)];
            simulator.coverage.proc_stat_cut_count += 1;
        } else {
            file.contents = text;
        }
    }

    /// This returns what `cpu.parseProcStat` must give for the file's text.
    /// For a whole text it adds up the machine's own counts.
    /// This way the check does not trust the parser.
    /// A cut text needs the parser, as its value depends on where the cut falls.
    pub fn calculateExpectedProcStat(simulator: *const Simulator, text: []const u8) ?cpu.ProcStat {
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
fn drawFaultOptions(random: std.Random) io_simulated.Options {
    return .{
        .seed = random.int(u64),
        .read_slow = drawFaultChance(random),
        .submit_partial = drawFaultChance(random),
        .wait_early = drawFaultChance(random),
        .wait_late = drawFaultChance(random),
        .clock_jump = drawFaultChance(random),
        .completion_shuffle = drawFaultChance(random),
    };
}

/// This draws a chance from never to 1 in 4.
fn drawFaultChance(random: std.Random) Chance {
    return .{ .numerator = random.uintAtMost(u32, 4), .denominator = 16 };
}

/// This runs the sampler on the fake kernel, both kept at one address.
pub const SamplerHarness = struct {
    io: IO,
    sampler: Sampler,

    pub fn init(harness: *SamplerHarness, files: []const FakeFile, options: struct {
        io: io_simulated.Options = .{ .seed = 1 },
        cpuid_leaves: []const FakeCpuidLeaf = &.{},
    }) void {
        harness.io = IO.init(files, options.io);
        harness.io.cpuid_leaves = options.cpuid_leaves;
        harness.sampler.init(&harness.io);
    }

    /// This takes every pending read, then closes the files.
    pub fn deinit(harness: *SamplerHarness) void {
        harness.finish();
        harness.sampler.deinit(&harness.io);
        harness.io.deinit();
    }

    /// This runs the work of one deadline: queue, submit, take every completion, sample.
    pub fn sample(harness: *SamplerHarness) Sample {
        harness.sampler.queue(&harness.io);
        harness.io.submit();
        harness.drain();
        return harness.sampler.sample(harness.io.readClockMs());
    }

    /// This takes every ready completion.
    pub fn drain(harness: *SamplerHarness) void {
        var completion_count: u32 = 0;
        while (harness.io.take()) |completion| : (completion_count += 1) {
            // Each file and the inotify instance have at most one read pending.
            assert(completion_count <= harness.sampler.files.len);
            harness.sampler.complete(&harness.io, completion);
        }
    }

    /// This turns off the faults that delay a read, then takes every pending read.
    /// Only the read of the inotify instance can stay pending, as it waits for an event.
    /// Then `Sampler.deinit` can close the files.
    pub fn finish(harness: *SamplerHarness) void {
        const io = &harness.io;
        io.options.read_slow = .never;
        io.options.submit_partial = .never;
        io.options.wait_early = .never;
        // A slow read is done at most 2 ticks after the kernel takes it.
        // Each wait takes a completion or a tick.
        // So `files.len + 2` waits are enough.
        for (0..harness.sampler.files.len + 2) |_| {
            io.submitAndWait(constants.tick_ms);
            harness.drain();
            if (std.mem.allEqual(bool, io.slots_pending.getPtrConst(.file_read), false)) return;
        }
        unreachable;
    }
};

pub const Command = union(enum) {
    run: Run,
    invalid: Invalid,

    const Run = struct {
        /// This is a `u32` like the files' replace counts, which grow by at most one per tick.
        tick_count: u32,
        /// This is `null` when the run draws its own seed.
        seed: ?u64,
    };

    /// This holds the whole argument, like `--ticks=0`, for the error message.
    const Invalid = struct { reason: Reason, argument: []const u8 };

    const Reason = enum { unexpected_argument, duplicate_argument, bad_tick_count, bad_seed };

    /// This returns the run, or `invalid` with the first bad argument.
    pub fn fromArguments(arguments: []const [*:0]const u8) Command {
        var tick_count: ?u32 = null;
        var seed: ?u64 = null;
        for (arguments) |argument_pointer| {
            const argument = std.mem.span(argument_pointer);
            const flag, const value = std.mem.cutScalar(u8, argument, '=') orelse .{ argument, "" };
            if (std.mem.eql(u8, flag, "--ticks")) {
                if (tick_count != null) return .fromInvalid(.duplicate_argument, argument);
                tick_count = parseTickCount(value) orelse
                    return .fromInvalid(.bad_tick_count, argument);
            } else if (std.mem.eql(u8, flag, "--seed")) {
                if (seed != null) return .fromInvalid(.duplicate_argument, argument);
                seed = stdx.parseDecimal(value) orelse return .fromInvalid(.bad_seed, argument);
            } else {
                return .fromInvalid(.unexpected_argument, argument);
            }
        }
        return .{ .run = .{
            .tick_count = tick_count orelse tick_count_default,
            .seed = seed,
        } };
    }

    fn fromInvalid(reason: Reason, argument: []const u8) Command {
        return .{ .invalid = .{ .reason = reason, .argument = argument } };
    }
};

fn parseTickCount(text: []const u8) ?u32 {
    const decimal = stdx.parseDecimal(text) orelse return null;
    const tick_count = std.math.cast(u32, decimal) orelse return null;
    return if (tick_count == 0) null else tick_count;
}

fn printInvalid(invalid: Command.Invalid) void {
    const argument = invalid.argument;
    const flag, const value = std.mem.cutScalar(u8, argument, '=') orelse .{ argument, "" };
    switch (invalid.reason) {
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
    const run = switch (Command.fromArguments(vector[@min(1, vector.len)..])) {
        .run => |value| value,
        .invalid => |invalid| {
            printInvalid(invalid);
            std.process.exit(1);
        },
    };
    const seed = run.seed orelse seed: {
        var seed_random: u64 = undefined;
        std.Io.Threaded.global_single_threaded.io().random(std.mem.asBytes(&seed_random));
        break :seed seed_random;
    };
    std.debug.print("seed={d}\n", .{seed});

    const replay: Replay = .{ .tick_count = run.tick_count, .seed = seed };
    replay_running = replay;
    var simulator: Simulator = undefined;
    simulator.init(seed);
    errdefer printReplay(replay);
    for (0..run.tick_count) |_| try simulator.step();
    simulator.deinit();
    std.debug.print("ticks={d}\n", .{run.tick_count});
    inline for (comptime std.meta.fieldNames(Coverage)) |name| {
        std.debug.print("{s}={d}\n", .{ name, @field(simulator.coverage, name) });
    }
}
