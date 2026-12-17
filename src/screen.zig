//! This keeps the cells the terminal shows and the cells to draw next.
//! A frame sends only the cells that changed.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const format = @import("format.zig");
const stdx = @import("stdx.zig");
const block_time_ms_scale = @import("node.zig").block_time_ms_scale;
const transactions_per_second_scale = @import("node.zig").transactions_per_second_scale;
const brand_size_max = @import("cpu.zig").brand_size_max;
const busy_count_scale = @import("cpu.zig").busy_count_scale;
const cpu_count_max = @import("cpu.zig").cpu_count_max;
const frequency_ghz_scale = @import("cpu.zig").frequency_ghz_scale;
const temperature_celsius_scale = @import("cpu.zig").temperature_celsius_scale;
const service_count = @import("service.zig").service_count;
const Chain = @import("node.zig").Chain;
const Cpu = @import("cpu.zig").Cpu;
const Dimensions = @import("io.zig").Dimensions;
const Memory = @import("memory.zig").Memory;
const Network = @import("network.zig").Network;
const Node = @import("node.zig").Node;
const Report = @import("report.zig").Report;
const Service = @import("service.zig").Service;
const Triedb = @import("triedb.zig").Triedb;

const area_row_count_min = constants.area_row_count_min;
const area_column_count_min = constants.area_column_count_min;
const area_row_count_max = constants.area_row_count_max;
const area_column_count_max = constants.area_column_count_max;

/// This shows dimensions as columns by rows, like `80 x 24`.
const dimensions_format = "{d} x {d}";

const dimensions_text_size_max = std.fmt.count(dimensions_format, .{
    std.math.maxInt(@FieldType(Dimensions, "column_count")),
    std.math.maxInt(@FieldType(Dimensions, "row_count")),
});

const box_value_row_count = 4;
const box_row_count = 1 + box_value_row_count + 1;
const box_padding = 1 + 1;

const boxes_row_count = 3 * box_row_count;
const value_row_cell_count_min = area_column_count_min / 2 - 2 * box_padding;
const value_row_cell_count_max = area_column_count_max / 2 - 2 * box_padding;

comptime {
    assert(boxes_row_count + box_row_count <= area_row_count_min);
}

const busy_count_per_cpu = std.math.pow(u64, 10, busy_count_scale);
const bar_value_field_cell_count = std.fmt.count("{d}.0 %", .{cpu_count_max * 100});
const rate_field_cell_count = format.size_text_size_max + "/s".len;
const swap_field_cell_count = "swap ".len + " / ".len + 2 * format.size_text_size_max;
const value_size_max = std.fmt.count("{d} +{d}", .{
    std.math.maxInt(u64),
    std.math.maxInt(u64),
});
const note_size_max = brand_size_max + std.fmt.count(" · {d} cpus", .{cpu_count_max});
const legend_entry_cell_count = countCells("■ cache  ") + format.size_text_size_max;

comptime {
    assert(2 * legend_entry_cell_count + 1 <= value_row_cell_count_min);
    assert(format.size_text_size_max <= bar_value_field_cell_count);
    assert(rate_field_cell_count <= value_size_max);
    assert(swap_field_cell_count <= value_size_max);
    assert(format.duration_text_size_max + " ago".len <= value_size_max);
    const stake_size_max = std.fmt.count("{d}.00", .{std.math.maxInt(u16) / 100});
    assert(stdx.format_decimal_size_max + stake_size_max + " % / %".len <= value_size_max);
    assert(std.fmt.count("monad v{d}.{d}.{d}", .{
        std.math.maxInt(u16),
        std.math.maxInt(u16),
        std.math.maxInt(u16),
    }) <= note_size_max);
}

const ServicesField = enum { cpu, pins, used, cache, threads };

const services_field_cell_counts: std.EnumArray(ServicesField, usize) = .init(.{
    .cpu = bar_value_field_cell_count,
    .pins = countCells(" ── pins"),
    .used = "  ".len + format.size_text_size_max,
    .cache = "  ".len + format.size_text_size_max,
    .threads = countCells(" ── threads"),
});

const services_field_end_offsets: std.EnumArray(ServicesField, usize) = offsets: {
    var offsets: std.EnumArray(ServicesField, usize) = undefined;
    var offset = countCells(" ─╮");
    var fields = std.mem.reverseIterator(std.enums.values(ServicesField));
    while (fields.next()) |field| {
        offsets.set(field, offset);
        offset += services_field_cell_counts.get(field);
    }
    break :offsets offsets;
};

const services_others_name = "others";
const services_title_format = "services {d} of {d}";
const services_title_size_max = std.fmt.count(services_title_format, .{
    service_count,
    service_count,
});

const bar_cell_count_min = 10;

comptime {
    const cpu_field_end_min = area_column_count_min - services_field_end_offsets.get(.cpu);
    const bar_column_index_end_min = cpu_field_end_min - "  ".len - bar_value_field_cell_count;
    const bar_column_index_min = box_padding + services_others_name.len + 1;
    assert(bar_column_index_min + bar_cell_count_min <= bar_column_index_end_min);
}

const Style = enum(u3) {
    plain,
    gray,
    cyan,
    teal,
    blue,
};

/// These are the bytes of each style, each with a reset first, so none depends on the last.
const style_bytes: std.EnumArray(Style, []const u8) = .init(.{
    .plain = "\x1b[0m",
    .gray = "\x1b[0;90m",
    .cyan = "\x1b[0;96m",
    .teal = "\x1b[0;36m",
    .blue = "\x1b[0;94m",
});

const style_size_max = size_max: {
    var size_max = 0;
    for (style_bytes.values) |bytes| size_max = @max(size_max, bytes.len);
    break :size_max size_max;
};

/// This is one character and its style, compared as one integer.
const Cell = packed struct(u32) {
    character: u21,
    style: Style,
    padding: u8 = 0,

    const blank: Cell = .{ .character = ' ', .style = .plain };
};

const Grid = [area_row_count_max][area_column_count_max]Cell;

/// This makes the terminal hold the frame until `sync_end_bytes`, so it shows the frame whole.
const sync_start_bytes = "\x1b[?2026h";
const sync_end_bytes = "\x1b[?2026l";

/// This resets the style first, as the terminal erases with the background of the style.
const clear_bytes = style_bytes.get(.plain) ++ "\x1b[2J";

/// This moves the cursor to a row and a column, both counted from 1.
const move_format = "\x1b[{d};{d}H";

const move_down_format = "\x1b[{d}B";
const move_forward_format = "\x1b[{d}C";
const move_back_format = "\x1b[{d}D";

/// This moves the cursor to a column of its row, counted from 1.
const move_to_column_format = "\x1b[{d}G";

const move_size_max = std.fmt.count(move_format, .{ area_row_count_max, area_column_count_max });

const move_down_size_max = std.fmt.count(move_down_format, .{area_row_count_max - 1});
const move_across_size_max = std.fmt.count(move_to_column_format, .{area_column_count_max});
const move_relative_size_max = move_down_size_max + move_across_size_max;

comptime {
    const column_count_max = area_column_count_max - 1;
    assert(std.fmt.count(move_forward_format, .{column_count_max}) <= move_across_size_max);
    assert(std.fmt.count(move_back_format, .{column_count_max}) <= move_across_size_max);
}

const Position = struct { row_index: usize, column_index: usize };

const FrameState = struct { pen: ?Style, cursor: ?Position };

/// This is the longest character in UTF-8 (RFC 3629).
const character_size_max = 4;

const cell_size_max = move_size_max + style_size_max + character_size_max;

/// This is the longest frame, as if every cell changed and each sent its most bytes.
pub const frame_size_max = sync_start_bytes.len + clear_bytes.len +
    area_row_count_max * area_column_count_max * cell_size_max + sync_end_bytes.len;

const braille_column_count = 2;
const braille_dot_count = 4;

/// Braille patterns start at U+2800, with these bit masks for columns filled from the bottom.
const braille_dots = [braille_column_count][braille_dot_count + 1]u21{
    .{ 0, 0x40, 0x44, 0x46, 0x47 },
    .{ 0, 0x80, 0xA0, 0xB0, 0xB8 },
};

const chart_point_count_max = braille_column_count * value_row_cell_count_max;

/// The points are stored oldest first.
const Chart = struct {
    points: [chart_point_count_max]?u64,

    const empty: Chart = .{ .points = @splat(null) };

    fn push(chart: *Chart, point: ?u64) void {
        @memmove(chart.points[0 .. chart_point_count_max - 1], chart.points[1..]);
        chart.points[chart_point_count_max - 1] = point;
    }
};

/// Each tick adds one point because the report holds only the latest value.
pub const Charts = struct {
    transactions_per_second: Chart,
    in_bytes_per_second: Chart,
    out_bytes_per_second: Chart,
    busy_count: Chart,

    comptime {
        assert(@sizeOf(Charts) == 32_256);
    }

    pub const empty: Charts = .{
        .transactions_per_second = .empty,
        .in_bytes_per_second = .empty,
        .out_bytes_per_second = .empty,
        .busy_count = .empty,
    };

    pub fn push(charts: *Charts, report: *const Report) void {
        const chain = report.chain;
        const transactions_per_second = if (chain) |known| known.transactions_per_second else null;
        charts.transactions_per_second.push(transactions_per_second);
        charts.in_bytes_per_second.push(report.network.in_bytes_per_second);
        charts.out_bytes_per_second.push(report.network.out_bytes_per_second);
        charts.busy_count.push(if (report.cpu.busy_count) |busy_count| busy_count else null);
    }
};

const Box = struct { row_index: usize, column_index: usize, row_count: usize, column_count: usize };

