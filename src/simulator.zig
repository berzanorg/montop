//! This runs the monitor against a fake machine and node from a seed, with no real time.
//! The machine has `/proc/stat`, `/proc/net/route`, `/proc/net/dev`, `/proc/net/snmp` and the
//! Monad units, which start, stop and restart.
//! The node's server changes now and then.
//! The node's uptime stands still, so a gap in its responses looks like a restart.
//! After each tick, the sample must match the machine.
//! Odd seeds run the screen, whose frames must draw exactly the cells marked sent.
//! Run it with `zig build simulator -- --ticks=N --seed=N`.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const io_simulated = @import("io_simulated.zig");
const json = @import("json.zig");
const metrics = @import("metrics.zig");
const network = @import("network.zig");
const service = @import("service.zig");
const stdx = @import("stdx.zig");
const cgroup_cpuset_cpus_size_max = @import("sampler.zig").cgroup_cpuset_cpus_size_max;
const cgroup_open_try_count_max = @import("sampler.zig").cgroup_open_try_count_max;
const cgroup_system_slice_path = @import("sampler.zig").cgroup_system_slice_path;
const frame_size_max = @import("screen.zig").frame_size_max;
const proc_stat_line_size_max = @import("sampler.zig").proc_stat_line_size_max;
const proc_stat_size_max = @import("sampler.zig").proc_stat_size_max;
const CgroupFileKind = @import("sampler.zig").CgroupFileKind;
const Chance = io_simulated.Chance;
const Dimensions = @import("io.zig").Dimensions;
const Exit = @import("monitor.zig").Exit;
const FakeFile = io_simulated.FakeFile;
const FakeServer = io_simulated.FakeServer;
const FakeTerminal = io_simulated.FakeTerminal;
const InitError = @import("terminal.zig").InitError;
const IO = io_simulated.IO;
const Mode = @import("monitor.zig").Mode;
const Monitor = @import("monitor.zig").MonitorType(IO);
const Report = @import("report.zig").Report;
const Sample = @import("history.zig").Sample;
const Sampler = @import("sampler.zig").SamplerType(IO);
const TerminalModel = @import("screen.zig").TerminalModel;
const Unit = service.Unit;

/// This is the number of fields in a `cpu` line (`man 5 proc`).
const field_count = 10;

/// This ends the text, as the parser needs the `intr` line after the `cpuN` lines.
const intr_line = "intr 0\n";

const proc_stat_back_chance: Chance = .{ .numerator = 1, .denominator = 8 };

/// Fewer stops than starts keep most units running.
/// Yet enough stay down for a burst to overflow the inotify queue.
const unit_start_chance: Chance = .{ .numerator = 1, .denominator = 16 };
const unit_stop_chance: Chance = .{ .numerator = 1, .denominator = 32 };
const unit_restart_chance: Chance = .{ .numerator = 1, .denominator = 64 };
const unit_burst_chance: Chance = .{ .numerator = 1, .denominator = 64 };
const unit_missing_file_chance: Chance = .{ .numerator = 1, .denominator = 8 };
const unit_cpuset_missing_chance: Chance = .{ .numerator = 1, .denominator = 4 };
const foreign_start_chance: Chance = .{ .numerator = 1, .denominator = 16 };
const server_change_chance: Chance = .{ .numerator = 1, .denominator = 16 };
const terminal_redraw_chance: Chance = .{ .numerator = 1, .denominator = 16 };
const terminal_exit_chance: Chance = .{ .numerator = 1, .denominator = 128 };

/// This is the most ticks after a start at which a missing file appears.
/// Twice the tries lets some files come after the last try.
const missing_tick_count_max = 2 * cgroup_open_try_count_max;

/// This is the most free deadlines of an unchanged unit before the sampler must read it.
/// A deadline is free when no read of the unit is pending and the fake kernel holds no event.
/// At the first free deadline, the old files fail to read or the unit opens.
/// At the second, the files open, as every old file is closed.
/// Open files give a reading even while their new reads are pending.
/// The third is a spare.
const free_deadline_count_max = 3;

pub const proc_stat_slot = 0;
const proc_stat_row = 0;
const route_row = proc_stat_row + 1;
const net_dev_row = route_row + 1;
const snmp_row = net_dev_row + 1;
const cgroup_system_slice_row = snmp_row + 1;
const unit_row_first = cgroup_system_slice_row + 1;
const unit_row_count = 1 + CgroupFileKind.count;
/// This is the row of a folder made in `system.slice` that is not a unit.
const foreign_row = unit_row_first + service.service_count * unit_row_count;
const row_count = foreign_row + 1;

