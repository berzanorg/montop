//! This keeps the cells the terminal shows and the cells to draw next.
//! A frame sends only the cells that changed.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx.zig");
const Dimensions = @import("io.zig").Dimensions;

/// These are the most rows and columns drawn, about a full 4K screen in a small font.
const area_row_count_max = 128;
const area_column_count_max = 512;

const Style = enum(u3) {
    plain,
    gray,
    cyan,
    teal,
};

/// These are the bytes of each style, each with a reset first, so none depends on the last.
const style_bytes: std.EnumArray(Style, []const u8) = .init(.{
    .plain = "\x1b[0m",
    .gray = "\x1b[0;90m",
    .cyan = "\x1b[0;96m",
    .teal = "\x1b[0;36m",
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

const move_size_max = std.fmt.count(move_format, .{ area_row_count_max, area_column_count_max });

/// This is the longest character in UTF-8 (RFC 3629).
const character_size_max = 4;

const cell_size_max = move_size_max + style_size_max + character_size_max;

/// This is the longest frame, as if every cell changed and each sent its most bytes.
pub const frame_size_max = sync_start_bytes.len + clear_bytes.len +
    area_row_count_max * area_column_count_max * cell_size_max + sync_end_bytes.len;

/// Only the cells in `area` are used.
pub const Screen = struct {
    /// These are the cells the terminal shows, as far as the frames sent drew them.
    cells_sent: Grid,
    cells_next: Grid,
    /// This is the size of the terminal cut to the grids, so a larger one is drawn at its top left.
    area: Dimensions,
    is_clear_needed: bool,

    comptime {
        assert(@sizeOf(Screen) == 524_296);
    }

    /// This blanks the cells and makes the next frame clear first.
    /// A new screen starts with it, as it sets everything a frame reads.
    pub fn redraw(screen: *Screen, dimensions: Dimensions) void {
        screen.area = .{
            .row_count = @min(dimensions.row_count, area_row_count_max),
            .column_count = @min(dimensions.column_count, area_column_count_max),
        };
        screen.is_clear_needed = true;
        const column_count = screen.area.column_count;
        // Only the area turns blank, as the whole grids would make 512 KiB resident.
        for (0..screen.area.row_count) |row_index| {
            @memset(screen.cells_sent[row_index][0..column_count], .blank);
            @memset(screen.cells_next[row_index][0..column_count], .blank);
        }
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
        // The style is unknown at a frame start, as a frame can be cut or another program can run.
        var pen: ?Style = null;
        const column_count = screen.area.column_count;
        for (0..screen.area.row_count) |row_index| {
            pen = try writeRowChanges(writer, .{
                .row_index = row_index,
                .cells_sent = screen.cells_sent[row_index][0..column_count],
                .cells_next = screen.cells_next[row_index][0..column_count],
                .pen = pen,
            });
        }
        try writer.writeAll(sync_end_bytes);
    }
};

/// This writes the changed cells of one row, marks them sent and returns the style after them.
/// A changed cell gets a move unless the cell before it was just written.
fn writeRowChanges(writer: *std.Io.Writer, options: struct {
    row_index: usize,
    cells_sent: []Cell,
    cells_next: []const Cell,
    pen: ?Style,
}) std.Io.Writer.Error!?Style {
    assert(options.cells_sent.len == options.cells_next.len);
    var pen = options.pen;
    // A row starts with a move, as the cursor is on another row or waits to wrap.
    var is_cursor_here = false;
    for (options.cells_sent, options.cells_next, 0..) |*cell_sent, cell_next, column_index| {
        if (cell_sent.* == cell_next) {
            is_cursor_here = false;
            continue;
        }
        assert(std.unicode.utf8ValidCodepoint(cell_next.character));
        assert(!isControlCharacter(cell_next.character));
        if (!is_cursor_here) {
            try writer.print(move_format, .{ options.row_index + 1, column_index + 1 });
        }
        if (pen != cell_next.style) {
            try writer.writeAll(style_bytes.get(cell_next.style));
            pen = cell_next.style;
        }
        try writer.printUnicodeCodepoint(cell_next.character);
        cell_sent.* = cell_next;
        is_cursor_here = true;
    }
    return pen;
}

/// This is true for a C0 or C1 control character or `DEL`.
fn isControlCharacter(character: u21) bool {
    return character < ' ' or (character >= 0x7F and character <= 0x9F);
}

/// This is a model of a terminal for tests, which keeps the cells that frames draw.
/// It takes only the bytes a frame may hold and fails the test on any other.
pub const TerminalModel = struct {
    cells: Grid,
    /// These are `null` at each frame start, so a frame cannot depend on the last one.
    pen: ?Style,
    cursor: ?Position,

    const Position = struct { row_index: usize, column_index: usize };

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
            const size = if (bytes[0] == '\x1b')
                try model.applySequence(bytes, area)
            else
                try model.applyCharacter(bytes, area);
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
            else => return error.TestUnexpectedResult,
        }
        return sequence.len;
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
        return switch (character) {
            ' '...'~', '■', '\u{28FF}', '\u{1D400}' => true,
            else => false,
        };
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
    try testing.expectEqualStrings(buildFrame("\x1b[2;1H\x1b[0;96mx\x1b[2;3Hy"), frame);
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
    const cell_changes = "\x1b[2;1H\x1b[0;96my\x1b[2;3Hz";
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

test "Screen.writeFrame when each style is drawn" {
    const cases = [_]struct { style: Style, frame: []const u8 }{
        .{ .style = .plain, .frame = buildFrame("\x1b[1;1H\x1b[0mx") },
        .{ .style = .gray, .frame = buildFrame("\x1b[1;1H\x1b[0;90mx") },
        .{ .style = .cyan, .frame = buildFrame("\x1b[1;1H\x1b[0;96mx") },
        .{ .style = .teal, .frame = buildFrame("\x1b[1;1H\x1b[0;36mx") },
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
    try testing.expectStringEndsWith(frame, "\x1b[128;512H\x1b[0;90m\u{1D400}\x1b[?2026l");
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
        .{
            .frame = buildFrame("\x1b[0m\x1b[2J\x1b[2;2H\x1b[0;96mx"),
            .row_index = 1,
            .column_index = 1,
        },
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
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[1Cx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[?2026hx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1bx"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x1b[12"),
        buildFrame("\x1b[1;1H\x1b[0;96m\n"),
        buildFrame("\x1b[1;1H\x1b[0;96m\r"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x18"),
        buildFrame("\x1b[1;1H\x1b[0;96m\x7f"),
        // This is the C1 control character U+0085.
        buildFrame("\x1b[1;1H\x1b[0;96m\xc2\x85"),
        // This is a wide character, which a terminal draws in two cells.
        buildFrame("\x1b[1;1H\x1b[0;96m界"),
        // This is a combining mark, which a terminal draws in no cell of its own.
        buildFrame("\x1b[1;1H\x1b[0;96mx\u{0301}"),
        buildFrame("\x1b[1;1H\x1b[0;96m\xff"),
        // This is `■` cut after its second byte.
        buildFrame("\x1b[1;1H\x1b[0;96m\xe2\x96"),
    }) |frame| {
        model.init();
        // This frame leaves a style and a cursor, which the next frame must not use.
        try model.apply(buildFrame("\x1b[1;1H\x1b[0;96mx"), dimensions_example);

        try testing.expectError(error.TestUnexpectedResult, model.apply(frame, dimensions_example));
    }
}