/// Only the cells in `area` are used.
pub const Screen = struct {
    /// These are the cells the terminal shows, as far as the frames sent drew them.
    cells_sent: Grid,
    cells_next: Grid,
    /// This is the size of the terminal cut to the grids, so a larger one is drawn at its top left.
    area: Dimensions,
    /// This is the size of the terminal, which the size message shows.
    dimensions: Dimensions,
    is_clear_needed: bool,

    comptime {
        assert(@sizeOf(Screen) == 524_300);
    }

    /// This blanks the cells and makes the next frame clear first.
    /// A new screen starts with it, as it sets everything a frame reads.
    pub fn redraw(screen: *Screen, dimensions: Dimensions) void {
        screen.area = .{
            .row_count = @min(dimensions.row_count, area_row_count_max),
            .column_count = @min(dimensions.column_count, area_column_count_max),
        };
        screen.dimensions = dimensions;
        screen.is_clear_needed = true;
        const column_count = screen.area.column_count;
        // Only the area turns blank, as the whole grids would make 512 KiB resident.
        for (0..screen.area.row_count) |row_index| {
            @memset(screen.cells_sent[row_index][0..column_count], .blank);
            @memset(screen.cells_next[row_index][0..column_count], .blank);
        }
    }

    /// This draws the size message when the terminal is too small or too large for the screen.
    /// The caller draws nothing else when this returns true.
    pub fn drawSizeMessage(screen: *Screen) bool {
        const dimensions = screen.dimensions;
        assert(screen.area.row_count == @min(dimensions.row_count, area_row_count_max));
        assert(screen.area.column_count == @min(dimensions.column_count, area_column_count_max));
        const is_too_small = dimensions.row_count < area_row_count_min or
            dimensions.column_count < area_column_count_min;
        const is_too_large = dimensions.row_count > area_row_count_max or
            dimensions.column_count > area_column_count_max;
        if (!is_too_small and !is_too_large) return false;

        var dimensions_buffer: [dimensions_text_size_max]u8 = undefined;
        // The text fits, as `dimensions_text_size_max` counts the largest dimensions.
        const dimensions_text = std.fmt.bufPrint(&dimensions_buffer, dimensions_format, .{
            dimensions.column_count,
            dimensions.row_count,
        }) catch unreachable;
        const dimensions_label = if (is_too_small)
            "Terminal too small: "
        else
            "Terminal too large: ";
        const limit_line: []const u8 = if (is_too_small)
            std.fmt.comptimePrint("Needs at least " ++ dimensions_format, .{
                area_column_count_min,
                area_row_count_min,
            })
        else
            std.fmt.comptimePrint("Needs at most " ++ dimensions_format, .{
                area_column_count_max,
                area_row_count_max,
            });
        const dimensions_line_column_count = dimensions_label.len + dimensions_text.len;
        const line_count = 2;
        const area = screen.area;
        // A too large terminal shows the message at its top left, as the area is at its top left.
        const row_index = if (is_too_small) (area.row_count -| line_count) / 2 else 0;
        const dimensions_line_column_index = if (is_too_small)
            (area.column_count -| dimensions_line_column_count) / 2
        else
            0;
        const limit_line_column_index = if (is_too_small)
            (area.column_count -| limit_line.len) / 2
        else
            0;
        screen.drawText(.{
            .row_index = row_index,
            .column_index = dimensions_line_column_index,
            .text = dimensions_label,
            .style = .plain,
        });
        screen.drawText(.{
            .row_index = row_index,
            .column_index = dimensions_line_column_index + dimensions_label.len,
            .text = dimensions_text,
            .style = .cyan,
        });
        screen.drawText(.{
            .row_index = row_index + 1,
            .column_index = limit_line_column_index,
            .text = limit_line,
            .style = .plain,
        });
        return true;
    }

    /// This draws text from a cell to the right, cut at the edges of the area.
    fn drawText(screen: *Screen, options: struct {
        row_index: usize,
        column_index: usize,
        text: []const u8,
        style: Style,
    }) void {
        assert(std.unicode.utf8ValidateSlice(options.text));
        const area = screen.area;
        if (options.row_index >= area.row_count) return;
        if (options.column_index >= area.column_count) return;
        const cells = screen.cells_next[options.row_index][options.column_index..area.column_count];
        var characters = std.unicode.Utf8View.initUnchecked(options.text).iterator();
        for (cells) |*cell| {
            const character = characters.nextCodepoint() orelse break;
            assert(isScreenCharacter(character));
            cell.* = .{ .character = character, .style = options.style };
        }
    }

    /// This draws the boxes at the top and the services box below them.
    pub fn drawBoxes(screen: *Screen, report: *const Report, charts: *const Charts) void {
        const area = screen.area;
        assert(area.row_count == screen.dimensions.row_count);
        assert(area.column_count == screen.dimensions.column_count);
        assert(area.row_count >= area_row_count_min);
        assert(area.row_count <= area_row_count_max);
        assert(area.column_count >= area_column_count_min);
        assert(area.column_count <= area_column_count_max);
        const left_column_count = area.column_count / 2;
        var left: Box = .{
            .row_index = 0,
            .column_index = 0,
            .row_count = box_row_count,
            .column_count = left_column_count,
        };
        var right: Box = .{
            .row_index = 0,
            .column_index = left_column_count,
            .row_count = box_row_count,
            .column_count = area.column_count - left_column_count,
        };
        screen.drawChain(left, .{
            .chain = report.chain,
            .chart = &charts.transactions_per_second,
        });
        screen.drawNode(right, report.node);
        left.row_index += box_row_count;
        right.row_index += box_row_count;
        screen.drawCpu(left, .{ .cpu = &report.cpu, .chart = &charts.busy_count });
        screen.drawMemory(right, report.memory);
        left.row_index += box_row_count;
        right.row_index += box_row_count;
        screen.drawTriedb(left, &report.triedb);
        screen.drawNetwork(right, .{
            .network = &report.network,
            .chart_in_bytes_per_second = &charts.in_bytes_per_second,
            .chart_out_bytes_per_second = &charts.out_bytes_per_second,
        });
        screen.drawServices(report);
    }

    fn drawBox(screen: *Screen, box: Box, options: struct {
        title: []const u8,
        note: ?[]const u8,
    }) void {
        assert(options.title.len <= note_size_max);
        const row_index_last = box.row_index + box.row_count - 1;
        const border: Cell = .{ .character = '─', .style = .gray };
        const top = screen.cells_next[box.row_index][box.column_index..][0..box.column_count];
        const bottom = screen.cells_next[row_index_last][box.column_index..][0..box.column_count];
        @memset(top, border);
        @memset(bottom, border);
        top[0].character = '╭';
        top[top.len - 1].character = '╮';
        bottom[0].character = '╰';
        bottom[bottom.len - 1].character = '╯';
        for (box.row_index + 1..row_index_last) |row_index| {
            const cells = screen.cells_next[row_index][box.column_index..][0..box.column_count];
            @memset(cells, .blank);
            cells[0] = .{ .character = '│', .style = .gray };
            cells[cells.len - 1] = cells[0];
        }
        var label_buffer: [" … ".len + note_size_max]u8 = undefined;
        screen.drawText(.{
            .row_index = box.row_index,
            .column_index = box.column_index + countCells("╭─"),
            .text = std.fmt.bufPrint(&label_buffer, " {s} ", .{options.title}) catch unreachable,
            .style = .cyan,
        });
        const note = options.note orelse return;
        assert(note.len <= note_size_max);
        const title_cell_count = countCells(options.title);
        const note_cell_count_max = box.column_count - countCells("╭─  ─  ─╮") - title_cell_count;
        assert(note_cell_count_max > 1);
        const is_cut = countCells(note) > note_cell_count_max;
        const note_shown = if (is_cut) cutCells(note, note_cell_count_max - 1) else note;
        const note_end = if (is_cut) "… " else " ";
        const note_label = std.fmt.bufPrint(&label_buffer, " {s}{s}", .{
            note_shown,
            note_end,
        }) catch unreachable;
        const note_column_index_end = box.column_index + box.column_count - countCells("─╮");
        screen.drawText(.{
            .row_index = box.row_index,
            .column_index = note_column_index_end - countCells(note_label),
            .text = note_label,
            .style = .cyan,
        });
    }

    fn getValueRows(screen: *Screen, box: Box) [box_value_row_count][]Cell {
        assert(box.row_count == box_row_count);
        var rows: [box_value_row_count][]Cell = undefined;
        const grid_rows = screen.cells_next[box.row_index + 1 ..][0..box_value_row_count];
        for (&rows, grid_rows) |*row, *grid_row| {
            const cells = grid_row[box.column_index + box_padding ..];
            row.* = cells[0 .. box.column_count - 2 * box_padding];
        }
        return rows;
    }

    fn drawChain(screen: *Screen, box: Box, options: struct {
        chain: ?Chain,
        chart: *const Chart,
    }) void {
        const chain = options.chain;
        const name = if (chain) |known| known.name else null;
        screen.drawBox(box, .{
            .title = "chain",
            .note = if (name) |known| @tagName(known) else null,
        });
        const rows = screen.getValueRows(box);
        var value_buffer: [value_size_max]u8 = undefined;
        drawRow(rows[0], .{
            .key = "block number",
            .value = formatQuantity(&value_buffer, .{
                .value = if (chain) |known| known.block_number else null,
                .scale = 0,
                .decimal_count = 0,
                .unit = "",
            }),
        });
        drawRow(rows[1], .{
            .key = "block time",
            .value = formatQuantity(&value_buffer, .{
                .value = if (chain) |known| known.block_time_ms else null,
                .scale = block_time_ms_scale,
                .decimal_count = 0,
                .unit = " ms",
            }),
        });
        drawRow(rows[2], .{
            .key = "timeouts",
            .value = formatCounter(&value_buffer, .{
                .count = if (chain) |known| known.timeout_count else null,
                .increase = if (chain) |known| known.timeout_count_increase else null,
            }),
        });
        drawChartRow(rows[3], .{
            .key = "tx",
            .chart = options.chart,
            .value = formatQuantity(&value_buffer, .{
                .value = if (chain) |known| known.transactions_per_second else null,
                .scale = transactions_per_second_scale,
                .decimal_count = 1,
                .unit = " /s",
            }),
        });
    }

    fn drawNode(screen: *Screen, box: Box, node: ?Node) void {
        const role = if (node) |known| known.role else null;
        const version = if (node) |known| known.version else null;
        const title = if (role) |known| switch (known) {
            .full_node => "full node",
            .validator => "validator",
        } else "node";
        var note_buffer: [note_size_max]u8 = undefined;
        const note = if (version) |known| std.fmt.bufPrint(&note_buffer, "monad v{d}.{d}.{d}", .{
            known.major,
            known.minor,
            known.patch,
        }) catch unreachable else null;
        screen.drawBox(box, .{ .title = title, .note = note });
        const rows = screen.getValueRows(box);
        var value_buffer: [value_size_max]u8 = undefined;
        drawRow(rows[0], .{
            .key = "last block",
            .value = formatAge(&value_buffer, if (node) |known| known.block_age_ms else null),
        });
        const block_source_count = if (node) |known| known.block_source_count else null;
        switch (role orelse .full_node) {
            .full_node => drawRow(rows[1], .{
                .key = "block sources",
                .value = formatQuantity(&value_buffer, .{
                    .value = if (block_source_count) |count| count else null,
                    .scale = 0,
                    .decimal_count = 0,
                    .unit = "",
                }),
            }),
            .validator => drawRow(rows[1], .{
                .key = "leads / stake",
                .value = formatLeadsAndStake(&value_buffer, .{
                    .lead_percent = if (node) |known| known.lead_percent else null,
                    .stake_percent = if (node) |known| known.stake_percent else null,
                }),
            }),
        }
        drawRow(rows[2], .{
            .key = "missed votes",
            .value = formatCounter(&value_buffer, .{
                .count = if (node) |known| known.vote_count_missed else null,
                .increase = if (node) |known| known.vote_count_missed_increase else null,
            }),
        });
        var duration_buffer: [format.duration_text_size_max]u8 = undefined;
        const uptime_s = if (node) |known| known.uptime_us / std.time.us_per_s else null;
        drawRow(rows[3], .{
            .key = "uptime",
            .value = if (uptime_s) |known| format.formatDuration(&duration_buffer, known) else null,
        });
    }

    fn drawCpu(screen: *Screen, box: Box, options: struct {
        cpu: *const Cpu,
        chart: *const Chart,
    }) void {
        const cpu = options.cpu;
        var note_buffer: [note_size_max]u8 = undefined;
        screen.drawBox(box, .{ .title = "cpu", .note = formatCpuNote(&note_buffer, cpu) });
        const rows = screen.getValueRows(box);
        var value_buffer: [value_size_max]u8 = undefined;
        const busy_count: ?u64 = if (cpu.busy_count) |count| count else null;
        const busy_count_max = if (cpu.count) |count| count * busy_count_per_cpu else null;
        drawBarRow(rows[0], .{
            .used = busy_count,
            .total = busy_count_max,
            .value = formatBusyCount(&value_buffer, cpu.busy_count),
            .value_field_cell_count = bar_value_field_cell_count,
        });
        drawRow(rows[1], .{
            .key = "pressure",
            .value = formatQuantity(&value_buffer, .{
                .value = if (cpu.pressure_percent) |percent| percent else null,
                .scale = constants.percent_scale,
                .decimal_count = 1,
                .unit = " %",
            }),
        });
        var frequency_buffer: [value_size_max]u8 = undefined;
        const frequency_text = formatQuantity(&frequency_buffer, .{
            .value = if (cpu.frequency_ghz) |frequency_ghz| frequency_ghz else null,
            .scale = frequency_ghz_scale,
            .decimal_count = 2,
            .unit = " GHz",
        }) orelse "—";
        const frequency_cell_count = countCells(frequency_text);
        drawValue(rows[2][0..frequency_cell_count], frequency_text);
        drawValue(rows[2][frequency_cell_count + 1 ..], formatQuantity(&value_buffer, .{
            .value = if (cpu.temperature_celsius) |celsius| celsius else null,
            .scale = temperature_celsius_scale,
            .decimal_count = 1,
            .unit = " °C",
        }));
        drawChart(rows[3], .{ .chart = options.chart, .point_max_min = busy_count_max orelse 0 });
    }

    fn drawMemory(screen: *Screen, box: Box, memory: ?Memory) void {
        var size_buffer: [format.size_text_size_max]u8 = undefined;
        const size_total = if (memory) |known| known.size_total else null;
        screen.drawBox(box, .{
            .title = "memory",
            .note = if (size_total) |size| format.formatMemorySize(&size_buffer, size) else null,
        });
        const rows = screen.getValueRows(box);
        drawMemoryBar(rows[0], memory);
        const cell_index_right = rows[1].len - legend_entry_cell_count;
        drawLegendEntry(rows[1][0..legend_entry_cell_count], .{
            .style = .cyan,
            .key = "used",
            .size = if (memory) |known| known.size_used else null,
        });
        drawLegendEntry(rows[1][cell_index_right..], .{
            .style = .teal,
            .key = "cache",
            .size = if (memory) |known| known.size_cache else null,
        });
        drawLegendEntry(rows[2][0..legend_entry_cell_count], .{
            .style = .blue,
            .key = "huge",
            .size = if (memory) |known| known.size_huge else null,
        });
        drawLegendEntry(rows[2][cell_index_right..], .{
            .style = .gray,
            .key = "free",
            .size = if (memory) |known| known.size_free else null,
        });
        var value_buffer: [value_size_max]u8 = undefined;
        drawBarRow(rows[3], .{
            .used = if (memory) |known| known.swap_size_used else null,
            .total = if (memory) |known| known.swap_size_total else null,
            .value = formatSwap(&value_buffer, memory) orelse "swap —",
            .value_field_cell_count = swap_field_cell_count,
        });
    }

    fn drawTriedb(screen: *Screen, box: Box, triedb: *const Triedb) void {
        var size_buffer: [format.size_text_size_max]u8 = undefined;
        const disk_size_total = triedb.disk_size_total;
        screen.drawBox(box, .{
            .title = "triedb",
            .note = if (disk_size_total) |size| format.formatSize(&size_buffer, size) else null,
        });
        const rows = screen.getValueRows(box);
        var used_buffer: [format.size_text_size_max]u8 = undefined;
        const disk_size_used = triedb.disk_size_used;
        drawBarRow(rows[0], .{
            .used = disk_size_used,
            .total = disk_size_total,
            .value = if (disk_size_used) |size| format.formatSize(&used_buffer, size) else null,
            .value_field_cell_count = bar_value_field_cell_count,
        });
        var value_buffer: [value_size_max]u8 = undefined;
        drawRow(rows[1], .{
            .key = "read operations",
            .value = formatQuantity(&value_buffer, .{
                .value = triedb.read_operations_per_second,
                .scale = 0,
                .decimal_count = 0,
                .unit = " /s",
            }),
        });
        drawRow(rows[2], .{
            .key = "read latency",
            .value = formatQuantity(&value_buffer, .{
                .value = if (triedb.read_latency_us) |latency_us| latency_us else null,
                .scale = 0,
                .decimal_count = 0,
                .unit = " µs",
            }),
        });
        drawRow(rows[3], .{
            .key = "write throughput",
            .value = formatSizePerSecond(&value_buffer, triedb.write_bytes_per_second),
        });
    }

    fn drawNetwork(screen: *Screen, box: Box, options: struct {
        network: *const Network,
        chart_in_bytes_per_second: *const Chart,
        chart_out_bytes_per_second: *const Chart,
    }) void {
        const network = options.network;
        screen.drawBox(box, .{ .title = "network", .note = network.interface_name });
        const rows = screen.getValueRows(box);
        var value_buffer: [value_size_max]u8 = undefined;
        drawChartRow(rows[0], .{
            .key = "in ",
            .chart = options.chart_in_bytes_per_second,
            .value = formatSizePerSecond(&value_buffer, network.in_bytes_per_second),
        });
        drawChartRow(rows[1], .{
            .key = "out",
            .chart = options.chart_out_bytes_per_second,
            .value = formatSizePerSecond(&value_buffer, network.out_bytes_per_second),
        });
        drawRow(rows[2], .{
            .key = "known peers",
            .value = formatQuantity(&value_buffer, .{
                .value = if (network.peer_count_known) |count| count else null,
                .scale = 0,
                .decimal_count = 0,
                .unit = "",
            }),
        });
        drawRow(rows[3], .{
            .key = "lost packets",
            .value = formatCounter(&value_buffer, .{
                .count = network.packet_count_lost,
                .increase = network.packet_count_lost_increase,
            }),
        });
    }

    fn drawServices(screen: *Screen, report: *const Report) void {
        const area = screen.area;
        const box: Box = .{
            .row_index = boxes_row_count,
            .column_index = 0,
            .row_count = area.row_count - boxes_row_count,
            .column_count = area.column_count,
        };
        const services = report.servicesRunning();
        const value_row_count = box.row_count - 2;
        const services_shown = services[0..@min(services.len, value_row_count - 1)];
        var title_buffer: [services_title_size_max]u8 = undefined;
        const title = formatServicesTitle(&title_buffer, .{
            .shown_count = services_shown.len,
            .running_count = services.len,
        });
        screen.drawBox(box, .{ .title = title, .note = null });
        screen.drawServicesLabels(box.row_index);
        const others = report.others;
        const cpu_text_cell_count_max = calculateServicesCpuTextCellCountMax(
            services_shown,
            others.cpu_busy_count,
        );
        assert(cpu_text_cell_count_max <= bar_value_field_cell_count);
        const cpu_field_end = area.column_count - services_field_end_offsets.get(.cpu);
        const cpu_field_start = cpu_field_end - bar_value_field_cell_count;
        const cpu_text_start = cpu_field_end - cpu_text_cell_count_max;
        const bar_column_index_end = @min(cpu_field_start, cpu_text_start - "  ".len);
        const bar_column_index_max = bar_column_index_end - bar_cell_count_min;
        const name_field_cell_count = @min(
            calculateServicesNameFieldCellCount(services_shown),
            bar_column_index_max - " ".len - box_padding,
        );
        for (services_shown, box.row_index + 1..) |service, row_index| {
            screen.drawServicesRow(.{
                .row_index = row_index,
                .name = service.unit.name(),
                .name_style = .plain,
                .name_field_cell_count = name_field_cell_count,
                .bar_column_index_end = bar_column_index_end,
                .cpu_count = report.cpu.count,
                .cpu_busy_count = service.cpu_busy_count,
                .pin_count = service.pin_count,
                .memory_size_used = service.memory_size_used,
                .memory_size_cache = service.memory_size_cache,
                .thread_count = service.thread_count,
            });
        }
        screen.drawServicesRow(.{
            .row_index = box.row_index + 1 + services_shown.len,
            .name = services_others_name,
            .name_style = .gray,
            .name_field_cell_count = name_field_cell_count,
            .bar_column_index_end = bar_column_index_end,
            .cpu_count = report.cpu.count,
            .cpu_busy_count = others.cpu_busy_count,
            .pin_count = null,
            .memory_size_used = others.memory_size_used,
            .memory_size_cache = null,
            .thread_count = others.thread_count,
        });
    }

    fn drawServicesLabels(screen: *Screen, row_index: usize) void {
        inline for (comptime std.enums.values(ServicesField)) |field| {
            const label = " " ++ @tagName(field) ++ " ";
            const field_end = screen.area.column_count - services_field_end_offsets.get(field);
            screen.drawText(.{
                .row_index = row_index,
                .column_index = field_end + " ".len - label.len,
                .text = label,
                .style = .cyan,
            });
        }
    }

    fn drawServicesRow(screen: *Screen, options: struct {
        row_index: usize,
        name: []const u8,
        name_style: Style,
        name_field_cell_count: usize,
        bar_column_index_end: usize,
        cpu_count: ?u32,
        cpu_busy_count: ?u32,
        pin_count: ?u32,
        memory_size_used: ?u64,
        memory_size_cache: ?u64,
        thread_count: ?u32,
    }) void {
        const name_field_cell_count = options.name_field_cell_count;
        assert(name_field_cell_count >= services_others_name.len);
        const is_cut = options.name.len > name_field_cell_count;
        const name_cell_count = if (is_cut) name_field_cell_count - 1 else options.name.len;
        const name_shown = cutCells(options.name, name_cell_count);
        const name_end = if (is_cut) "…" else "";
        screen.drawText(.{
            .row_index = options.row_index,
            .column_index = box_padding,
            .text = name_shown,
            .style = options.name_style,
        });
        screen.drawText(.{
            .row_index = options.row_index,
            .column_index = box_padding + name_cell_count,
            .text = name_end,
            .style = options.name_style,
        });
        const row = screen.cells_next[options.row_index][0..screen.area.column_count];
        const busy_count: ?u64 = if (options.cpu_busy_count) |count| count else null;
        const cpu_count_usable = options.pin_count orelse options.cpu_count;
        const busy_count_max = if (cpu_count_usable) |count| count * busy_count_per_cpu else null;
        const bar_column_index = box_padding + name_field_cell_count + 1;
        assert(bar_column_index + bar_cell_count_min <= options.bar_column_index_end);
        // A unit can look busier than its CPUs when a read comes late, so the bar stops at full.
        drawBar(row[bar_column_index..options.bar_column_index_end], .{
            .used = if (busy_count) |count| @min(count, busy_count_max orelse count) else null,
            .total = busy_count_max,
        });
        var value_buffer: [value_size_max]u8 = undefined;
        const cpu_text = formatBusyCount(&value_buffer, options.cpu_busy_count);
        drawValue(getServicesField(row, .cpu), cpu_text);
        drawValue(getServicesField(row, .pins), formatQuantity(&value_buffer, .{
            .value = if (options.pin_count) |count| count else null,
            .scale = 0,
            .decimal_count = 0,
            .unit = "",
        }));
        var size_buffer: [format.size_text_size_max]u8 = undefined;
        const used = options.memory_size_used;
        const used_text = if (used) |size| format.formatMemorySize(&size_buffer, size) else null;
        drawValue(getServicesField(row, .used), used_text);
        const cache = options.memory_size_cache;
        const cache_text = if (cache) |size| format.formatMemorySize(&size_buffer, size) else null;
        drawValue(getServicesField(row, .cache), cache_text);
        drawValue(getServicesField(row, .threads), formatQuantity(&value_buffer, .{
            .value = if (options.thread_count) |count| count else null,
            .scale = 0,
            .decimal_count = 0,
            .unit = "",
        }));
    }

    /// This writes the frame into `frame_buffer` and marks its cells sent.
    /// The frame is empty when no cell changed and no clear is needed.
    pub fn writeFrame(screen: *Screen, frame_buffer: *[frame_size_max]u8) []const u8 {
        var writer: std.Io.Writer = .fixed(frame_buffer);
        // Every frame fits, as `frame_size_max` counts every cell at its most bytes.
        screen.writeFrameBytes(&writer) catch unreachable;
        screen.is_clear_needed = false;
        const frame = writer.buffered();
        if (frame.len == sync_start_bytes.len + sync_end_bytes.len) return "";
        return frame;
    }

    fn writeFrameBytes(screen: *Screen, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(screen.area.row_count <= area_row_count_max);
        assert(screen.area.column_count <= area_column_count_max);
        try writer.writeAll(sync_start_bytes);
        if (screen.is_clear_needed) try writer.writeAll(clear_bytes);
        // A cut frame or another program may have moved the cursor or changed the style.
        var state: FrameState = .{ .pen = null, .cursor = null };
        const column_count = screen.area.column_count;
        for (0..screen.area.row_count) |row_index| {
            try writeRowChanges(writer, &state, .{
                .row_index = row_index,
                .cells_sent = screen.cells_sent[row_index][0..column_count],
                .cells_next = screen.cells_next[row_index][0..column_count],
            });
        }
        try writer.writeAll(sync_end_bytes);
    }
};