const row_paths: [row_count][:0]const u8 = paths: {
    var paths: [row_count][:0]const u8 = undefined;
    paths[proc_stat_row] = "/proc/stat";
    paths[route_row] = "/proc/net/route";
    paths[net_dev_row] = "/proc/net/dev";
    paths[snmp_row] = "/proc/net/snmp";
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

fn calculateRowFirstForUnit(unit: Unit) usize {
    return unit_row_first + @as(usize, @backingInt(unit)) * unit_row_count;
}

const unit_text_size_max = cgroup_cpuset_cpus_size_max;

const route_text = network.buildRouteText(&.{
    "enp4s0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
});

const net_dev_text = "Inter-|   Receive  |  Transmit\n face |bytes    packets errs\n" ++
    "    lo:     100       2    0    0    0     0          0         0 " ++
    "     100       2    0    0    0     0       0          0\n" ++
    "enp4s0: 1809333898628 2157729945    3    4    0     0          0" ++
    "         5 1646441478023 1974264683    6    7    0     0       0          0\n";

const snmp_text = network.buildSnmpText("3108930759 1 8 267 0 0 0 0 0");

/// Every response needs the uptime.
pub const metrics_body =
    \\monad_total_uptime_us 412328239137
    \\monad_execution_ledger_block_num 126006777
    \\monad_state_consensus_events_enter_new_round_qc 1362166
    \\monad_state_consensus_events_enter_new_round_tc 1768
    \\monad_state_consensus_events_created_vote 1358949
    \\monad_dataplane_udp_total_send_errors 2
    \\monad_dataplane_udp_total_egress_messages_dropped 5
    \\
;

pub const metrics_response_text = metrics.buildResponseText(metrics_body);

const packet_count_lost_dataplane = 2 + 5;
const packet_count_lost = 3 + 4 + 6 + 7 + 8 + packet_count_lost_dataplane;
/// Monad does not count the node's first round (`calculateVoteCountMissed` in `metrics.zig`).
const vote_count_missed_window = 1362166 + 1768 + 1 - 1358949;

pub const response_text_not_found = "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n";

const servers = [_]FakeServer{
    .{ .response = metrics_response_text },
    .{ .response = metrics_response_text, .piece_size_max = 7 },
    .{ .connect = .refuse },
    .{ .connect = .hang },
    .{ .response = "" },
    .{ .response = metrics_response_text, .end = .{ .size = 10, .reset = true } },
    .{ .response = response_text_not_found },
};

comptime {
    var size: usize = 0;
    for (std.meta.fieldNames(service.MemoryStat)) |key| {
        size += key.len + " ".len + 20 + "\n".len;
    }
    assert(size <= unit_text_size_max);
    // The files are in the order that `expectUnits` and `writeUnit` take them.
    assert(std.mem.eql(
        CgroupFileKind,
        std.enums.values(CgroupFileKind),
        &.{ .cpu_stat, .memory_stat, .pids_current, .cpuset_cpus },
    ));
}

const FakeUnit = struct {
    usage_usec: u64,
    memory_stat: service.MemoryStat,
    thread_count: u32,
    /// A missing file has a `null` mask and an empty list has a zero mask.
    cpu_mask: ?u128,
    /// This is 0 when no file is missing.
    missing_tick_count_remaining: u32,
    /// This is `null` when the sampler may never open the unit.
    free_deadline_count_remaining: ?u32,
    text_buffers: [CgroupFileKind.count][unit_text_size_max]u8,
};

const NodeExpected = struct {
    response_time_ms_previous: ?u64,
    response_count_consecutive: u32,
    vote_count_missed: ?u64,
    vote_count_missed_increase: u64,
    packet_count_lost_increase: u64,
};

/// This counts what happened in the run, to show that each case was reached.
pub const Coverage = struct {
    proc_stat_value_count: u64 = 0,
    /// This counts the ticks without a `/proc/stat` read queued and done in that tick.
    proc_stat_late_count: u64 = 0,
    proc_stat_cut_count: u64 = 0,
    proc_stat_gone_count: u64 = 0,
    proc_stat_back_count: u64 = 0,
    /// This counts the unit readings with CPU time.
    unit_value_count: u64 = 0,
    unit_pin_value_count: u64 = 0,
    /// This counts the readings that must exist, as the unit has no free deadlines left.
    unit_liveness_check_count: u64 = 0,
    unit_start_count: u64 = 0,
    unit_stop_count: u64 = 0,
    unit_restart_count: u64 = 0,
    unit_missing_file_start_count: u64 = 0,
    unit_missing_file_appear_count: u64 = 0,
    unit_unpinned_start_count: u64 = 0,
    unit_cpuset_missing_start_count: u64 = 0,
    foreign_start_count: u64 = 0,
    inotify_closed_tick_count: u64 = 0,
    deadline_missed_count: u64 = 0,
    response_count: u64 = 0,
    response_missing_count: u64 = 0,
    response_window_full_count: u64 = 0,
    node_restart_count: u64 = 0,
    vote_count_missed_rise_count: u64 = 0,
    packet_count_lost_value_count: u64 = 0,
    line_written_count: u64 = 0,
    frame_written_count: u64 = 0,
    /// A step that ends with a frame still writing makes the next tick skip its frame.
    frame_skipped_count: u64 = 0,
    redraw_count: u64 = 0,
    quit_count: u64 = 0,
    not_foreground_count: u64 = 0,
    terminal_lost_count: u64 = 0,
};

const tick_count_default = std.time.ms_per_day / constants.tick_ms;

comptime {
    // This makes `cpu127` the longest CPU name.
    assert(cpu.cpu_count_max == 128);
    // The longest line is a `cpu127` line, as the `cpu` line has a shorter name.
    assert(proc_stat_line_size_max == "cpu127".len + field_count * (" ".len + 20) + "\n".len);
    // So every write fits the buffer.
    assert((cpu.cpu_count_max + 1) * proc_stat_line_size_max + intr_line.len <= proc_stat_size_max);
}

/// This is one run from a seed, with a fake machine, the fake kernel and the sampler.
pub const Simulator = struct {
    generator: std.Random.DefaultPrng,
    cpu_count: u32,
    /// These are each CPU's fields in `USER_HZ` ticks.
    cpu_fields: [cpu.cpu_count_max][field_count]u64,
    cut_chance: Chance,
    gone_chance: Chance,
    text_buffer: [proc_stat_size_max]u8,
    text_size_uncut: usize,
    files: [row_count]FakeFile,
    units: std.EnumArray(Unit, FakeUnit),
    node_expected: NodeExpected,
    coverage: Coverage,
    harness: MonitorHarness,
    /// This is the version of the file that the sampler opened.
    replace_count_opened: u32,
    model: TerminalModel,
    exit_expected: ?Exit,

    /// This fills the run in place, as the fake kernel and the sampler point into it.
    pub fn init(simulator: *Simulator, seed: u64) void {
        simulator.generator = .init(seed);
        const random = simulator.generator.random();
        simulator.cpu_count = random.intRangeAtMost(u32, 1, cpu.cpu_count_max);
        for (&simulator.cpu_fields) |*fields| {
            // This leaves room to grow, so no sum overflows.
            for (fields) |*field| field.* = random.uintLessThan(u64, 1 << 40);
        }
        simulator.cut_chance = drawFaultChance(random);
        // The file goes rarely, as the sampler gets no more values once it is gone.
        simulator.gone_chance = .{ .numerator = random.uintAtMost(u32, 1), .denominator = 512 };
        for (&simulator.files, row_paths) |*file, path| {
            file.* = .{ .path = path, .contents = null };
        }
        simulator.files[proc_stat_row].contents = simulator.writeProcStat();
        simulator.files[route_row].contents = route_text;
        simulator.files[net_dev_row].contents = net_dev_text;
        simulator.files[snmp_row].contents = snmp_text;
        simulator.files[cgroup_system_slice_row].contents = "";
        simulator.files[foreign_row].contents = "";
        simulator.units = .initUndefined();
        simulator.coverage = .{};
        for (std.enums.values(Unit)) |unit| {
            if (random.boolean()) simulator.startUnit(unit, false);
        }
        simulator.startHarness(if (seed % 2 == 1) .screen else .json);
    }

    pub fn deinit(simulator: *Simulator) void {
        simulator.harness.deinit();
    }

    fn startHarness(simulator: *Simulator, mode: Mode) void {
        const random = simulator.generator.random();
        simulator.node_expected = .{
            .response_time_ms_previous = null,
            .response_count_consecutive = 0,
            .vote_count_missed = null,
            .vote_count_missed_increase = 0,
            .packet_count_lost_increase = 0,
        };
        var options = drawFaultOptions(random);
        switch (mode) {
            .json => simulator.harness.init(&simulator.files, options),
            .screen => {
                options.terminal_write_slow = drawFaultChance(random);
                options.terminal_again = drawFaultChance(random);
                const write_short = options.write_short;
                // A short enter write would fail the start, so short writes begin after it.
                options.write_short = .never;
                const terminal: FakeTerminal = .{
                    .dimensions = drawDimensions(random),
                    .is_foreground = true,
                    .is_hung_up = false,
                };
                // A foreground terminal that is not hung up always starts.
                simulator.harness.initScreen(&simulator.files, terminal, options) catch unreachable;
                simulator.harness.monitor.io.options.write_short = write_short;
                // The enter bytes are not a frame, so the model never sees them.
                simulator.harness.terminal_output.end = 0;
                simulator.model.init();
                simulator.exit_expected = null;
            },
        }
        simulator.replace_count_opened = simulator.files[proc_stat_row].replace_count;
    }

    /// This runs one tick and its wait, then checks the tick against the machine and the node.
    pub fn step(simulator: *Simulator) !void {
        const monitor = &simulator.harness.monitor;
        const io = &monitor.io;
        if (monitor.mode == .screen) simulator.changeTerminal();
        simulator.changeProcStat();
        simulator.changeUnits();
        const random = simulator.generator.random();
        if (draw(random, server_change_chance)) {
            io.server = servers[random.uintLessThan(usize, servers.len)];
        }
        // This reads the fake kernel's pending flags, as the check does not trust the sampler.
        const slots_pending_before = io.slots_pending.get(.file_read);
        const must_queue = !slots_pending_before[proc_stat_slot];
        const exit = monitor.tick();
        const is_done = !io.slots_pending.getPtrConst(.file_read)[proc_stat_slot];
        if (!must_queue or !is_done) simulator.coverage.proc_stat_late_count += 1;

        // A value must show this tick's file, as the file changes only before the deadline work.
        const sample = &monitor.history.sample_newest.?;
        const file = simulator.files[proc_stat_row];
        const is_same_file = file.replace_count == simulator.replace_count_opened;
        const contents = if (must_queue and is_done and is_same_file) file.contents else null;
        const expected = if (contents) |text| simulator.calculateExpectedProcStat(text) else null;
        try std.testing.expectEqual(expected, sample.proc_stat);
        if (sample.proc_stat != null) simulator.coverage.proc_stat_value_count += 1;
        try simulator.expectUnits(sample, &slots_pending_before);
        try simulator.expectResponse(sample);
        if (exit) |value| try simulator.expectExit(value);

        try simulator.wait();
        if (monitor.mode == .screen) try simulator.expectScreen();
        if (io.inotify == null) simulator.coverage.inotify_closed_tick_count += 1;
    }

    /// A response holds the server's uptime, even when it came in pieces.
    fn expectResponse(simulator: *Simulator, sample: *const Sample) !void {
        const history = &simulator.harness.monitor.history;
        const report: Report = .fromHistory(history);
        const response = if (history.response_newest) |*response| response else {
            try std.testing.expectEqual(null, report.chain);
            try std.testing.expectEqual(null, report.node);
            try std.testing.expectEqual(null, report.network.peer_count_known);
            try std.testing.expectEqual(null, report.network.packet_count_lost);
            simulator.node_expected.response_count_consecutive = 0;
            simulator.coverage.response_missing_count += 1;
            return;
        };
        try std.testing.expectEqual(412328239137, response.metrics.get(.monad_total_uptime_us));
        simulator.coverage.response_count += 1;
        simulator.changeNodeExpected(sample.time_ms);
        const node_expected = &simulator.node_expected;
        const node = report.node.?;
        try std.testing.expectEqual(node_expected.vote_count_missed, node.vote_count_missed);
        const vote_count_missed_increase: ?u64 = if (node_expected.vote_count_missed == null)
            null
        else
            node_expected.vote_count_missed_increase;
        try std.testing.expectEqual(vote_count_missed_increase, node.vote_count_missed_increase);
        if (sample.link_stats == null or sample.udp_in_error_count == null) {
            try std.testing.expectEqual(null, report.network.packet_count_lost);
            return;
        }
        try std.testing.expectEqual(packet_count_lost, report.network.packet_count_lost);
        try std.testing.expectEqual(
            node_expected.packet_count_lost_increase,
            report.network.packet_count_lost_increase,
        );
        simulator.coverage.packet_count_lost_value_count += 1;
    }

    fn changeNodeExpected(simulator: *Simulator, time_ms: u64) void {
        const node_expected = &simulator.node_expected;
        if (node_expected.response_time_ms_previous) |time_ms_previous| {
            if (time_ms - time_ms_previous > constants.uptime_lag_ms_max) {
                node_expected.response_count_consecutive = 0;
                node_expected.vote_count_missed = 0;
                // Every counter of the new node starts at 0, so its whole value is growth.
                node_expected.packet_count_lost_increase += packet_count_lost_dataplane;
                simulator.coverage.node_restart_count += 1;
            }
        }
        node_expected.response_time_ms_previous = time_ms;
        node_expected.response_count_consecutive += 1;
        if (node_expected.response_count_consecutive < constants.sample_count_max) return;
        const vote_count_missed_previous =
            node_expected.vote_count_missed orelse vote_count_missed_window;
        if (vote_count_missed_previous < vote_count_missed_window) {
            simulator.coverage.vote_count_missed_rise_count += 1;
        }
        node_expected.vote_count_missed_increase +=
            vote_count_missed_window - vote_count_missed_previous;
        node_expected.vote_count_missed = vote_count_missed_window;
        simulator.coverage.response_window_full_count += 1;
    }

    /// The written bytes are the whole line, even after short writes.
    fn expectLine(simulator: *Simulator, exit: Exit) !void {
        try std.testing.expectEqual(.line_written, exit);
        const written = simulator.harness.stdout.buffered();
        const line = simulator.harness.monitor.line_buffer[0..written.len];
        try std.testing.expect(std.mem.endsWith(u8, written, "\n"));
        try std.testing.expectEqualStrings(line, written);
        simulator.coverage.line_written_count += 1;
    }

    fn expectExit(simulator: *Simulator, exit: Exit) !void {
        switch (simulator.harness.monitor.mode) {
            .json => try simulator.expectLine(exit),
            .screen => try simulator.expectTerminalExit(exit),
        }
    }

    fn expectTerminalExit(simulator: *Simulator, exit: Exit) !void {
        const monitor = &simulator.harness.monitor;
        try std.testing.expectEqual(simulator.exit_expected, exit);
        simulator.exit_expected = null;
        try std.testing.expect(monitor.terminal.state == .normal);
        switch (exit) {
            // The exit equals the expected one, which only `sendTerminalExit` sets.
            .line_written, .write_failed => unreachable,
            .quit => simulator.coverage.quit_count += 1,
            .not_foreground => simulator.coverage.not_foreground_count += 1,
            .terminal_lost => {
                simulator.coverage.terminal_lost_count += 1;
                return;
            },
        }
        const terminal_start: FakeTerminal = .{};
        try std.testing.expectEqual(terminal_start.termios, monitor.io.terminal.?.termios);
    }

    /// This restarts the screen after an exit, or else sometimes sends a redraw or an exit.
    fn changeTerminal(simulator: *Simulator) void {
        if (simulator.harness.monitor.terminal.state == .normal) {
            simulator.harness.deinit();
            simulator.startHarness(.screen);
            return;
        }
        const random = simulator.generator.random();
        const io = &simulator.harness.monitor.io;
        if (draw(random, terminal_exit_chance)) {
            simulator.exit_expected = sendTerminalExit(random, io);
            return;
        }
        if (!draw(random, terminal_redraw_chance)) return;
        simulator.coverage.redraw_count += 1;
        switch (random.enumValue(enum { key, resize })) {
            .key => io.terminal.?.input = "\x0c",
            .resize => {
                io.terminal.?.dimensions = drawDimensions(random);
                linux.sigaddset(&io.signals_pending, .WINCH);
            },
        }
    }

    fn expectScreen(simulator: *Simulator) !void {
        // An exit must arrive in the step that caused it.
        try std.testing.expectEqual(null, simulator.exit_expected);
        const monitor = &simulator.harness.monitor;
        if (monitor.terminal.state == .normal) return;
        try std.testing.expectEqual(monitor.io.terminal.?.dimensions, monitor.screen.dimensions);
        if (monitor.terminal.frame != .idle) {
            simulator.coverage.frame_skipped_count += 1;
            return;
        }
        const output = &simulator.harness.terminal_output;
        defer output.end = 0;
        // After a redraw the next frame clears the screen, so earlier output is dropped.
        if (monitor.screen.is_clear_needed) return;
        const area = monitor.screen.area;
        if (output.end > 0) {
            try simulator.model.apply(output.buffered(), area);
            simulator.coverage.frame_written_count += 1;
        }
        const rows_model = simulator.model.cells[0..area.row_count];
        const rows_sent = monitor.screen.cells_sent[0..area.row_count];
        const Cell = @TypeOf(rows_sent[0][0]);
        for (rows_model, rows_sent) |*cells_model, *cells_sent| {
            try std.testing.expectEqualSlices(
                Cell,
                cells_model[0..area.column_count],
                cells_sent[0..area.column_count],
            );
        }
    }

    /// A wait moves the deadline by whole ticks, so a late one skips to the last it missed.
    fn wait(simulator: *Simulator) !void {
        const monitor = &simulator.harness.monitor;
        const deadline_ms_before = monitor.deadline_ms;
        if (monitor.wait()) |exit| {
            try simulator.expectExit(exit);
            // The run goes on after an exit, so it still waits for the deadline.
            try std.testing.expectEqual(null, monitor.wait());
        }
        const deadline_change_ms = monitor.deadline_ms - deadline_ms_before;
        // The faults end too few waits early for a wait to run out of tries.
        try std.testing.expect(deadline_change_ms > 0);
        try std.testing.expectEqual(0, deadline_change_ms % constants.tick_ms);
        simulator.coverage.deadline_missed_count += deadline_change_ms / constants.tick_ms - 1;
        const time_ms = monitor.io.readClockMs();
        try std.testing.expect(time_ms >= monitor.deadline_ms);
        try std.testing.expect(time_ms < monitor.deadline_ms + constants.tick_ms);
    }

    /// Only a read queued and finished at this deadline can give a value.
    fn expectUnits(
        simulator: *Simulator,
        sample: *const Sample,
        slots_pending_before: *const [constants.submission_entry_count]bool,
    ) !void {
        const slots_pending = simulator.harness.monitor.io.slots_pending.getPtrConst(.file_read);
        for (std.enums.values(Unit)) |unit| {
            const rows = simulator.files[calculateRowFirstForUnit(unit)..][0..unit_row_count];
            const reading = sample.services.get(unit);
            const is_stopped = rows[0].contents == null;
            if (is_stopped) {
                if (reading) |unit_reading| {
                    try std.testing.expect(simulator.isUnitReadPending(unit));
                    try std.testing.expectEqual(null, unit_reading.usage_usec);
                    try std.testing.expectEqual(null, unit_reading.memory_stat);
                    try std.testing.expectEqual(null, unit_reading.thread_count);
                    try std.testing.expectEqual(null, unit_reading.pin_count);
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
            const cpuset_index = @backingInt(CgroupFileKind.cpuset_cpus);
            const cpuset_slot = slot_first + cpuset_index;
            const is_cpuset_current =
                !slots_pending_before[cpuset_slot] and !slots_pending[cpuset_slot];
            const cpuset_row = calculateRowFirstForUnit(unit) + 1 + cpuset_index;
            const is_cpuset_open = simulator.isRowOpen(cpuset_row);
            if (unit_reading.usage_usec != null and fake_unit.cpu_mask != null) {
                try std.testing.expect(is_cpuset_open);
            }
            const cpu_mask = fake_unit.cpu_mask orelse 0;
            const pin_count: ?u32 = if (is_cpuset_current and is_cpuset_open and cpu_mask != 0)
                @popCount(cpu_mask)
            else
                null;
            try std.testing.expectEqual(pin_count, unit_reading.pin_count);
            if (pin_count != null) simulator.coverage.unit_pin_value_count += 1;
        }
    }

    fn isRowOpen(simulator: *const Simulator, row: usize) bool {
        const file = simulator.files[row];
        for (simulator.harness.monitor.io.open_files) |open_file_or_null| {
            const open_file = open_file_or_null orelse continue;
            if (open_file != .file) continue;
            // A descriptor from an earlier start refers to the old file.
            if (open_file.file.row == row and open_file.file.replace_count == file.replace_count) {
                return true;
            }
        }
        return false;
    }

    fn isUnitReadPending(simulator: *const Simulator, unit: Unit) bool {
        const slot_first = Sampler.calculateSlotFirstForUnit(unit);
        const slots_pending = simulator.harness.monitor.io.slots_pending.getPtrConst(.file_read);
        const slots_pending_for_unit = slots_pending[slot_first..][0..CgroupFileKind.count];
        return !std.mem.allEqual(bool, slots_pending_for_unit, false);
    }

    fn countFreeDeadline(simulator: *Simulator, unit: Unit) void {
        assert(simulator.units.getPtrConst(unit).missing_tick_count_remaining == 0);
        if (simulator.harness.monitor.io.inotify) |*inotify| {
            if (inotify.event_count > 0) return;
        }
        if (simulator.isUnitReadPending(unit)) return;
        if (simulator.units.getPtr(unit).free_deadline_count_remaining) |*count| count.* -|= 1;
    }

    fn changeUnits(simulator: *Simulator) void {
        const random = simulator.generator.random();
        const is_burst = draw(random, unit_burst_chance);
        for (std.enums.values(Unit)) |unit| {
            const rows = simulator.files[calculateRowFirstForUnit(unit)..][0..unit_row_count];
            const is_stopped = rows[0].contents == null;
            if (is_stopped) {
                if (!is_burst and !draw(random, unit_start_chance)) continue;
                simulator.startUnit(unit, simulator.harness.monitor.io.inotify != null);
                simulator.coverage.unit_start_count += 1;
            } else if (draw(random, unit_stop_chance)) {
                for (rows) |*row| row.contents = null;
                simulator.coverage.unit_stop_count += 1;
            } else if (draw(random, unit_restart_chance)) {
                simulator.startUnit(unit, simulator.harness.monitor.io.inotify != null);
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
        if (draw(random, unit_cpuset_missing_chance)) {
            fake_unit.cpu_mask = null;
            simulator.coverage.unit_cpuset_missing_start_count += 1;
        } else if (random.boolean()) {
            fake_unit.cpu_mask = 0;
            simulator.coverage.unit_unpinned_start_count += 1;
        } else {
            fake_unit.cpu_mask = random.intRangeAtMost(u128, 1, std.math.maxInt(u128));
        }
        const rows = simulator.files[calculateRowFirstForUnit(unit)..][0..unit_row_count];
        for (rows) |*row| {
            row.contents = "";
            row.replace_count += 1;
        }
        simulator.writeUnit(unit);
        if (!draw(random, unit_missing_file_chance)) return;
        rows[1 + random.uintLessThan(usize, CgroupFileKind.required_count)].contents = null;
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
        simulator.coverage.unit_missing_file_start_count += 1;
    }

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
        const cpuset_cpus = if (fake_unit.cpu_mask) |mask|
            writeCpuList(&buffers[3], mask)
        else
            null;
        const texts = [_]?[]const u8{ cpu_stat, writer.buffered(), pids_current, cpuset_cpus };
        for (files, texts) |*file, text| {
            if (file.contents == null) {
                if (text == null or fake_unit.missing_tick_count_remaining > 0) continue;
                file.replace_count += 1;
                simulator.coverage.unit_missing_file_appear_count += 1;
            }
            file.contents = text;
        }
    }

    fn changeProcStat(simulator: *Simulator) void {
        const random = simulator.generator.random();
        for (simulator.cpu_fields[0..simulator.cpu_count]) |*fields| {
            // This skips the indirect call in `random.uintAtMost`, which is slow in Debug.
            for (fields) |*field| field.* += simulator.generator.next() % 26;
        }
        const text = simulator.writeProcStat();
        const file = &simulator.files[proc_stat_row];
        if (file.contents == null) {
            if (!draw(random, proc_stat_back_chance)) return;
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

    /// A whole text gives the machine's own sums, so the check does not trust the parser.
    /// A cut text needs the parser, as its value depends on where the cut falls.
    pub fn calculateExpectedProcStat(simulator: *const Simulator, text: []const u8) ?cpu.ProcStat {
        assert(@intFromPtr(text.ptr) == @intFromPtr(&simulator.text_buffer));
        assert(text.len <= simulator.text_size_uncut);
        if (text.len < simulator.text_size_uncut) return cpu.parseProcStat(text);
        var expected: cpu.ProcStat = .{
            .time_ticks_busy = 0,
            .time_ticks_total = 0,
            .cpu_count = simulator.cpu_count,
            .cpu_time_ticks_busy = @splat(null),
        };
        for (simulator.cpu_fields[0..simulator.cpu_count], 0..) |fields, cpu_number| {
            // The fields are in the order of `man 5 proc`.
            // The sums leave out `guest` and `guest_nice`, as Linux counts them inside `user`
            // and `nice` (`kernel/sched/cputime.c`).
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
        simulator.text_size_uncut = text.len;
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

/// This writes the CPUs of a mask as `%*pbl` does, like `0-2,5\n` (`lib/vsprintf.c`).
fn writeCpuList(buffer: *[unit_text_size_max]u8, cpu_mask: u128) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var mask_rest = cpu_mask;
    var cpu_first: u32 = 0;
    // The buffer holds the longest list, as the check of `cgroup_cpuset_cpus_size_max` shows.
    while (mask_rest != 0) {
        const gap = @ctz(mask_rest);
        mask_rest = std.math.shr(u128, mask_rest, gap);
        cpu_first += gap;
        const width = @ctz(~mask_rest);
        mask_rest = std.math.shr(u128, mask_rest, width);
        if (writer.buffered().len > 0) writer.writeAll(",") catch unreachable;
        writer.print("{d}", .{cpu_first}) catch unreachable;
        if (width > 1) writer.print("-{d}", .{cpu_first + width - 1}) catch unreachable;
        cpu_first += width;
    }
    writer.writeAll("\n") catch unreachable;
    return writer.buffered();
}

fn draw(random: std.Random, chance: Chance) bool {
    assert(chance.denominator > 0);
    assert(chance.numerator <= chance.denominator);
    return random.uintLessThan(u32, chance.denominator) < chance.numerator;
}

fn drawFaultOptions(random: std.Random) io_simulated.Options {
    return .{
        .seed = random.int(u64),
        .read_slow = drawFaultChance(random),
        .submit_partial = drawFaultChance(random),
        .wait_early = drawFaultChance(random),
        .wait_late = drawFaultChance(random),
        .clock_jump = drawFaultChance(random),
        .completion_shuffle = drawFaultChance(random),
        .socket_fail = drawFaultChance(random),
        .connect_slow = drawFaultChance(random),
        .reply_slow = drawFaultChance(random),
        .write_short = drawFaultChance(random),
    };
}

fn drawFaultChance(random: std.Random) Chance {
    return .{ .numerator = random.uintAtMost(u32, 4), .denominator = 16 };
}

fn drawDimensions(random: std.Random) Dimensions {
    return switch (random.uintLessThan(u32, 8)) {
        0 => .{
            .row_count = random.intRangeAtMost(u16, 1, constants.area_row_count_min - 1),
            .column_count = random.intRangeAtMost(u16, 1, constants.area_column_count_min - 1),
        },
        1 => .{
            .row_count = random.intRangeAtMost(u16, constants.area_row_count_max + 1, 1000),
            .column_count = random.intRangeAtMost(u16, constants.area_column_count_max + 1, 1000),
        },
        else => .{
            .row_count = random.intRangeAtMost(u16, constants.area_row_count_min, 60),
            .column_count = random.intRangeAtMost(u16, constants.area_column_count_min, 200),
        },
    };
}

fn sendTerminalExit(random: std.Random, io: *IO) Exit {
    const terminal = &io.terminal.?;
    switch (random.enumValue(enum { key, signal, background, hang_up })) {
        .key => {
            terminal.input = "q";
            return .quit;
        },
        .signal => {
            linux.sigaddset(&io.signals_pending, .TERM);
            return .quit;
        },
        .background => {
            // A background read fails only once a key is typed.
            terminal.input = "x";
            terminal.is_foreground = false;
            return .not_foreground;
        },
        .hang_up => {
            terminal.is_hung_up = true;
            return .terminal_lost;
        },
    }
}

pub const MonitorHarness = struct {
    monitor: Monitor,
    stdout: std.Io.Writer,
    stdout_buffer: [json.json_size_max]u8,
    terminal_output: std.Io.Writer,
    terminal_output_buffer: [frame_size_max]u8,

    /// This fills the harness in place, as the fake kernel points to its writer.
    pub fn init(
        harness: *MonitorHarness,
        files: []const FakeFile,
        options: io_simulated.Options,
    ) void {
        harness.stdout = .fixed(&harness.stdout_buffer);
        var io: IO = .init(files, options);
        io.stdout = &harness.stdout;
        // Only the screen opens the terminal, so this cannot fail.
        harness.monitor.init(io, io.server.port, .json) catch unreachable;
    }

    pub fn initScreen(
        harness: *MonitorHarness,
        files: []const FakeFile,
        terminal: FakeTerminal,
        options: io_simulated.Options,
    ) InitError!void {
        harness.terminal_output = .fixed(&harness.terminal_output_buffer);
        var io: IO = .init(files, options);
        io.terminal = terminal;
        io.terminal.?.output = &harness.terminal_output;
        return harness.monitor.init(io, io.server.port, .screen);
    }

    /// This ends every operation in flight except the inotify, terminal and signalfd reads.
    pub fn deinit(harness: *MonitorHarness) void {
        const monitor = &harness.monitor;
        const io = &monitor.io;
        // These are the faults that delay a request.
        io.options.read_slow = .never;
        io.options.submit_partial = .never;
        io.options.wait_early = .never;
        io.options.terminal_write_slow = .never;
        // The submit runs every queued request, so the cancel finds the socket's request.
        io.submit();
        switch (monitor.connection.state) {
            .closed, .idle => {},
            // A queue cancels the operation in flight.
            .connecting, .sending, .receiving, .closing => {
                monitor.connection.queue(io, io.readClockMs());
            },
        }
        // A slow read or write ends within 2 ticks, so 3 waits outlast it.
        // A wait that ends early at an exit needs one more.
        for (0..4) |_| _ = monitor.wait();
        monitor.deinit();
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