/// This writes the changed cells of one row and marks them sent.
fn writeRowChanges(writer: *std.Io.Writer, state: *FrameState, options: struct {
    row_index: usize,
    cells_sent: []Cell,
    cells_next: []const Cell,
}) std.Io.Writer.Error!void {
    assert(options.cells_sent.len == options.cells_next.len);
    if (std.mem.eql(Cell, options.cells_sent, options.cells_next)) return;
    for (options.cells_sent, options.cells_next, 0..) |*cell_sent, cell_next, column_index| {
        if (cell_sent.* == cell_next) continue;
        assert(std.unicode.utf8ValidCodepoint(cell_next.character));
        assert(!isControlCharacter(cell_next.character));
        try writeMove(writer, .{
            .cursor = state.cursor,
            .target = .{ .row_index = options.row_index, .column_index = column_index },
        });
        if (state.pen != cell_next.style) {
            try writer.writeAll(style_bytes.get(cell_next.style));
            state.pen = cell_next.style;
        }
        try writer.printUnicodeCodepoint(cell_next.character);
        cell_sent.* = cell_next;
        const is_column_last = column_index + 1 == options.cells_next.len;
        // After the last column, terminals differ on where the cursor goes.
        state.cursor = if (is_column_last) null else .{
            .row_index = options.row_index,
            .column_index = column_index + 1,
        };
    }
}

fn writeMove(writer: *std.Io.Writer, options: struct {
    cursor: ?Position,
    target: Position,
}) std.Io.Writer.Error!void {
    const target = options.target;
    const absolute = .{ target.row_index + 1, target.column_index + 1 };
    const cursor = options.cursor orelse return writer.print(move_format, absolute);
    if (std.meta.eql(cursor, target)) return;
    assert(cursor.row_index <= target.row_index);
    if (cursor.row_index == target.row_index) assert(cursor.column_index < target.column_index);

    var relative_buffer: [move_relative_size_max]u8 = undefined;
    var relative_writer: std.Io.Writer = .fixed(&relative_buffer);
    writeMoveDown(&relative_writer, target.row_index - cursor.row_index) catch unreachable;
    writeMoveAcross(&relative_writer, .{
        .column_index = cursor.column_index,
        .column_index_target = target.column_index,
    }) catch unreachable;
    const relative = relative_writer.buffered();
    if (relative.len < std.fmt.count(move_format, absolute)) {
        try writer.writeAll(relative);
    } else {
        try writer.print(move_format, absolute);
    }
}

const line_feed_count_max = std.fmt.count(move_down_format, .{1}) - 1;

/// A line feed keeps the column, as raw mode turns off `OPOST` (`enterRaw` in `src/terminal.zig`).
fn writeMoveDown(writer: *std.Io.Writer, row_count: usize) std.Io.Writer.Error!void {
    if (row_count <= line_feed_count_max) {
        try writer.splatByteAll('\n', row_count);
    } else {
        try writer.print(move_down_format, .{row_count});
    }
}

const Across = struct { column_index: usize, column_index_target: usize };

fn writeMoveAcross(writer: *std.Io.Writer, options: Across) std.Io.Writer.Error!void {
    const column_index = options.column_index;
    const column_index_target = options.column_index_target;
    switch (std.math.order(column_index_target, column_index)) {
        .eq => {},
        .gt => try writer.print(move_forward_format, .{column_index_target - column_index}),
        .lt => try writeMoveBack(writer, options),
    }
}

fn writeMoveBack(writer: *std.Io.Writer, options: Across) std.Io.Writer.Error!void {
    assert(options.column_index_target < options.column_index);
    const column_index_target = options.column_index_target;
    if (column_index_target == 0) return writer.writeByte('\r');
    const column_count = options.column_index - column_index_target;
    const to_column_size = std.fmt.count(move_to_column_format, .{column_index_target + 1});
    if (to_column_size <= std.fmt.count(move_back_format, .{column_count})) {
        try writer.print(move_to_column_format, .{column_index_target + 1});
    } else {
        try writer.print(move_back_format, .{column_count});
    }
}

/// This is true for a C0 or C1 control character or `DEL`.
fn isControlCharacter(character: u21) bool {
    return character < ' ' or (character >= 0x7F and character <= 0x9F);
}

/// Each supported character occupies one terminal cell.
fn isScreenCharacter(character: u21) bool {
    return switch (character) {
        ' '...'~', '─', '│', '╭', '╮', '╰', '╯', '■', '·', '°', 'µ', '—', '…' => true,
        '\u{2800}'...'\u{28FF}' => true,
        else => false,
    };
}

fn countCells(text: []const u8) usize {
    // Labels are literals or printable input checked by the report producers.
    return std.unicode.utf8CountCodepoints(text) catch unreachable;
}

fn cutCells(text: []const u8, cell_count: usize) []const u8 {
    assert(cell_count <= countCells(text));
    var characters = std.unicode.Utf8View.initUnchecked(text).iterator();
    for (0..cell_count) |_| _ = characters.nextCodepointSlice().?;
    return text[0..characters.i];
}

fn drawRow(cells: []Cell, options: struct { key: []const u8, value: ?[]const u8 }) void {
    drawKey(cells, options.key);
    drawValue(cells[options.key.len + 1 ..], options.value);
}

fn drawChartRow(cells: []Cell, options: struct {
    key: []const u8,
    chart: *const Chart,
    value: ?[]const u8,
}) void {
    const value_cell_index = cells.len - rate_field_cell_count;
    drawKey(cells, options.key);
    drawChart(cells[options.key.len + 1 .. value_cell_index - 1], .{
        .chart = options.chart,
        .point_max_min = 0,
    });
    drawValue(cells[value_cell_index..], options.value);
}

fn drawBarRow(cells: []Cell, options: struct {
    used: ?u64,
    total: ?u64,
    value: ?[]const u8,
    value_field_cell_count: usize,
}) void {
    const value_cell_index = cells.len - options.value_field_cell_count;
    drawBar(cells[0 .. value_cell_index - 1], .{ .used = options.used, .total = options.total });
    drawValue(cells[value_cell_index..], options.value);
}

fn drawKey(cells: []Cell, key: []const u8) void {
    for (cells[0..key.len], key) |*cell, character| {
        assert(std.ascii.isPrint(character));
        cell.* = .{ .character = character, .style = .plain };
    }
}

fn drawValue(cells: []Cell, text: ?[]const u8) void {
    assert(cells.len >= 1);
    const text_known = text orelse "—";
    const text_known_cell_count = countCells(text_known);
    const is_too_wide = text_known_cell_count > cells.len;
    const text_shown = if (is_too_wide) "—" else text_known;
    const text_shown_cell_count = if (is_too_wide) countCells("—") else text_known_cell_count;
    var characters = std.unicode.Utf8View.initUnchecked(text_shown).iterator();
    for (cells[cells.len - text_shown_cell_count ..]) |*cell| {
        const character = characters.nextCodepoint().?;
        assert(isScreenCharacter(character));
        const style: Style = switch (character) {
            '0'...'9', '.' => .cyan,
            '—' => .gray,
            else => .plain,
        };
        cell.* = .{ .character = character, .style = style };
    }
}

fn drawBar(cells: []Cell, options: struct { used: ?u64, total: ?u64 }) void {
    @memset(cells, .{ .character = '■', .style = .gray });
    const used = options.used orelse return;
    const total: u128 = options.total orelse return;
    assert(used <= total);
    if (total == 0) return;
    const used_cell_count = (cells.len * @as(u128, used) + total / 2) / total;
    assert(used_cell_count <= cells.len);
    @memset(cells[0..@intCast(used_cell_count)], .{ .character = '■', .style = .cyan });
}

fn drawChart(cells: []Cell, options: struct { chart: *const Chart, point_max_min: u64 }) void {
    const dot_column_count = braille_column_count * cells.len;
    assert(dot_column_count <= chart_point_count_max);
    const window = options.chart.points[chart_point_count_max - dot_column_count ..];
    // A point from before a CPU went offline can be above `point_max_min`, so the scale grows.
    const point_max = @max(options.point_max_min, calculatePointMax(window));
    @memset(cells, .{ .character = '\u{2800}', .style = .cyan });
    for (window, 0..) |point, dot_column_index| {
        const cell = &cells[dot_column_index / braille_column_count];
        const dots = braille_dots[dot_column_index % braille_column_count];
        cell.character |= dots[calculateDotCount(point, point_max)];
    }
}

fn calculatePointMax(points: []const ?u64) u64 {
    var point_max: u64 = 0;
    for (points) |point| point_max = @max(point_max, point orelse 0);
    return point_max;
}

/// A known zero shows a baseline dot.
fn calculateDotCount(point: ?u64, point_max: u64) u8 {
    comptime assert(braille_dot_count * @as(u128, std.math.maxInt(u64)) <= std.math.maxInt(u128));
    const value = point orelse return 0;
    assert(value <= point_max);
    if (point_max == 0) return 1;
    const dot_count = (braille_dot_count * @as(u128, value) + point_max - 1) / point_max;
    assert(dot_count <= braille_dot_count);
    return @intCast(@max(1, dot_count));
}

fn drawMemoryBar(cells: []Cell, memory: ?Memory) void {
    const known = memory orelse {
        @memset(cells, .{ .character = '■', .style = .gray });
        return;
    };
    const parts = [_]struct { size: u64, style: Style }{
        .{ .size = known.size_used, .style = .cyan },
        .{ .size = known.size_huge, .style = .blue },
        .{ .size = known.size_cache, .style = .teal },
        .{ .size = known.size_free, .style = .gray },
    };
    const size_sum = @as(u128, parts[0].size) + parts[1].size + parts[2].size + parts[3].size;
    assert(size_sum > 0);
    var size_running: u128 = 0;
    var cell_index_start: usize = 0;
    for (parts) |part| {
        size_running += part.size;
        const cell_count_running = (cells.len * size_running + size_sum / 2) / size_sum;
        const cell_index_end: usize = @intCast(cell_count_running);
        const cell: Cell = .{ .character = '■', .style = part.style };
        @memset(cells[cell_index_start..cell_index_end], cell);
        cell_index_start = cell_index_end;
    }
    assert(cell_index_start == cells.len);
}

fn drawLegendEntry(cells: []Cell, options: struct {
    style: Style,
    key: []const u8,
    size: ?u64,
}) void {
    assert(cells.len == legend_entry_cell_count);
    assert(options.key.len <= "cache".len);
    cells[0] = .{ .character = '■', .style = options.style };
    drawKey(cells[countCells("■ ")..], options.key);
    var size_buffer: [format.size_text_size_max]u8 = undefined;
    const value = if (options.size) |size| format.formatMemorySize(&size_buffer, size) else null;
    drawValue(cells[countCells("■ cache")..], value);
}

fn calculateServicesNameFieldCellCount(services: []const Service) usize {
    var cell_count: usize = services_others_name.len;
    for (services) |service| cell_count = @max(cell_count, service.unit.name().len);
    return cell_count;
}

fn calculateServicesCpuTextCellCountMax(
    services: []const Service,
    others_cpu_busy_count: ?u32,
) usize {
    var value_buffer: [value_size_max]u8 = undefined;
    var cell_count = countCells(formatBusyCount(&value_buffer, others_cpu_busy_count) orelse "—");
    for (services) |service| {
        const text = formatBusyCount(&value_buffer, service.cpu_busy_count) orelse "—";
        cell_count = @max(cell_count, countCells(text));
    }
    return cell_count;
}

fn getServicesField(row: []Cell, field: ServicesField) []Cell {
    const field_end = row.len - services_field_end_offsets.get(field);
    return row[field_end - services_field_cell_counts.get(field) .. field_end];
}

fn formatQuantity(value_buffer: *[value_size_max]u8, options: struct {
    value: ?u64,
    scale: u8,
    decimal_count: u8,
    unit: []const u8,
}) ?[]const u8 {
    assert(options.decimal_count <= options.scale);
    assert(options.unit.len <= value_size_max - stdx.format_decimal_size_max);
    const value = options.value orelse return null;
    var decimal_buffer: [stdx.format_decimal_size_max]u8 = undefined;
    const decimal = stdx.formatDecimal(&decimal_buffer, .{
        .value = value / std.math.pow(u64, 10, options.scale - options.decimal_count),
        .scale = options.decimal_count,
    });
    return std.fmt.bufPrint(value_buffer, "{s}{s}", .{ decimal, options.unit }) catch unreachable;
}

fn formatBusyCount(value_buffer: *[value_size_max]u8, busy_count: ?u32) ?[]const u8 {
    return formatQuantity(value_buffer, .{
        .value = if (busy_count) |count| count else null,
        // One busy CPU is 100 percent.
        .scale = busy_count_scale - 2,
        .decimal_count = 1,
        .unit = " %",
    });
}

fn formatServicesTitle(title_buffer: *[services_title_size_max]u8, options: struct {
    shown_count: usize,
    running_count: usize,
}) []const u8 {
    assert(options.shown_count <= options.running_count);
    assert(options.running_count <= service_count);
    if (options.shown_count == options.running_count) return "services";
    return std.fmt.bufPrint(title_buffer, services_title_format, .{
        options.shown_count,
        options.running_count,
    }) catch unreachable;
}

fn formatCounter(value_buffer: *[value_size_max]u8, options: struct {
    count: ?u64,
    increase: ?u64,
}) ?[]const u8 {
    const count = options.count orelse return null;
    if (options.increase) |increase| {
        return std.fmt.bufPrint(value_buffer, "{d} +{d}", .{ count, increase }) catch unreachable;
    }
    return std.fmt.bufPrint(value_buffer, "{d} —", .{count}) catch unreachable;
}

fn formatAge(value_buffer: *[value_size_max]u8, age_ms: ?u64) ?[]const u8 {
    var duration_buffer: [format.duration_text_size_max]u8 = undefined;
    const age_s = (age_ms orelse return null) / std.time.ms_per_s;
    const duration = format.formatDuration(&duration_buffer, age_s);
    return std.fmt.bufPrint(value_buffer, "{s} ago", .{duration}) catch unreachable;
}

fn formatSizePerSecond(value_buffer: *[value_size_max]u8, size: ?u64) ?[]const u8 {
    var size_buffer: [format.size_text_size_max]u8 = undefined;
    const size_text = format.formatSize(&size_buffer, size orelse return null);
    return std.fmt.bufPrint(value_buffer, "{s}/s", .{size_text}) catch unreachable;
}

fn formatLeadsAndStake(value_buffer: *[value_size_max]u8, options: struct {
    lead_percent: ?u64,
    stake_percent: ?u16,
}) ?[]const u8 {
    const lead_percent = options.lead_percent orelse return null;
    const stake_percent = options.stake_percent orelse return null;
    const scale = constants.percent_scale;
    var lead_buffer: [stdx.format_decimal_size_max]u8 = undefined;
    var stake_buffer: [stdx.format_decimal_size_max]u8 = undefined;
    return std.fmt.bufPrint(value_buffer, "{s} % / {s} %", .{
        stdx.formatDecimal(&lead_buffer, .{ .value = lead_percent, .scale = scale }),
        stdx.formatDecimal(&stake_buffer, .{ .value = stake_percent, .scale = scale }),
    }) catch unreachable;
}

fn formatCpuNote(note_buffer: *[note_size_max]u8, cpu: *const Cpu) ?[]const u8 {
    const model = cpu.model orelse return null;
    assert(model.len <= brand_size_max);
    const count = cpu.count orelse return model;
    assert(count <= cpu_count_max);
    return std.fmt.bufPrint(note_buffer, "{s} · {d} cpus", .{ model, count }) catch unreachable;
}

/// The swap unit appears once when both sizes share it.
fn formatSwap(value_buffer: *[value_size_max]u8, memory: ?Memory) ?[]const u8 {
    const known = memory orelse return null;
    const swap_size_used = known.swap_size_used orelse return null;
    if (known.swap_size_total == 0) return null;
    assert(swap_size_used <= known.swap_size_total);
    var used_buffer: [format.size_text_size_max]u8 = undefined;
    var total_buffer: [format.size_text_size_max]u8 = undefined;
    const used_text = format.formatMemorySize(&used_buffer, swap_size_used);
    const total_text = format.formatMemorySize(&total_buffer, known.swap_size_total);
    // Both size formatters place a space before the unit.
    const used_number, const used_unit = std.mem.cutScalar(u8, used_text, ' ').?;
    _, const total_unit = std.mem.cutScalar(u8, total_text, ' ').?;
    const used_shown = if (std.mem.eql(u8, used_unit, total_unit)) used_number else used_text;
    return std.fmt.bufPrint(value_buffer, "swap {s} / {s}", .{
        used_shown,
        total_text,
    }) catch unreachable;
}

/// This is a model of a terminal for tests, which keeps the cells that frames draw.
/// It takes only the bytes a frame may hold and fails the test on any other.
pub const TerminalModel = struct {
    cells: Grid,
    /// These are `null` at each frame start, so a frame cannot depend on the last one.
    pen: ?Style,
    cursor: ?Position,

    comptime {
        assert(@sizeOf(TerminalModel) == 262_176);
    }

    /// This blanks every cell, like a new alternate screen.
    pub fn init(model: *TerminalModel) void {
        for (&model.cells) |*cells| @memset(cells, .blank);
        model.pen = null;
        model.cursor = null;
    }

    /// This draws one whole frame on the cells of `area`.
    pub fn apply(
        model: *TerminalModel,
        frame: []const u8,
        area: Dimensions,
    ) error{TestUnexpectedResult}!void {
        assert(area.row_count <= area_row_count_max);
        assert(area.column_count <= area_column_count_max);
        var bytes = std.mem.cutPrefix(u8, frame, sync_start_bytes) orelse
            return error.TestUnexpectedResult;
        bytes = std.mem.cutSuffix(u8, bytes, sync_end_bytes) orelse
            return error.TestUnexpectedResult;
        model.pen = null;
        model.cursor = null;
        while (bytes.len > 0) {
            const size = switch (bytes[0]) {
                '\x1b' => try model.applySequence(bytes, area),
                '\n', '\r' => try model.applyControl(bytes[0], area),
                else => try model.applyCharacter(bytes, area),
            };
            assert(size > 0);
            assert(size <= bytes.len);
            bytes = bytes[size..];
        }
    }

    /// This applies the escape sequence at the start of `bytes` and returns its size.
    fn applySequence(
        model: *TerminalModel,
        bytes: []const u8,
        area: Dimensions,
    ) error{TestUnexpectedResult}!usize {
        assert(bytes[0] == '\x1b');
        const rest = std.mem.cutPrefix(u8, bytes, "\x1b[") orelse
            return error.TestUnexpectedResult;
        const final_index = std.mem.findNone(u8, rest, "0123456789;") orelse
            return error.TestUnexpectedResult;
        const parameters = rest[0..final_index];
        const sequence = bytes[0 .. "\x1b[".len + final_index + 1];
        switch (rest[final_index]) {
            'm' => model.pen = for (std.enums.values(Style)) |style| {
                if (std.mem.eql(u8, sequence, style_bytes.get(style))) break style;
            } else return error.TestUnexpectedResult,
            'J' => {
                if (!std.mem.eql(u8, parameters, "2")) return error.TestUnexpectedResult;
                if (model.pen != .plain) return error.TestUnexpectedResult;
                for (model.cells[0..area.row_count]) |*cells| {
                    @memset(cells[0..area.column_count], .blank);
                }
            },
            'H' => {
                const row_text, const column_text = std.mem.cutScalar(u8, parameters, ';') orelse
                    return error.TestUnexpectedResult;
                const row = stdx.parseDecimal(row_text) orelse return error.TestUnexpectedResult;
                const column = stdx.parseDecimal(column_text) orelse
                    return error.TestUnexpectedResult;
                if (row < 1 or row > area.row_count) return error.TestUnexpectedResult;
                if (column < 1 or column > area.column_count) return error.TestUnexpectedResult;
                model.cursor = .{ .row_index = row - 1, .column_index = column - 1 };
            },
            'B' => {
                const cursor = model.cursor orelse return error.TestUnexpectedResult;
                assert(cursor.row_index < area.row_count);
                const row_count = try parseMoveNumber(parameters);
                const row_count_below = area.row_count - 1 - cursor.row_index;
                if (row_count > row_count_below) return error.TestUnexpectedResult;
                model.cursor = .{
                    .row_index = cursor.row_index + row_count,
                    .column_index = cursor.column_index,
                };
            },
            'C' => {
                const cursor = model.cursor orelse return error.TestUnexpectedResult;
                assert(cursor.column_index < area.column_count);
                const column_count = try parseMoveNumber(parameters);
                const column_count_right = area.column_count - 1 - cursor.column_index;
                if (column_count > column_count_right) return error.TestUnexpectedResult;
                model.cursor = .{
                    .row_index = cursor.row_index,
                    .column_index = cursor.column_index + column_count,
                };
            },
            'D' => {
                const cursor = model.cursor orelse return error.TestUnexpectedResult;
                const column_count = try parseMoveNumber(parameters);
                if (column_count > cursor.column_index) return error.TestUnexpectedResult;
                model.cursor = .{
                    .row_index = cursor.row_index,
                    .column_index = cursor.column_index - column_count,
                };
            },
            'G' => {
                const cursor = model.cursor orelse return error.TestUnexpectedResult;
                const column = try parseMoveNumber(parameters);
                if (column > area.column_count) return error.TestUnexpectedResult;
                model.cursor = .{ .row_index = cursor.row_index, .column_index = column - 1 };
            },
            else => return error.TestUnexpectedResult,
        }
        return sequence.len;
    }

    /// A frame never sends a move without a number or with 0, so the model refuses both.
    fn parseMoveNumber(parameters: []const u8) error{TestUnexpectedResult}!usize {
        const number = stdx.parseDecimal(parameters) orelse return error.TestUnexpectedResult;
        if (number == 0) return error.TestUnexpectedResult;
        return number;
    }

    fn applyControl(
        model: *TerminalModel,
        control: u8,
        area: Dimensions,
    ) error{TestUnexpectedResult}!usize {
        const cursor = model.cursor orelse return error.TestUnexpectedResult;
        model.cursor = switch (control) {
            '\n' => line_feed: {
                // A line feed on the last row would scroll the screen.
                if (cursor.row_index + 1 == area.row_count) return error.TestUnexpectedResult;
                break :line_feed .{
                    .row_index = cursor.row_index + 1,
                    .column_index = cursor.column_index,
                };
            },
            '\r' => .{ .row_index = cursor.row_index, .column_index = 0 },
            else => unreachable,
        };
        return 1;
    }

    /// This draws the character at the start of `bytes` and returns its size.
    fn applyCharacter(
        model: *TerminalModel,
        bytes: []const u8,
        area: Dimensions,
    ) error{TestUnexpectedResult}!usize {
        const character_size = std.unicode.utf8ByteSequenceLength(bytes[0]) catch
            return error.TestUnexpectedResult;
        if (character_size > bytes.len) return error.TestUnexpectedResult;
        const character = std.unicode.utf8Decode(bytes[0..character_size]) catch
            return error.TestUnexpectedResult;
        if (!isKnownCharacter(character)) return error.TestUnexpectedResult;
        const position = model.cursor orelse return error.TestUnexpectedResult;
        const style = model.pen orelse return error.TestUnexpectedResult;
        model.cells[position.row_index][position.column_index] = .{
            .character = character,
            .style = style,
        };
        // After the last column the cursor waits to wrap, which a frame never uses.
        model.cursor = if (position.column_index + 1 < area.column_count) .{
            .row_index = position.row_index,
            .column_index = position.column_index + 1,
        } else null;
        return character_size;
    }

    /// This is true for a character the model knows a terminal draws in one cell.
    fn isKnownCharacter(character: u21) bool {
        return isScreenCharacter(character) or character == '\u{1D400}';
    }
};

const testing = std.testing;

const dimensions_example: Dimensions = .{ .row_count = 3, .column_count = 4 };

/// This starts a screen and sends its clear, so the next frame holds only the changes.
fn testRedraw(screen: *Screen, frame_buffer: *[frame_size_max]u8, dimensions: Dimensions) void {
    screen.redraw(dimensions);
    const frame = screen.writeFrame(frame_buffer);
    assert(frame.len == sync_start_bytes.len + clear_bytes.len + sync_end_bytes.len);
}

fn buildFrame(comptime changes: []const u8) []const u8 {
    return sync_start_bytes ++ changes ++ sync_end_bytes;
}

const dimensions_min: Dimensions = .{
    .row_count = area_row_count_min,
    .column_count = area_column_count_min,
};

const TiB = stdx.GiB << 10;

fn buildReport() Report {
    var report = std.mem.zeroes(Report);
    report.chain = .{
        .name = .mainnet,
        .block_number = 130_918_158,
        .block_time_ms = 3002,
        .timeout_count = 3912,
        .timeout_count_increase = 7,
        .transactions_per_second = 613,
    };
    report.node = .{
        .role = .full_node,
        .status = .live,
        .version = .{ .major = 0, .minor = 16, .patch = 5 },
        .uptime_us = (21 * std.time.s_per_day + 22 * std.time.s_per_hour) * std.time.us_per_s,
        .block_age_ms = 400,
        .statesync_block_count_remaining = null,
        .block_source_count = 2,
        .vote_count_missed = 1305,
        .vote_count_missed_increase = 0,
        .lead_percent = null,
        .stake_percent = null,
    };
    report.cpu = .{
        .model = "Ryzen 9 9955HX",
        .count = 16,
        .busy_count = 6280,
        .pressure_percent = 0,
        .frequency_ghz = 448,
        .temperature_celsius = 8100,
    };
    report.memory = .{
        .size_total = 30 * stdx.GiB,
        .size_used = 3 * stdx.GiB,
        .size_huge = 8 * stdx.GiB,
        .size_cache = 18 * stdx.GiB,
        .size_free = 1 * stdx.GiB,
        .swap_size_total = 32 * stdx.GiB,
        .swap_size_used = 4 * stdx.GiB,
    };
    report.triedb = .{
        .disk_size_total = 2 * TiB,
        .disk_size_used = 5 * TiB / 4,
        .read_operations_per_second = 300,
        .read_latency_us = 121,
        .write_bytes_per_second = 0,
    };
    report.network = .{
        .interface_name = "enp4s0",
        .in_bytes_per_second = 588 * stdx.KiB,
        .out_bytes_per_second = 616 * stdx.KiB,
        .peer_count_known = 260,
        .packet_count_lost = 1206,
        .packet_count_lost_increase = 0,
    };
    report.services[0..3].* = .{
        .{
            .unit = .monad_execution,
            .cpu_busy_count = 6150,
            .pin_count = 7,
            .memory_size_used = 3 * stdx.GiB / 2,
            .memory_size_cache = 27 * stdx.GiB / 2,
            .thread_count = 14,
        },
        .{
            .unit = .monad_rpc,
            .cpu_busy_count = 85,
            .pin_count = 4,
            .memory_size_used = stdx.GiB / 4,
            .memory_size_cache = 9 * stdx.MiB / 2,
            .thread_count = 19,
        },
        .{
            .unit = .monad_bft,
            .cpu_busy_count = 60,
            .pin_count = 4,
            .memory_size_used = stdx.GiB / 4,
            .memory_size_cache = stdx.GiB,
            .thread_count = 29,
        },
    };
    report.service_count_running = 3;
    report.others = .{
        .cpu_busy_count = 0,
        .memory_size_used = 3 * stdx.GiB / 4,
        .thread_count = 399,
    };
    return report;
}

test "Charts.push" {
    var charts: Charts = .empty;

    charts.push(&buildReport());
    charts.push(&std.mem.zeroes(Report));
    const cases = [_]struct { chart: *const Chart, points: [2]?u64 }{
        .{ .chart = &charts.transactions_per_second, .points = .{ 613, null } },
        .{ .chart = &charts.in_bytes_per_second, .points = .{ 588 * stdx.KiB, null } },
        .{ .chart = &charts.out_bytes_per_second, .points = .{ 616 * stdx.KiB, null } },
        .{ .chart = &charts.busy_count, .points = .{ 6280, null } },
    };
    for (cases) |case| {
        const points = case.chart.points[chart_point_count_max - 2 ..];
        try testing.expectEqualSlices(?u64, &case.points, points);
    }
}

test "Charts.push when the oldest point leaves" {
    var charts: Charts = .empty;
    var report = std.mem.zeroes(Report);
    for (0..chart_point_count_max) |point| {
        report.cpu.busy_count = @intCast(point);
        charts.push(&report);
    }
    try testing.expectEqual(0, charts.busy_count.points[0]);

    report.cpu.busy_count = chart_point_count_max;
    charts.push(&report);
    try testing.expectEqual(1, charts.busy_count.points[0]);
    const point_last = charts.busy_count.points[chart_point_count_max - 1];
    try testing.expectEqual(chart_point_count_max, point_last);
}

test "Screen.redraw" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[1][2] = .{ .character = 'x', .style = .cyan };
    _ = screen.writeFrame(&frame_buffer);

    screen.redraw(dimensions_example);
    try testing.expect(screen.is_clear_needed);
    const cells_blank: [dimensions_example.column_count]Cell = @splat(.blank);
    for (0..dimensions_example.row_count) |row_index| {
        const cells_sent = screen.cells_sent[row_index][0..dimensions_example.column_count];
        const cells_next = screen.cells_next[row_index][0..dimensions_example.column_count];
        try testing.expectEqualSlices(Cell, &cells_blank, cells_sent);
        try testing.expectEqualSlices(Cell, &cells_blank, cells_next);
    }
}

test "Screen.redraw when the area is cut to the grids" {
    const cases = [_]struct { dimensions: Dimensions, area: Dimensions }{
        .{
            .dimensions = .{ .row_count = 0, .column_count = 0 },
            .area = .{ .row_count = 0, .column_count = 0 },
        },
        .{
            .dimensions = .{ .row_count = 24, .column_count = 80 },
            .area = .{ .row_count = 24, .column_count = 80 },
        },
        .{
            .dimensions = .{ .row_count = 128, .column_count = 512 },
            .area = .{ .row_count = 128, .column_count = 512 },
        },
        .{
            .dimensions = .{ .row_count = 129, .column_count = 512 },
            .area = .{ .row_count = 128, .column_count = 512 },
        },
        .{
            .dimensions = .{ .row_count = 128, .column_count = 513 },
            .area = .{ .row_count = 128, .column_count = 512 },
        },
    };
    var screen: Screen = undefined;
    for (cases) |case| {
        screen.redraw(case.dimensions);
        try testing.expectEqual(case.area, screen.area);
    }
}

/// This is the frame of the size message at 78 x 20.
/// A plain space is not sent, as it equals a blank cell.
const size_message_frame_example = buildFrame(clear_bytes ++
    "\x1b[10;26H\x1b[0mTerminal\x1b[1Ctoo\x1b[1Csmall:\x1b[1C\x1b[0;96m78 x 20" ++
    "\n\x1b[29G\x1b[0mNeeds\x1b[1Cat\x1b[1Cleast\x1b[1C80\x1b[1Cx\x1b[1C24");

test "Screen.drawSizeMessage" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(.{ .row_count = 20, .column_count = 78 });

    try testing.expect(screen.drawSizeMessage());
    try testing.expectEqualStrings(size_message_frame_example, screen.writeFrame(&frame_buffer));
}

test "Screen.drawSizeMessage when the terminal fits" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    for ([_]Dimensions{
        .{ .row_count = area_row_count_min, .column_count = area_column_count_min },
        .{ .row_count = area_row_count_max, .column_count = area_column_count_max },
    }) |dimensions| {
        screen.redraw(dimensions);

        try testing.expect(!screen.drawSizeMessage());
        try testing.expectEqualStrings(buildFrame(clear_bytes), screen.writeFrame(&frame_buffer));
    }
}

fn testDrawSizeMessage(
    screen: *Screen,
    frame_buffer: *[frame_size_max]u8,
    model: *TerminalModel,
    dimensions: Dimensions,
) !void {
    screen.redraw(dimensions);
    try testing.expect(screen.drawSizeMessage());
    model.init();
    try model.apply(screen.writeFrame(frame_buffer), screen.area);
}

/// This fails the test unless the model shows `text` in `style` from a cell to the right.
fn expectText(model: *const TerminalModel, options: struct {
    row_index: usize,
    column_index: usize,
    text: []const u8,
    style: Style,
}) !void {
    const cells = model.cells[options.row_index][options.column_index..][0..options.text.len];
    for (cells, options.text) |cell, character| {
        const cell_expected: Cell = .{ .character = character, .style = options.style };
        try testing.expectEqual(cell_expected, cell);
    }
}

test "Screen.drawSizeMessage when the terminal is too small" {
    const cases = [_]struct {
        dimensions: Dimensions,
        dimensions_text: []const u8,
        row_index: usize,
        dimensions_line_column_index: usize,
        limit_line_column_index: usize,
    }{
        .{
            .dimensions = .{ .row_count = 24, .column_count = 79 },
            .dimensions_text = "79 x 24",
            .row_index = 11,
            .dimensions_line_column_index = 26,
            .limit_line_column_index = 28,
        },
        .{
            .dimensions = .{ .row_count = 23, .column_count = 80 },
            .dimensions_text = "80 x 23",
            .row_index = 10,
            .dimensions_line_column_index = 26,
            .limit_line_column_index = 29,
        },
    };
    const dimensions_label = "Terminal too small: ";
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        try testDrawSizeMessage(&screen, &frame_buffer, &model, case.dimensions);

        try expectText(&model, .{
            .row_index = case.row_index,
            .column_index = case.dimensions_line_column_index,
            .text = dimensions_label,
            .style = .plain,
        });
        try expectText(&model, .{
            .row_index = case.row_index,
            .column_index = case.dimensions_line_column_index + dimensions_label.len,
            .text = case.dimensions_text,
            .style = .cyan,
        });
        try expectText(&model, .{
            .row_index = case.row_index + 1,
            .column_index = case.limit_line_column_index,
            .text = "Needs at least 80 x 24",
            .style = .plain,
        });
    }
}

test "Screen.drawSizeMessage when the terminal is too large" {
    const cases = [_]struct { dimensions: Dimensions, dimensions_text: []const u8 }{
        .{
            .dimensions = .{ .row_count = 128, .column_count = 513 },
            .dimensions_text = "513 x 128",
        },
        .{
            .dimensions = .{ .row_count = 129, .column_count = 512 },
            .dimensions_text = "512 x 129",
        },
    };
    const dimensions_label = "Terminal too large: ";
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        try testDrawSizeMessage(&screen, &frame_buffer, &model, case.dimensions);

        try expectText(&model, .{
            .row_index = 0,
            .column_index = 0,
            .text = dimensions_label,
            .style = .plain,
        });
        try expectText(&model, .{
            .row_index = 0,
            .column_index = dimensions_label.len,
            .text = case.dimensions_text,
            .style = .cyan,
        });
        try expectText(&model, .{
            .row_index = 1,
            .column_index = 0,
            .text = "Needs at most 512 x 128",
            .style = .plain,
        });
    }
}

test "Screen.drawSizeMessage when one axis is too small and the other too large" {
    const cases = [_]struct {
        dimensions: Dimensions,
        dimensions_text: []const u8,
        row_index: usize,
        dimensions_line_column_index: usize,
        limit_line_column_index: usize,
    }{
        .{
            .dimensions = .{ .row_count = 20, .column_count = 600 },
            .dimensions_text = "600 x 20",
            .row_index = 9,
            .dimensions_line_column_index = 242,
            .limit_line_column_index = 245,
        },
        .{
            .dimensions = .{ .row_count = 129, .column_count = 79 },
            .dimensions_text = "79 x 129",
            .row_index = 63,
            .dimensions_line_column_index = 25,
            .limit_line_column_index = 28,
        },
    };
    const dimensions_label = "Terminal too small: ";
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        try testDrawSizeMessage(&screen, &frame_buffer, &model, case.dimensions);

        try expectText(&model, .{
            .row_index = case.row_index,
            .column_index = case.dimensions_line_column_index,
            .text = dimensions_label,
            .style = .plain,
        });
        try expectText(&model, .{
            .row_index = case.row_index,
            .column_index = case.dimensions_line_column_index + dimensions_label.len,
            .text = case.dimensions_text,
            .style = .cyan,
        });
        try expectText(&model, .{
            .row_index = case.row_index + 1,
            .column_index = case.limit_line_column_index,
            .text = "Needs at least 80 x 24",
            .style = .plain,
        });
    }
}

test "Screen.drawSizeMessage when the message is cut" {
    const cases = [_]struct { dimensions: Dimensions, frame: []const u8 }{
        .{
            .dimensions = .{ .row_count = 2, .column_count = 24 },
            .frame = buildFrame(clear_bytes ++
                "\x1b[1;1H\x1b[0mTerminal\x1b[1Ctoo\x1b[1Csmall:\x1b[1C\x1b[0;96m24 x" ++
                "\x1b[2;2H\x1b[0mNeeds\x1b[1Cat\x1b[1Cleast\x1b[1C80\x1b[1Cx\x1b[1C24"),
        },
        .{
            .dimensions = .{ .row_count = 2, .column_count = 10 },
            .frame = buildFrame(clear_bytes ++
                "\x1b[1;1H\x1b[0mTerminal\x1b[1Ct\x1b[2;1HNeeds\x1b[1Cat\x1b[1Cl"),
        },
        .{
            .dimensions = .{ .row_count = 1, .column_count = 30 },
            .frame = buildFrame(clear_bytes ++
                "\x1b[1;3H\x1b[0mTerminal\x1b[1Ctoo\x1b[1Csmall:\x1b[1C\x1b[0;96m30 x 1"),
        },
        .{
            .dimensions = .{ .row_count = 0, .column_count = 0 },
            .frame = buildFrame(clear_bytes),
        },
    };
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    for (cases) |case| {
        screen.redraw(case.dimensions);

        try testing.expect(screen.drawSizeMessage());
        try testing.expectEqualStrings(case.frame, screen.writeFrame(&frame_buffer));
    }
}

test "Screen.drawSizeMessage when the area is one cell" {
    const cell_outside: Cell = .{ .character = 'x', .style = .cyan };
    var screen: Screen = undefined;
    screen.redraw(.{ .row_count = 1, .column_count = 1 });
    screen.cells_next[0][1] = cell_outside;
    screen.cells_next[1][0] = cell_outside;

    try testing.expect(screen.drawSizeMessage());
    try testing.expectEqual(cell_outside, screen.cells_next[0][1]);
    try testing.expectEqual(cell_outside, screen.cells_next[1][0]);
}

test "Screen.drawSizeMessage when the terminal is resized" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(.{ .row_count = 10, .column_count = 70 });
    _ = screen.drawSizeMessage();
    _ = screen.writeFrame(&frame_buffer);
    screen.redraw(.{ .row_count = 20, .column_count = 78 });

    try testing.expect(screen.drawSizeMessage());
    try testing.expectEqualStrings(size_message_frame_example, screen.writeFrame(&frame_buffer));
}

test "Screen.drawSizeMessage when the dimensions are largest" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;

    try testDrawSizeMessage(&screen, &frame_buffer, &model, .{
        .row_count = std.math.maxInt(u16),
        .column_count = std.math.maxInt(u16),
    });
    try expectText(&model, .{
        .row_index = 0,
        .column_index = "Terminal too large: ".len,
        .text = "65535 x 65535",
        .style = .cyan,
    });
}

/// Tidy rejects literal U+2800.
fn buildBlankChart(comptime cell_count: usize) []const u8 {
    var text: []const u8 = "";
    for (0..cell_count) |_| text = text ++ "\u{2800}";
    return text;
}

fn testDrawBoxes(
    model: *TerminalModel,
    dimensions: Dimensions,
    report: *const Report,
    charts: *const Charts,
) !void {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(dimensions);
    screen.drawBoxes(report, charts);
    model.init();
    try model.apply(screen.writeFrame(&frame_buffer), screen.area);
}

/// Each letter of `styles` is the first letter of a cell's style, like `c` for cyan.
fn expectCells(model: *const TerminalModel, options: struct {
    row_index: usize,
    column_index: usize,
    text: []const u8,
    styles: ?[]const u8,
}) !void {
    const cell_count = countCells(options.text);
    if (options.styles) |styles| try testing.expectEqual(cell_count, styles.len);
    const cells = model.cells[options.row_index][options.column_index..][0..cell_count];
    var characters = std.unicode.Utf8View.initUnchecked(options.text).iterator();
    for (cells, 0..) |cell, cell_index| {
        try testing.expectEqual(characters.nextCodepoint().?, cell.character);
        const styles = options.styles orelse continue;
        try testing.expectEqual(styles[cell_index], @tagName(cell.style)[0]);
    }
}

test "Screen.drawBoxes" {
    const chart_tx = comptime buildBlankChart(21) ++ "\u{28B8}";
    const chart_cpu = comptime buildBlankChart(35) ++ "\u{28E4}";
    const chart_in = comptime buildBlankChart(20) ++ "\u{28F8}";
    const chart_out = comptime buildBlankChart(20) ++ "\u{28FC}";
    const rows = comptime [_][]const u8{
        "╭─ chain ──────────────────── mainnet ─╮╭─ full node ────────── monad v0.16.5 ─╮",
        "│ block number               130918158 ││ last block                   0 s ago │",
        "│ block time                    300 ms ││ block sources                      2 │",
        "│ timeouts                     3912 +7 ││ missed votes                 1305 +0 │",
        "│ tx " ++ chart_tx ++ "    61.3 /s ││ uptime                       21d 22h │",
        "╰──────────────────────────────────────╯╰──────────────────────────────────────╯",
        "╭─ cpu ───── Ryzen 9 9955HX · 16 cpus ─╮╭─ memory ────────────────── 30.0 GiB ─╮",
        "│ ■■■■■■■■■■■■■■■■■■■■■■■■■■   628.0 % ││ ■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■ │",
        "│ pressure                       0.0 % ││ ■ used   3.00 GiB  ■ cache  18.0 GiB │",
        "│ 4.48 GHz                     81.0 °C ││ ■ huge   8.00 GiB  ■ free   1.00 GiB │",
        "│ " ++ chart_cpu ++ " ││ ■■■■■■■■■■■     swap 4.00 / 32.0 GiB │",
        "╰──────────────────────────────────────╯╰──────────────────────────────────────╯",
        "╭─ triedb ────────────────── 2.00 TiB ─╮╭─ network ─────────────────── enp4s0 ─╮",
        "│ ■■■■■■■■■■■■■■■■■■■■■■■■■■  1.25 TiB ││ in  " ++ chart_in ++ "  588 KiB/s │",
        "│ read operations               300 /s ││ out " ++ chart_out ++ "  616 KiB/s │",
        "│ read latency                  121 µs ││ known peers                      260 │",
        "│ write throughput               0 B/s ││ lost packets                 1206 +0 │",
        "╰──────────────────────────────────────╯╰──────────────────────────────────────╯",
        "╭─ services ────────────────────── cpu ── pins ──── used ─── cache ── threads ─╮",
        "│ monad-execution ■■■■■■■■■■■  615.0 %       7  1.50 GiB  13.5 GiB         14  │",
        "│ monad-rpc       ■■■■■■■■■■■    8.5 %       4  0.25 GiB  4.50 MiB         19  │",
        "│ monad-bft       ■■■■■■■■■■■    6.0 %       4  0.25 GiB  1.00 GiB         29  │",
        "│ others          ■■■■■■■■■■■    0.0 %       —  0.75 GiB         —        399  │",
        "╰──────────────────────────────────────────────────────────────────────────────╯",
    };
    const rows_styles = [_][]const u8{
        "ggcccccccggggggggggggggggggggcccccccccggggcccccccccccggggggggggcccccccccccccccgg",
        "gppppppppppppppppppppppppppppcccccccccpggppppppppppppppppppppppppppppppcpppppppg",
        "gpppppppppppppppppppppppppppppppcccppppggppppppppppppppppppppppppppppppppppppcpg",
        "gppppppppppppppppppppppppppppppccccppcpggppppppppppppppppppppppppppppppccccppcpg",
        "gppppccccccccccccccccccccccppppccccppppggppppppppppppppppppppppppppppppccppccppg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
        "ggcccccgggggccccccccccccccccccccccccccggggccccccccggggggggggggggggggccccccccccgg",
        "gpccccccccccggggggggggggggggpppcccccpppggpccccbbbbbbbbbttttttttttttttttttttttgpg",
        "gppppppppppppppppppppppppppppppppcccpppggpcppppppppccccpppppptppppppppccccpppppg",
        "gpccccpppppppppppppppppppppppppccccppppggpbppppppppccccppppppgppppppppccccpppppg",
        "gpccccccccccccccccccccccccccccccccccccpggpcggggggggggppppppppppccccpppccccpppppg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
        "ggccccccccggggggggggggggggggccccccccccggggcccccccccgggggggggggggggggggccccccccgg",
        "gpccccccccccccccccggggggggggppccccpppppggpppppcccccccccccccccccccccppcccpppppppg",
        "gpppppppppppppppppppppppppppppppcccppppggpppppcccccccccccccccccccccppcccpppppppg",
        "gpppppppppppppppppppppppppppppppcccppppggppppppppppppppppppppppppppppppppppcccpg",
        "gppppppppppppppppppppppppppppppppcpppppggppppppppppppppppppppppppppppppccccppcpg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
        "ggccccccccccggggggggggggggggggggggcccccggccccccggggccccccgggcccccccggcccccccccgg",
        "gpppppppppppppppppccccccccccgppcccccpppppppppcppccccppppppccccpppppppppppppccppg",
        "gpppppppppppppppppgggggggggggppppcccpppppppppcppccccppppppccccpppppppppppppccppg",
        "gpppppppppppppppppgggggggggggppppcccpppppppppcppccccppppppccccpppppppppppppccppg",
        "gpggggggppppppppppgggggggggggppppcccpppppppppgppccccpppppppppppppgppppppppcccppg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
    };
    comptime assert(rows.len == area_row_count_min);
    comptime assert(rows_styles.len == area_row_count_min);
    const report = buildReport();
    var report_first = buildReport();
    report_first.chain.?.transactions_per_second = null;
    report_first.network.in_bytes_per_second = 0;
    report_first.network.out_bytes_per_second = 308 * stdx.KiB;
    report_first.cpu.busy_count = 4710;
    var charts: Charts = .empty;
    charts.push(&report_first);
    charts.push(&report);
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &charts);
    for (rows, rows_styles, 0..) |row_text, row_styles, row_index| {
        try expectCells(&model, .{
            .row_index = row_index,
            .column_index = 0,
            .text = row_text,
            .styles = row_styles,
        });
    }
}

test "Screen.drawBoxes when the area is one column wider" {
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, .{ .row_count = 24, .column_count = 81 }, &buildReport(), &.empty);
    try expectCells(&model, .{ .row_index = 0, .column_index = 39, .text = "╮╭", .styles = "gg" });
    try expectCells(&model, .{ .row_index = 0, .column_index = 80, .text = "╮", .styles = "g" });
    try expectCells(&model, .{ .row_index = 1, .column_index = 80, .text = "│", .styles = "g" });
    try expectCells(&model, .{
        .row_index = 19,
        .column_index = 18,
        .text = "■■■■■■■■■■■■  615.0 %",
        .styles = "cccccccccccgppcccccpp",
    });
}

test "Screen.drawBoxes when the area is one row taller" {
    const rows = [_][]const u8{
        "│ others          ■■■■■■■■■■■    0.0 %       —  0.75 GiB         —        399  │",
        "│                                                                              │",
        "╰──────────────────────────────────────────────────────────────────────────────╯",
    };
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, .{ .row_count = 25, .column_count = 80 }, &buildReport(), &.empty);
    for (rows, 22..) |row_text, row_index| {
        try expectCells(&model, .{
            .row_index = row_index,
            .column_index = 0,
            .text = row_text,
            .styles = null,
        });
    }
}

test "Screen.drawBoxes when the area is largest" {
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, .{ .row_count = 128, .column_count = 512 }, &buildReport(), &.empty);
    try expectCells(&model, .{ .row_index = 0, .column_index = 255, .text = "╮╭", .styles = "gg" });
    try expectCells(&model, .{ .row_index = 0, .column_index = 511, .text = "╮", .styles = "g" });
    try expectCells(&model, .{ .row_index = 17, .column_index = 511, .text = "╯", .styles = "g" });
    try expectCells(&model, .{
        .row_index = 18,
        .column_index = 499,
        .text = "── threads ─╮",
        .styles = "ggcccccccccgg",
    });
    try expectCells(&model, .{
        .row_index = 19,
        .column_index = 505,
        .text = "  14  │",
        .styles = "ppccppg",
    });
    try expectCells(&model, .{
        .row_index = 127,
        .column_index = 510,
        .text = "─╯",
        .styles = "gg",
    });
}

test "Screen.drawBoxes when the role is validator" {
    var report = buildReport();
    report.node.?.role = .validator;
    report.node.?.block_source_count = null;
    report.node.?.lead_percent = 120;
    report.node.?.stake_percent = 125;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    const title = "╭─ validator ──";
    try expectCells(&model, .{ .row_index = 0, .column_index = 40, .text = title, .styles = null });
    const row_text = "│ leads / stake        1.20 % / 1.25 % │";
    try expectCells(&model, .{
        .row_index = 2,
        .column_index = 40,
        .text = row_text,
        .styles = null,
    });
}

test "Screen.drawBoxes when a validator share is unknown" {
    const cases = [_]struct { lead_percent: ?u64, stake_percent: ?u16 }{
        .{ .lead_percent = null, .stake_percent = 125 },
        .{ .lead_percent = 120, .stake_percent = null },
    };
    var report = buildReport();
    report.node.?.role = .validator;
    report.node.?.block_source_count = null;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.node.?.lead_percent = case.lead_percent;
        report.node.?.stake_percent = case.stake_percent;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 2,
            .column_index = 40,
            .text = "│ leads / stake                      — │",
            .styles = "gppppppppppppppppppppppppppppppppppppgpg",
        });
    }
}

test "Screen.drawBoxes when the role is unknown" {
    const rows = [_][]const u8{
        "╭─ node ─────────────── monad v0.16.5 ─╮",
        "│ last block                         — │",
        "│ block sources                      — │",
        "│ missed votes                 1305 +0 │",
        "│ uptime                       21d 22h │",
    };
    var report = buildReport();
    report.node.?.role = null;
    report.node.?.status = .statesync;
    report.node.?.block_age_ms = null;
    report.node.?.block_source_count = null;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    for (rows, 0..) |row_text, row_index| {
        try expectCells(&model, .{
            .row_index = row_index,
            .column_index = 40,
            .text = row_text,
            .styles = null,
        });
    }
}

test "Screen.drawBoxes when nothing is known" {
    const chart_tx = comptime buildBlankChart(22);
    const chart_cpu = comptime buildBlankChart(36);
    const chart_network = comptime buildBlankChart(21);
    const rows = comptime [_][]const u8{
        "╭─ chain ──────────────────────────────╮╭─ node ───────────────────────────────╮",
        "│ block number                       — ││ last block                         — │",
        "│ block time                         — ││ block sources                      — │",
        "│ timeouts                           — ││ missed votes                       — │",
        "│ tx " ++ chart_tx ++ "          — ││ uptime                             — │",
        "╰──────────────────────────────────────╯╰──────────────────────────────────────╯",
        "╭─ cpu ────────────────────────────────╮╭─ memory ─────────────────────────────╮",
        "│ ■■■■■■■■■■■■■■■■■■■■■■■■■■         — ││ ■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■ │",
        "│ pressure                           — ││ ■ used          —  ■ cache         — │",
        "│ —                                  — ││ ■ huge          —  ■ free          — │",
        "│ " ++ chart_cpu ++ " ││ ■■■■■■■■■■■                   swap — │",
        "╰──────────────────────────────────────╯╰──────────────────────────────────────╯",
        "╭─ triedb ─────────────────────────────╮╭─ network ────────────────────────────╮",
        "│ ■■■■■■■■■■■■■■■■■■■■■■■■■■         — ││ in  " ++ chart_network ++ "          — │",
        "│ read operations                    — ││ out " ++ chart_network ++ "          — │",
        "│ read latency                       — ││ known peers                        — │",
        "│ write throughput                   — ││ lost packets                       — │",
        "╰──────────────────────────────────────╯╰──────────────────────────────────────╯",
        "╭─ services ────────────────────── cpu ── pins ──── used ─── cache ── threads ─╮",
        "│ others ■■■■■■■■■■■■■■■■■■■■        —       —         —         —          —  │",
        "│                                                                              │",
        "│                                                                              │",
        "│                                                                              │",
        "╰──────────────────────────────────────────────────────────────────────────────╯",
    };
    const rows_styles = [_][]const u8{
        "ggcccccccgggggggggggggggggggggggggggggggggccccccgggggggggggggggggggggggggggggggg",
        "gppppppppppppppppppppppppppppppppppppgpggppppppppppppppppppppppppppppppppppppgpg",
        "gppppppppppppppppppppppppppppppppppppgpggppppppppppppppppppppppppppppppppppppgpg",
        "gppppppppppppppppppppppppppppppppppppgpggppppppppppppppppppppppppppppppppppppgpg",
        "gppppccccccccccccccccccccccppppppppppgpggppppppppppppppppppppppppppppppppppppgpg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
        "ggcccccgggggggggggggggggggggggggggggggggggccccccccgggggggggggggggggggggggggggggg",
        "gpggggggggggggggggggggggggggpppppppppgpggpggggggggggggggggggggggggggggggggggggpg",
        "gppppppppppppppppppppppppppppppppppppgpggpcpppppppppppppppgpptpppppppppppppppgpg",
        "gpgppppppppppppppppppppppppppppppppppgpggpbpppppppppppppppgppgpppppppppppppppgpg",
        "gpccccccccccccccccccccccccccccccccccccpggpgggggggggggppppppppppppppppppppppppgpg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
        "ggccccccccggggggggggggggggggggggggggggggggcccccccccggggggggggggggggggggggggggggg",
        "gpggggggggggggggggggggggggggpppppppppgpggpppppcccccccccccccccccccccppppppppppgpg",
        "gppppppppppppppppppppppppppppppppppppgpggpppppcccccccccccccccccccccppppppppppgpg",
        "gppppppppppppppppppppppppppppppppppppgpggppppppppppppppppppppppppppppppppppppgpg",
        "gppppppppppppppppppppppppppppppppppppgpggppppppppppppppppppppppppppppppppppppgpg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
        "ggccccccccccggggggggggggggggggggggcccccggccccccggggccccccgggcccccccggcccccccccgg",
        "gpggggggpggggggggggggggggggggppppppppgpppppppgpppppppppgpppppppppgppppppppppgppg",
        "gppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppg",
        "gppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppg",
        "gppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppg",
        "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg",
    };
    comptime assert(rows.len == area_row_count_min);
    comptime assert(rows_styles.len == area_row_count_min);
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &std.mem.zeroes(Report), &.empty);
    for (rows, rows_styles, 0..) |row_text, row_styles, row_index| {
        try expectCells(&model, .{
            .row_index = row_index,
            .column_index = 0,
            .text = row_text,
            .styles = row_styles,
        });
    }
}

test "Screen.drawBoxes when a cpu clock reading is unknown" {
    const cases = [_]struct {
        frequency_ghz: ?u32,
        temperature_celsius: ?u32,
        row_text: []const u8,
    }{
        .{
            .frequency_ghz = null,
            .temperature_celsius = 8100,
            .row_text = "│ —                            81.0 °C │",
        },
        .{
            .frequency_ghz = 448,
            .temperature_celsius = null,
            .row_text = "│ 4.48 GHz                           — │",
        },
    };
    var report = buildReport();
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.cpu.frequency_ghz = case.frequency_ghz;
        report.cpu.temperature_celsius = case.temperature_celsius;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 9,
            .column_index = 0,
            .text = case.row_text,
            .styles = null,
        });
    }
}

test "Screen.drawBoxes when a value gets shorter" {
    var report = buildReport();
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    model.init();
    screen.redraw(dimensions_min);
    screen.drawBoxes(&report, &.empty);
    try model.apply(screen.writeFrame(&frame_buffer), screen.area);

    report.chain.?.block_number = 99;
    screen.drawBoxes(&report, &.empty);
    try model.apply(screen.writeFrame(&frame_buffer), screen.area);
    const row_text = "│ block number                      99 │";
    try expectCells(&model, .{
        .row_index = 1,
        .column_index = 0,
        .text = row_text,
        .styles = null,
    });
}

test "Screen.drawBoxes when nothing changes" {
    const report = buildReport();
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(dimensions_min);
    screen.drawBoxes(&report, &.empty);
    _ = screen.writeFrame(&frame_buffer);

    screen.drawBoxes(&report, &.empty);
    try testing.expectEqualStrings("", screen.writeFrame(&frame_buffer));
}

test "Screen.drawBoxes when a value changes" {
    const cases = [_]struct {
        dimensions: Dimensions,
        frame_first_size: usize,
        frame_next: []const u8,
    }{
        .{
            .dimensions = dimensions_min,
            .frame_first_size = 4910,
            .frame_next = buildFrame("\x1b[4;35H\x1b[0;96m3\x1b[2C1"),
        },
        .{
            .dimensions = .{ .row_count = 128, .column_count = 512 },
            .frame_first_size = 27_683,
            .frame_next = buildFrame("\x1b[4;251H\x1b[0;96m3\x1b[2C1"),
        },
    };
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    for (cases) |case| {
        var report = buildReport();
        testRedraw(&screen, &frame_buffer, case.dimensions);
        screen.drawBoxes(&report, &.empty);
        try testing.expectEqual(case.frame_first_size, screen.writeFrame(&frame_buffer).len);

        report.chain.?.timeout_count = 3913;
        report.chain.?.timeout_count_increase = 1;
        screen.drawBoxes(&report, &.empty);
        try testing.expectEqualStrings(case.frame_next, screen.writeFrame(&frame_buffer));
    }
}

test "Screen.drawBoxes when the area changes" {
    const report = buildReport();
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    model.init();
    screen.redraw(.{ .row_count = 40, .column_count = 120 });
    screen.drawBoxes(&report, &.empty);
    try model.apply(screen.writeFrame(&frame_buffer), screen.area);
    var model_fresh: TerminalModel = undefined;
    try testDrawBoxes(&model_fresh, dimensions_min, &report, &.empty);

    screen.redraw(dimensions_min);
    screen.drawBoxes(&report, &.empty);
    try model.apply(screen.writeFrame(&frame_buffer), screen.area);
    for (0..area_row_count_min) |row_index| {
        const cells = model.cells[row_index][0..area_column_count_min];
        const cells_fresh = model_fresh.cells[row_index][0..area_column_count_min];
        try testing.expectEqualSlices(Cell, cells_fresh, cells);
    }
}

test "Screen.drawBoxes when a value is too wide" {
    const cases = [_]struct { increase: u64, row_text: []const u8, styles: []const u8 }{
        .{
            .increase = 1_000_000_000_000,
            .row_text = "│ timeouts 999999999999 +1000000000000 │",
            .styles = "gppppppppppccccccccccccppcccccccccccccpg",
        },
        .{
            .increase = 10_000_000_000_000,
            .row_text = "│ timeouts                           — │",
            .styles = "gppppppppppppppppppppppppppppppppppppgpg",
        },
    };
    var report = buildReport();
    report.chain.?.timeout_count = 999_999_999_999;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.chain.?.timeout_count_increase = case.increase;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 3,
            .column_index = 0,
            .text = case.row_text,
            .styles = case.styles,
        });
    }
}

test "Screen.drawBoxes when an increase is unknown" {
    var report = buildReport();
    report.chain.?.timeout_count_increase = null;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 3,
        .column_index = 32,
        .text = "3912 —",
        .styles = "ccccpg",
    });
}

test "Screen.drawBoxes when the cpu count is unknown" {
    var report = buildReport();
    report.cpu.count = null;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    const title = "╭─ cpu ─────────────── Ryzen 9 9955HX ─╮";
    try expectCells(&model, .{ .row_index = 6, .column_index = 0, .text = title, .styles = null });
}

test "Screen.drawBoxes when a note is cut" {
    const cases = [_]struct { model: []const u8, note: []const u8 }{
        .{ .model = "Threadripper PRO 7", .note = "─ Threadripper PRO 7 · 16 cpus ─╮" },
        .{ .model = "Threadripper PRO 79", .note = "─ Threadripper PRO 79 · 16 cp… ─╮" },
    };
    var report = buildReport();
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.cpu.model = case.model;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 6,
            .column_index = 7,
            .text = case.note,
            .styles = null,
        });
    }
}

test "Screen.drawBoxes when all CPUs are busy" {
    var report = buildReport();
    report.cpu.count = cpu_count_max;
    report.cpu.busy_count = cpu_count_max * 1000;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 7,
        .column_index = 2,
        .text = "■■■■■■■■■■■■■■■■■■■■■■■■■■ 12800.0 %",
        .styles = "ccccccccccccccccccccccccccpcccccccpp",
    });
}

test "Screen.drawBoxes when a bar is at half a cell" {
    const cases = [_]struct { used: u64, styles: []const u8 }{
        .{ .used = 1, .styles = "gggggggggggggggggggggggggg" },
        .{ .used = 2, .styles = "cggggggggggggggggggggggggg" },
        .{ .used = 101, .styles = "cccccccccccccccccccccccccg" },
        .{ .used = 102, .styles = "cccccccccccccccccccccccccc" },
    };
    var report = buildReport();
    report.triedb.disk_size_total = 104 * stdx.MiB;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.triedb.disk_size_used = case.used * stdx.MiB;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 13,
            .column_index = 2,
            .text = "■■■■■■■■■■■■■■■■■■■■■■■■■■",
            .styles = case.styles,
        });
    }
}

test "Screen.drawBoxes when a bar total is unknown" {
    var report = buildReport();
    report.triedb.disk_size_total = null;
    report.triedb.disk_size_used = 5 * stdx.MiB;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 13,
        .column_index = 2,
        .text = "■■■■■■■■■■■■■■■■■■■■■■■■■■  5.00 MiB",
        .styles = "ggggggggggggggggggggggggggppccccpppp",
    });
}

test "Screen.drawBoxes when the memory parts add past the total" {
    var report = buildReport();
    report.memory = .{
        .size_total = 16 * stdx.GiB,
        .size_used = 0,
        .size_huge = 8 * stdx.GiB,
        .size_cache = 8 * stdx.GiB,
        .size_free = 8 * stdx.GiB,
        .swap_size_total = 0,
        .swap_size_used = 0,
    };
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 7,
        .column_index = 42,
        .text = "■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■",
        .styles = "bbbbbbbbbbbbttttttttttttgggggggggggg",
    });
}

test "Screen.drawBoxes when a memory boundary is at half a cell" {
    const cases = [_]struct {
        used: u64,
        huge: u64,
        free: u64,
        styles: []const u8,
    }{
        .{
            .used = 1,
            .huge = 0,
            .free = 72,
            .styles = "gggggggggggggggggggggggggggggggggggg",
        },
        .{
            .used = 1,
            .huge = 0,
            .free = 71,
            .styles = "cggggggggggggggggggggggggggggggggggg",
        },
        .{
            .used = 1,
            .huge = 1,
            .free = 94,
            .styles = "bggggggggggggggggggggggggggggggggggg",
        },
    };
    var report = buildReport();
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.memory = .{
            .size_total = (case.used + case.huge + case.free) * stdx.GiB,
            .size_used = case.used * stdx.GiB,
            .size_huge = case.huge * stdx.GiB,
            .size_cache = 0,
            .size_free = case.free * stdx.GiB,
            .swap_size_total = 0,
            .swap_size_used = 0,
        };

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 7,
            .column_index = 42,
            .text = "■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■■",
            .styles = case.styles,
        });
    }
}

test "Screen.drawBoxes when swap is unknown" {
    const cases = [_]struct { swap_size_total: u64, swap_size_used: ?u64 }{
        .{ .swap_size_total = 0, .swap_size_used = 0 },
        .{ .swap_size_total = 32 * stdx.GiB, .swap_size_used = null },
    };
    var report = buildReport();
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.memory.?.swap_size_total = case.swap_size_total;
        report.memory.?.swap_size_used = case.swap_size_used;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 10,
            .column_index = 42,
            .text = "■■■■■■■■■■■                   swap —",
            .styles = "gggggggggggppppppppppppppppppppppppg",
        });
    }
}

test "Screen.drawBoxes when the swap units differ" {
    var report = buildReport();
    report.memory.?.swap_size_total = 30 * stdx.GiB;
    report.memory.?.swap_size_used = 64 * stdx.MiB;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 10,
        .column_index = 42,
        .text = "■■■■■■■■■■■ swap 64.0 MiB / 30.0 GiB",
        .styles = "gggggggggggppppppccccpppppppccccpppp",
    });
}

test "Screen.drawBoxes when a chart has few points" {
    var charts: Charts = .empty;
    var report = buildReport();
    for ([_]u64{ 10, 20, 40 }) |transactions_per_second| {
        report.chain.?.transactions_per_second = transactions_per_second;
        charts.push(&report);
    }
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &charts);
    try expectCells(&model, .{
        .row_index = 4,
        .column_index = 5,
        .text = comptime buildBlankChart(20) ++ "\u{2880}\u{28FC}",
        .styles = "cccccccccccccccccccccc",
    });
}

test "Screen.drawBoxes when the points are scaled to dots" {
    const cases = [_]struct { points: [2]?u64, character: []const u8 }{
        .{ .points = .{ 100, null }, .character = "\u{2847}" },
        .{ .points = .{ 100, 0 }, .character = "\u{28C7}" },
        .{ .points = .{ 100, 25 }, .character = "\u{28C7}" },
        .{ .points = .{ 100, 26 }, .character = "\u{28E7}" },
        .{ .points = .{ 100, 50 }, .character = "\u{28E7}" },
        .{ .points = .{ 100, 51 }, .character = "\u{28F7}" },
        .{ .points = .{ 100, 75 }, .character = "\u{28F7}" },
        .{ .points = .{ 100, 76 }, .character = "\u{28FF}" },
        .{ .points = .{ 100, 100 }, .character = "\u{28FF}" },
        .{ .points = .{ 0, 0 }, .character = "\u{28C0}" },
        .{ .points = .{ null, null }, .character = "\u{2800}" },
    };
    var report = buildReport();
    var model: TerminalModel = undefined;
    for (cases) |case| {
        var charts: Charts = .empty;
        report.chain.?.transactions_per_second = case.points[0];
        charts.push(&report);
        report.chain.?.transactions_per_second = case.points[1];
        charts.push(&report);

        try testDrawBoxes(&model, dimensions_min, &report, &charts);
        try expectCells(&model, .{
            .row_index = 4,
            .column_index = 26,
            .text = case.character,
            .styles = "c",
        });
    }
}

test "Screen.drawBoxes when the chart is widest" {
    var charts: Charts = .empty;
    var report = buildReport();
    report.cpu.busy_count = 0;
    charts.push(&report);
    report.cpu.busy_count = 16 * busy_count_per_cpu;
    charts.push(&report);
    report.cpu.busy_count = 0;
    for (2..chart_point_count_max) |_| charts.push(&report);
    const dimensions: Dimensions = .{ .row_count = 24, .column_count = area_column_count_max };
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions, &report, &charts);
    try expectCells(&model, .{
        .row_index = 10,
        .column_index = 2,
        .text = "\u{28F8}",
        .styles = "c",
    });

    charts.push(&report);
    try testDrawBoxes(&model, dimensions, &report, &charts);
    try expectCells(&model, .{
        .row_index = 10,
        .column_index = 2,
        .text = "\u{28C7}",
        .styles = "c",
    });
    try expectCells(&model, .{
        .row_index = 10,
        .column_index = 253,
        .text = "\u{28C0}",
        .styles = "c",
    });
}

test "Screen.drawBoxes when the chart max leaves the window" {
    const chart_cell_count = 22;
    var charts: Charts = .empty;
    var report = buildReport();
    charts.push(&report);
    report.chain.?.transactions_per_second = 10;
    for (0..braille_column_count * chart_cell_count) |_| charts.push(&report);
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &charts);
    const text = "\u{28FF}";
    try expectCells(&model, .{ .row_index = 4, .column_index = 5, .text = text, .styles = "c" });
    try expectCells(&model, .{ .row_index = 4, .column_index = 26, .text = text, .styles = "c" });
}

test "Screen.drawBoxes when the cpu chart is at a steady load" {
    var charts: Charts = .empty;
    var report = buildReport();
    for (0..value_row_cell_count_min) |_| {
        report.cpu.busy_count = 6240;
        charts.push(&report);
        report.cpu.busy_count = 6720;
        charts.push(&report);
    }
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &charts);
    const text: [value_row_cell_count_min][3]u8 = @splat("\u{28E4}".*);
    const styles: [value_row_cell_count_min]u8 = @splat('c');
    try expectCells(&model, .{
        .row_index = 10,
        .column_index = 2,
        .text = std.mem.sliceAsBytes(&text),
        .styles = &styles,
    });
}

test "Screen.drawBoxes when the cpu chart scales to all CPUs" {
    const cases = [_]struct { count: ?u32, points: [2]?u32, character: []const u8 }{
        .{ .count = 16, .points = .{ 0, 0 }, .character = "\u{28C0}" },
        .{ .count = 16, .points = .{ 4000, 4001 }, .character = "\u{28E0}" },
        .{ .count = 16, .points = .{ 16000, 16000 }, .character = "\u{28FF}" },
        .{ .count = 8, .points = .{ 16000, 8000 }, .character = "\u{28E7}" },
        .{ .count = null, .points = .{ 6400, null }, .character = "\u{2847}" },
    };
    var report = buildReport();
    var model: TerminalModel = undefined;
    for (cases) |case| {
        var charts: Charts = .empty;
        report.cpu.busy_count = case.points[0];
        charts.push(&report);
        report.cpu.busy_count = case.points[1];
        charts.push(&report);
        report.cpu.count = case.count;

        try testDrawBoxes(&model, dimensions_min, &report, &charts);
        try expectCells(&model, .{
            .row_index = 10,
            .column_index = 37,
            .text = case.character,
            .styles = "c",
        });
    }
}

test "Screen.drawBoxes when the services do not fit" {
    var report = buildReport();
    report.services[3] = .{
        .unit = .monad_txgen,
        .cpu_busy_count = 50,
        .pin_count = null,
        .memory_size_used = stdx.GiB / 4,
        .memory_size_cache = stdx.GiB,
        .thread_count = 6,
    };
    report.service_count_running = 4;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 18,
        .column_index = 0,
        .text = "╭─ services 3 of 4 ──",
        .styles = "ggcccccccccccccccccgg",
    });
    try expectCells(&model, .{
        .row_index = 22,
        .column_index = 0,
        .text = "│ others          ■■■■■■■■■■■    0.0 %       —  0.75 GiB         —        399  │",
        .styles = null,
    });
}

test "Screen.drawBoxes when the longest name is shown" {
    const cases = [_]struct { dimensions: Dimensions, text: []const u8, styles: []const u8 }{
        .{
            .dimensions = .{ .row_count = 24, .column_count = 90 },
            .text = "│ monad-exec-events-uploader ■■■■■■■■■■  615.0 %",
            .styles = "gppppppppppppppppppppppppppppcccccccccgppcccccpp",
        },
        .{
            .dimensions = .{ .row_count = 24, .column_count = 89 },
            .text = "│ monad-exec-events-upload… ■■■■■■■■■■  615.0 %",
            .styles = "gpppppppppppppppppppppppppppcccccccccgppcccccpp",
        },
    };
    var report = buildReport();
    report.services[0].unit = .monad_exec_events_uploader;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        try testDrawBoxes(&model, case.dimensions, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 19,
            .column_index = 0,
            .text = case.text,
            .styles = case.styles,
        });
    }
}

test "Screen.drawBoxes when the longest name is folded" {
    var report = buildReport();
    report.services[3] = .{
        .unit = .monad_exec_events_uploader,
        .cpu_busy_count = 0,
        .pin_count = null,
        .memory_size_used = stdx.GiB / 4,
        .memory_size_cache = null,
        .thread_count = 6,
    };
    report.service_count_running = 4;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 19,
        .column_index = 0,
        .text = "│ monad-execution ■■■■■■■■■■■  615.0 %",
        .styles = null,
    });
}

test "Screen.drawBoxes when a service bar is full at its pins or all CPUs" {
    const cases = [_]struct { pin_count: ?u32, cpu_count: ?u32, styles: []const u8 }{
        .{ .pin_count = 4, .cpu_count = 16, .styles = "ccccccccccc" },
        .{ .pin_count = null, .cpu_count = 16, .styles = "cccgggggggg" },
        .{ .pin_count = null, .cpu_count = null, .styles = "ggggggggggg" },
    };
    var report = buildReport();
    report.services[0].cpu_busy_count = 4000;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.services[0].pin_count = case.pin_count;
        report.cpu.count = case.cpu_count;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 19,
            .column_index = 18,
            .text = "■■■■■■■■■■■",
            .styles = case.styles,
        });
    }
}

test "Screen.drawBoxes when a service is busier than its pins" {
    var report = buildReport();
    report.services[0].cpu_busy_count = 4001;
    report.services[0].pin_count = 4;
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 19,
        .column_index = 18,
        .text = "■■■■■■■■■■■  400.1 %",
        .styles = "cccccccccccppcccccpp",
    });
}

test "Screen.drawBoxes when every bar makes room for the widest cpu text" {
    const cases = [_]struct { busy_count: u32, service_text: []const u8, others_text: []const u8 }{
        .{
            .busy_count = 9999,
            .service_text = "■■■■■■■■■■■  615.0 %",
            .others_text = "■■■■■■■■■■■  999.9 %",
        },
        .{
            .busy_count = 10_000,
            .service_text = "■■■■■■■■■■   615.0 %",
            .others_text = "■■■■■■■■■■  1000.0 %",
        },
    };
    var report = buildReport();
    var model: TerminalModel = undefined;
    for (cases) |case| {
        report.others.cpu_busy_count = case.busy_count;

        try testDrawBoxes(&model, dimensions_min, &report, &.empty);
        try expectCells(&model, .{
            .row_index = 19,
            .column_index = 18,
            .text = case.service_text,
            .styles = null,
        });
        try expectCells(&model, .{
            .row_index = 22,
            .column_index = 18,
            .text = case.others_text,
            .styles = null,
        });
    }
}

test "Screen.drawBoxes when every service value is longest" {
    var report = buildReport();
    report.cpu.count = cpu_count_max;
    report.services[0] = .{
        .unit = .monad_execution,
        .cpu_busy_count = cpu_count_max * busy_count_per_cpu,
        .pin_count = cpu_count_max,
        .memory_size_used = 9999 * stdx.GiB,
        .memory_size_cache = 9999 * stdx.GiB,
        .thread_count = std.math.maxInt(u32),
    };
    var model: TerminalModel = undefined;

    try testDrawBoxes(&model, dimensions_min, &report, &.empty);
    try expectCells(&model, .{
        .row_index = 19,
        .column_index = 2,
        .text = "monad-executi… ■■■■■■■■■■  12800.0 %     128  9999 GiB  9999 GiB 4294967295",
        .styles = "pppppppppppppppccccccccccppcccccccpppppppcccppccccppppppccccpppppcccccccccc",
    });
}

test "Screen.drawBoxes when fewer services run" {
    const rows = [_][]const u8{
        "│ others          ■■■■■■■■■■■    0.0 %       —  0.75 GiB         —        399  │",
        "│                                                                              │",
        "│                                                                              │",
    };
    var report = buildReport();
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    model.init();
    screen.redraw(dimensions_min);
    screen.drawBoxes(&report, &.empty);
    try model.apply(screen.writeFrame(&frame_buffer), screen.area);

    report.service_count_running = 1;
    screen.drawBoxes(&report, &.empty);
    try model.apply(screen.writeFrame(&frame_buffer), screen.area);
    for (rows, 20..) |row_text, row_index| {
        try expectCells(&model, .{
            .row_index = row_index,
            .column_index = 0,
            .text = row_text,
            .styles = null,
        });
    }
}

test "Screen.writeFrame" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(dimensions_example);
    screen.cells_next[1][2] = .{ .character = 'x', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    const frame_expected = "\x1b[?2026h" ++ "\x1b[0m\x1b[2J" ++ "\x1b[2;3H\x1b[0;96mx" ++
        "\x1b[?2026l";
    try testing.expectEqualStrings(frame_expected, frame);
}

test "Screen.writeFrame when nothing changes" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    const cell: Cell = .{ .character = 'x', .style = .cyan };
    screen.cells_next[1][2] = cell;
    _ = screen.writeFrame(&frame_buffer);

    try testing.expectEqualStrings("", screen.writeFrame(&frame_buffer));
    try testing.expectEqual(cell, screen.cells_sent[1][2]);
}

test "Screen.writeFrame when one cell changes" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[1][2] = .{ .character = 'x', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[2;3H\x1b[0;96mx"), frame);
}

test "Screen.writeFrame when changed cells are next to each other" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[1][1] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[1][2] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[2;2H\x1b[0;96mxy"), frame);
}

test "Screen.writeFrame when one unchanged cell is between changed cells" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[1][0] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[1][2] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[2;1H\x1b[0;96mx\x1b[1Cy"), frame);
}

test "Screen.writeFrame when many unchanged cells are between changed cells" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, .{ .row_count = 1, .column_count = 12 });
    screen.cells_next[0][0] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[0][11] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[1;1H\x1b[0;96mx\x1b[10Cy"), frame);
}

test "Screen.writeFrame when a move ends on the last column" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[1][0] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[1][3] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[2;1H\x1b[0;96mx\x1b[2Cy"), frame);
}

test "Screen.writeFrame when the last frame wrote the cell to the left" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[1][0] = .{ .character = 'x', .style = .cyan };
    _ = screen.writeFrame(&frame_buffer);
    screen.cells_next[1][1] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[2;2H\x1b[0;96my"), frame);
}

test "Screen.writeFrame when a row ends" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][3] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[1][0] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[1;4H\x1b[0;96mx\x1b[2;1Hy"), frame);
}

test "Screen.writeFrame when a later row changes" {
    const dimensions: Dimensions = .{ .row_count = 12, .column_count = 40 };
    const cases = [_]struct { position_x: Position, position_y: Position, frame: []const u8 }{
        .{
            .position_x = .{ .row_index = 0, .column_index = 0 },
            .position_y = .{ .row_index = 1, .column_index = 1 },
            .frame = buildFrame("\x1b[1;1H\x1b[0;96mx\ny"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 0 },
            .position_y = .{ .row_index = 1, .column_index = 5 },
            .frame = buildFrame("\x1b[1;1H\x1b[0;96mx\n\x1b[4Cy"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 19 },
            .position_y = .{ .row_index = 1, .column_index = 15 },
            .frame = buildFrame("\x1b[1;20H\x1b[0;96mx\n\x1b[5Dy"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 19 },
            .position_y = .{ .row_index = 1, .column_index = 2 },
            .frame = buildFrame("\x1b[1;20H\x1b[0;96mx\n\x1b[3Gy"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 4 },
            .position_y = .{ .row_index = 1, .column_index = 2 },
            .frame = buildFrame("\x1b[1;5H\x1b[0;96mx\n\x1b[3Gy"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 5 },
            .position_y = .{ .row_index = 1, .column_index = 0 },
            .frame = buildFrame("\x1b[1;6H\x1b[0;96mx\n\ry"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 0 },
            .position_y = .{ .row_index = 3, .column_index = 1 },
            .frame = buildFrame("\x1b[1;1H\x1b[0;96mx\n\n\ny"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 0 },
            .position_y = .{ .row_index = 4, .column_index = 1 },
            .frame = buildFrame("\x1b[1;1H\x1b[0;96mx\x1b[4By"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 0 },
            .position_y = .{ .row_index = 5, .column_index = 0 },
            .frame = buildFrame("\x1b[1;1H\x1b[0;96mx\x1b[5B\ry"),
        },
        .{
            .position_x = .{ .row_index = 0, .column_index = 0 },
            .position_y = .{ .row_index = 2, .column_index = 3 },
            .frame = buildFrame("\x1b[1;1H\x1b[0;96mx\x1b[3;4Hy"),
        },
        .{
            .position_x = .{ .row_index = 10, .column_index = 0 },
            .position_y = .{ .row_index = 11, .column_index = 1 },
            .frame = buildFrame("\x1b[11;1H\x1b[0;96mx\ny"),
        },
    };
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    for (cases) |case| {
        testRedraw(&screen, &frame_buffer, dimensions);
        model.init();
        const x = case.position_x;
        const y = case.position_y;
        screen.cells_next[x.row_index][x.column_index] = .{ .character = 'x', .style = .cyan };
        screen.cells_next[y.row_index][y.column_index] = .{ .character = 'y', .style = .cyan };

        const frame = screen.writeFrame(&frame_buffer);
        try testing.expectEqualStrings(case.frame, frame);
        try model.apply(frame, dimensions);
        const cell_y: Cell = .{ .character = 'y', .style = .cyan };
        try testing.expectEqual(cell_y, model.cells[y.row_index][y.column_index]);
    }
}

test "Screen.writeFrame when the style changes" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[1][1] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[1][2] = .{ .character = 'y', .style = .gray };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[2;2H\x1b[0;96mx\x1b[0;90my"), frame);
}

test "Screen.writeFrame when two cells share a style across a move" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[2][3] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[1;1H\x1b[0;96mx\x1b[3;4Hy"), frame);
}

test "Screen.writeFrame when the last frame ends in the same style" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = 'x', .style = .cyan };
    _ = screen.writeFrame(&frame_buffer);
    screen.cells_next[1][0] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[2;1H\x1b[0;96my"), frame);
}

test "Screen.writeFrame when only the style of a cell changes" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = 'x', .style = .cyan };
    _ = screen.writeFrame(&frame_buffer);
    screen.cells_next[0][0].style = .gray;

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[1;1H\x1b[0;90mx"), frame);
}

test "Screen.writeFrame when a cell turns blank" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = 'x', .style = .cyan };
    _ = screen.writeFrame(&frame_buffer);
    screen.cells_next[0][0] = .blank;

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame("\x1b[1;1H\x1b[0m "), frame);
}

test "Screen.writeFrame when the screen is redrawn" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = 'x', .style = .cyan };
    _ = screen.writeFrame(&frame_buffer);
    screen.redraw(dimensions_example);
    screen.cells_next[1][0] = .{ .character = 'y', .style = .cyan };
    screen.cells_next[1][2] = .{ .character = 'z', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    const cell_changes = "\x1b[2;1H\x1b[0;96my\x1b[1Cz";
    try testing.expectEqualStrings(buildFrame(clear_bytes ++ cell_changes), frame);
}

test "Screen.writeFrame when the first cell after a clear is plain" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(dimensions_example);
    screen.cells_next[0][0] = .{ .character = 'y', .style = .plain };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame(clear_bytes ++ "\x1b[1;1H\x1b[0my"), frame);
}

test "Screen.writeFrame when the screen is redrawn and nothing is drawn" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = 'x', .style = .cyan };
    _ = screen.writeFrame(&frame_buffer);
    screen.redraw(dimensions_example);

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame(clear_bytes), frame);
}

test "Screen.writeFrame when cells outside the area differ" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][3] = .{ .character = 'x', .style = .cyan };
    screen.cells_next[2][0] = .{ .character = 'x', .style = .cyan };
    screen.redraw(.{ .row_count = 2, .column_count = 3 });
    screen.cells_next[1][2] = .{ .character = 'y', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectEqualStrings(buildFrame(clear_bytes ++ "\x1b[2;3H\x1b[0;96my"), frame);
}

test "Screen.writeFrame when a character is longer than one byte" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = '■', .style = .cyan };
    screen.cells_next[0][1] = .{ .character = '\u{28FF}', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    const characters = "\xe2\x96\xa0" ++ "\xe2\xa3\xbf";
    try testing.expectEqualStrings(buildFrame("\x1b[1;1H\x1b[0;96m" ++ characters), frame);
}

test "Screen.writeFrame when a move follows a character longer than one byte" {
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    testRedraw(&screen, &frame_buffer, dimensions_example);
    screen.cells_next[0][0] = .{ .character = '■', .style = .cyan };
    screen.cells_next[0][2] = .{ .character = '\u{28FF}', .style = .cyan };

    const frame = screen.writeFrame(&frame_buffer);
    const characters = "\xe2\x96\xa0" ++ "\x1b[1C" ++ "\xe2\xa3\xbf";
    try testing.expectEqualStrings(buildFrame("\x1b[1;1H\x1b[0;96m" ++ characters), frame);
}

test "Screen.writeFrame when each style is drawn" {
    const cases = [_]struct { style: Style, frame: []const u8 }{
        .{ .style = .plain, .frame = buildFrame("\x1b[1;1H\x1b[0mx") },
        .{ .style = .gray, .frame = buildFrame("\x1b[1;1H\x1b[0;90mx") },
        .{ .style = .cyan, .frame = buildFrame("\x1b[1;1H\x1b[0;96mx") },
        .{ .style = .teal, .frame = buildFrame("\x1b[1;1H\x1b[0;36mx") },
        .{ .style = .blue, .frame = buildFrame("\x1b[1;1H\x1b[0;94mx") },
    };
    comptime assert(cases.len == std.enums.values(Style).len);
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    for (cases) |case| {
        testRedraw(&screen, &frame_buffer, dimensions_example);
        screen.cells_next[0][0] = .{ .character = 'x', .style = case.style };

        try testing.expectEqualStrings(case.frame, screen.writeFrame(&frame_buffer));
    }
}

test "Screen.writeFrame when every cell changes in alternating styles" {
    const styles = [_]Style{ .cyan, .gray };
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(.{ .row_count = area_row_count_max, .column_count = area_column_count_max });
    for (&screen.cells_next) |*cells| {
        for (cells, 0..) |*cell, column_index| {
            cell.* = .{ .character = '\u{1D400}', .style = styles[column_index % styles.len] };
        }
    }

    const frame = screen.writeFrame(&frame_buffer);
    // Each row starts with one move, as all its cells are next to each other.
    const moves_size = 9 * "\x1b[9;1H".len + 90 * "\x1b[99;1H".len + 29 * "\x1b[128;1H".len;
    const cell_pair_size = "\x1b[0;96m".len + "\x1b[0;90m".len + 2 * "\u{1D400}".len;
    const cells_size = area_row_count_max * area_column_count_max / 2 * cell_pair_size;
    const frame_size_expected = sync_start_bytes.len + clear_bytes.len + moves_size + cells_size +
        sync_end_bytes.len;
    try testing.expectEqual(frame_size_expected, frame.len);
}

test "Screen.writeFrame when every other cell changes in alternating styles" {
    const styles = [_]Style{ .cyan, .gray };
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    screen.redraw(.{ .row_count = area_row_count_max, .column_count = area_column_count_max });
    for (&screen.cells_next) |*cells| {
        for (0..area_column_count_max / 2) |pair_index| {
            cells[2 * pair_index + 1] = .{
                .character = '\u{1D400}',
                .style = styles[pair_index % styles.len],
            };
        }
    }

    const frame = screen.writeFrame(&frame_buffer);
    try testing.expectStringEndsWith(frame, "\x1b[1C\x1b[0;90m\u{1D400}\x1b[?2026l");
}

test "Screen.writeFrame when the cells are random" {
    const characters = [_]u21{ ' ', 'a', '■', '\u{28FF}', '\u{1D400}' };
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var screen: Screen = undefined;
    var frame_buffer: [frame_size_max]u8 = undefined;
    var model: TerminalModel = undefined;
    model.init();
    screen.redraw(dimensions_example);

    for (0..1_000) |_| {
        if (random.uintLessThan(u32, 8) == 0) {
            const is_larger = random.uintLessThan(u32, 8) == 0;
            screen.redraw(if (is_larger) .{
                .row_count = area_row_count_max + 1,
                .column_count = area_column_count_max + 1,
            } else .{
                .row_count = random.uintAtMost(u16, 6),
                .column_count = random.uintAtMost(u16, 10),
            });
        }
        const area = screen.area;
        const change_count = if (area.row_count == 0 or area.column_count == 0)
            0
        else
            random.uintAtMost(u32, 8);
        for (0..change_count) |_| {
            const row_index = random.uintLessThan(u16, area.row_count);
            const column_index = random.uintLessThan(u16, area.column_count);
            screen.cells_next[row_index][column_index] = .{
                .character = characters[random.uintLessThan(usize, characters.len)],
                .style = random.enumValue(Style),
            };
        }

        const frame = screen.writeFrame(&frame_buffer);
        if (frame.len > 0) try model.apply(frame, area);
        for (0..area.row_count) |row_index| {
            const cells_next = screen.cells_next[row_index][0..area.column_count];
            const cells_sent = screen.cells_sent[row_index][0..area.column_count];
            const cells_shown = model.cells[row_index][0..area.column_count];
            try testing.expectEqualSlices(Cell, cells_next, cells_shown);
            try testing.expectEqualSlices(Cell, cells_next, cells_sent);
        }
    }
}

test "TerminalModel.apply" {
    const cases = [_]struct { frame: []const u8, row_index: usize, column_index: usize }{
        .{ .frame = buildFrame("\x1b[1;1H\x1b[0;96mx"), .row_index = 0, .column_index = 0 },
        .{ .frame = buildFrame("\x1b[3;4H\x1b[0;96mx"), .row_index = 2, .column_index = 3 },
        .{ .frame = buildFrame("\x1b[3;3H\x1b[0;96myx"), .row_index = 2, .column_index = 3 },
        .{ .frame = buildFrame("\x1b[1;1H\x1b[0;96m\x1b[1Cx"), .row_index = 0, .column_index = 1 },
        .{ .frame = buildFrame("\x1b[3;1H\x1b[0;96my\x1b[2Cx"), .row_index = 2, .column_index = 3 },
        .{
            .frame = buildFrame("\x1b[0m\x1b[2J\x1b[2;2H\x1b[0;96mx"),
            .row_index = 1,
            .column_index = 1,
        },
        .{ .frame = buildFrame("\x1b[2;2H\x1b[0;96m\nx"), .row_index = 2, .column_index = 1 },
        .{ .frame = buildFrame("\x1b[2;3H\x1b[0;96m\rx"), .row_index = 1, .column_index = 0 },
        .{ .frame = buildFrame("\x1b[1;2H\x1b[0;96m\x1b[2Bx"), .row_index = 2, .column_index = 1 },
        .{ .frame = buildFrame("\x1b[1;4H\x1b[0;96m\x1b[3Dx"), .row_index = 0, .column_index = 0 },
        .{ .frame = buildFrame("\x1b[2;1H\x1b[0;96m\x1b[4Gx"), .row_index = 1, .column_index = 3 },
    };
    var model: TerminalModel = undefined;
    for (cases) |case| {
        model.init();

        try model.apply(case.frame, dimensions_example);
        const cell: Cell = .{ .character = 'x', .style = .cyan };
        try testing.expectEqual(cell, model.cells[case.row_index][case.column_index]);
    }
}

test "TerminalModel.apply when the frame is not one a screen writes" {
    var model: TerminalModel = undefined;
    for ([_][]const u8{
        "",
        "\x1b[1;1H\x1b[0;96mx",
        sync_start_bytes ++ "\x1b[1;1H\x1b[0;96mx",
        buildFrame("x"),
        buildFrame("\x1b[1;1Hx"),
        buildFrame("\x1b[0;96mx"),
        buildFrame("\x1b[0;1H\x1b[0;96mx"),
        buildFrame("\x1b[4;1H\x1b[0;96mx"),
        buildFrame("\x1b[1;0H\x1b[0;96mx"),
        buildFrame("\x1b[1;5H\x1b[0;96mx"),
        buildFrame("\x1b[1H\x1b[0;96mx"),
        buildFrame("\x1b[3;3H\x1b[0;96myxz"),
        buildFrame("\x1b[0;90m\x1b[2J"),
        buildFrame("\x1b[0m\x1b[J"),
        buildFrame("\x1b[0m\x1b[3J"),
        buildFrame("\x1b[1;1H\x1b[0;31mx"),
        buildFrame("\x1b[0;96m\x1b[1Cx"),
        buildFrame("\x1b[3;1H\x1b[0;96my\x1b[3Cx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[0Cx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[Cx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[1;1Cx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[?2026hx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1bx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[12"),
        buildFrame("\x1b[0;96m\nx"),
        buildFrame("\x1b[0;96m\rx"),
        buildFrame("\x1b[1;4H\x1b[0;96mx\ny"),
        buildFrame("\x1b[1;4H\x1b[0;96mx\ry"),
        buildFrame("\x1b[3;1H\x1b[0;96m\nx"),
        buildFrame("\x1b[0;96m\x1b[1Bx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[0Bx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[Bx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[1;1Bx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[3Bx"),
        buildFrame("\x1b[0;96m\x1b[1Dx"),
        buildFrame("\x1b[1;2H\x1b[0;96m\x1b[0Dx"),
        buildFrame("\x1b[1;2H\x1b[0;96m\x1b[2Dx"),
        buildFrame("\x1b[0;96m\x1b[1Gx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[0Gx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[Gx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[5Gx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x18"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x7f"),
        // This is the C1 control character U+0085.
        buildFrame("\x1b[1;1H\x1b[0;96m\xc2\x85"),
        // This is a wide character, which a terminal draws in two cells.
        buildFrame("\x1b[1;1H\x1b[0;96m界"),
        // This is a combining mark, which a terminal draws in no cell of its own.
        buildFrame("\x1b[1;1H\x1b[0;96mx\u{0301}"),
        buildFrame("\x1b[1;1H\x1b[0;96m\xff"),
        buildFrame("\x1b[1;1H\x1b[0;96m\u{27FF}"),
        buildFrame("\x1b[1;1H\x1b[0;96m\u{2900}"),
        // This is `■` cut after its second byte.
        buildFrame("\x1b[1;1H\x1b[0;96m\xe2\x96"),
    }) |frame| {
        model.init();
        // This frame leaves a style and a cursor, which the next frame must not use.
        try model.apply(buildFrame("\x1b[1;1H\x1b[0;96mx"), dimensions_example);

        try testing.expectError(error.TestUnexpectedResult, model.apply(frame, dimensions_example));
    }
}

test "TerminalModel.apply when the character is a screen character" {
    var model: TerminalModel = undefined;
    const characters = .{ "─", "│", "╭", "╮", "╰", "╯", "■", "·", "°", "µ", "—", "…" };
    inline for (characters ++ .{ "\u{2800}", "\u{28FF}" }) |text| {
        model.init();

        try model.apply(buildFrame("\x1b[1;1H\x1b[0;96m" ++ text), dimensions_example);
        const character = std.unicode.utf8Decode(text) catch unreachable;
        try testing.expectEqual(character, model.cells[0][0].character);
    }
}
