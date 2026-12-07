//! This checks the style rules that the compiler does not.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx.zig");

/// This is the most columns in a line, so two files fit side by side on one screen.
const column_count_max = 100;

/// This is the most files in `src/`, with room for the 23 planned in one flat folder.
const file_count_max = 32;

/// This is the most bytes in a path, above the 25 of `src/integration_tests.zig`.
const path_size_max = 32;

/// This is the most bytes in a file, above 1,000 lines of 100 ASCII columns (about 99 KiB).
const file_size_max = 128 * stdx.KiB;

const Errors = struct {
    count: u32 = 0,

    fn addInvalidUtf8(errors: *Errors, path: []const u8, line_number: u32) void {
        assert(line_number >= 1);
        std.debug.print("{s}:{d}: error: invalid UTF-8\n", .{ path, line_number });
        errors.count += 1;
    }

    fn addBannedCharacter(
        errors: *Errors,
        path: []const u8,
        line_number: u32,
        character: u21,
    ) void {
        assert(line_number >= 1);
        std.debug.print("{s}:{d}: error: banned character U+{X:0>4}\n", .{
            path, line_number, character,
        });
        errors.count += 1;
    }

    fn addLongLine(errors: *Errors, path: []const u8, line_number: u32) void {
        assert(line_number >= 1);
        std.debug.print("{s}:{d}: error: line exceeds {d} columns\n", .{
            path, line_number, column_count_max,
        });
        errors.count += 1;
    }
};

fn tidy(io: std.Io) !void {
    var errors: Errors = .{};
    try tidyFile(io, "build.zig", &errors);
    try tidyFile(io, "build.zig.zon", &errors);

    var directory = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer directory.close(io);

    var iterator = directory.iterate();
    var file_count: u32 = 0;
    while (try iterator.next(io)) |entry| : (file_count += 1) {
        if (file_count == file_count_max) {
            std.debug.print("src: error: directory exceeds {d} files\n", .{file_count_max});
            return error.TooManyFiles;
        }
        if (entry.kind != .file) {
            std.debug.print("src/{s}: error: expected a file\n", .{entry.name});
            return error.IsDir;
        }
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;

        var path_buffer: [path_size_max]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "src/{s}", .{entry.name}) catch {
            std.debug.print("src/{s}: error: path exceeds {d} bytes\n", .{
                entry.name, path_size_max,
            });
            return error.NameTooLong;
        };
        try tidyFile(io, path, &errors);
    }
    assert(file_count <= file_count_max);

    if (errors.count > 0) return error.Untidy;
}

test "tidy" {
    try tidy(std.testing.io);
}

fn tidyFile(io: std.Io, path: []const u8, errors: *Errors) !void {
    assert(path.len > 0);

    var file_buffer: [file_size_max + 1]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &file_buffer) catch |err| {
        std.debug.print("{s}: error: cannot read this file\n", .{path});
        return err;
    };
    if (text.len > file_size_max) {
        std.debug.print("{s}: error: file exceeds {d} KiB\n", .{ path, file_size_max / stdx.KiB });
        return error.FileTooBig;
    }

    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: u32 = 1;
    while (lines.next()) |line| : (line_number += 1) {
        const view = std.unicode.Utf8View.init(line) catch {
            errors.addInvalidUtf8(path, line_number);
            continue;
        };

        var characters = view.iterator();
        var column_count: u32 = 0;
        while (characters.nextCodepoint()) |character| {
            // A character is one column even when stored in several bytes.
            column_count += 1;
            if (isBannedCharacter(character)) {
                errors.addBannedCharacter(path, line_number, character);
            }
        }
        assert(column_count <= line.len);
        if (column_count > column_count_max) errors.addLongLine(path, line_number);
    }
}

/// This is true for a character that can hide or disguise code.
fn isBannedCharacter(character: u21) bool {
    return switch (character) {
        // These are control characters outside ASCII.
        0x0080...0x009F => true,
        // These are space and line break characters.
        0x00A0, 0x1680, 0x2000...0x200A, 0x2028...0x2029, 0x202F, 0x205F, 0x2800, 0x3000 => true,
        // These are invisible characters.
        0x00AD, 0x034F, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F => true,
        0x200B...0x200D, 0x2060...0x2065, 0x206A...0x206F, 0x3164, 0xFE00...0xFE0F => true,
        0xFEFF, 0xFFA0, 0xFFF0...0xFFFB, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A => true,
        0xE0000...0xE0FFF => true,
        // These are text direction characters.
        0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069 => true,
        else => false,
    };
}

test "isBannedCharacter" {
    // These are characters from each banned group.
    try std.testing.expect(isBannedCharacter(0x0085)); // Next line.
    try std.testing.expect(isBannedCharacter(0x00A0)); // No-break space.
    try std.testing.expect(isBannedCharacter(0x200B)); // Zero width space.
    try std.testing.expect(isBannedCharacter(0x202E)); // Right-to-left override.
    try std.testing.expect(isBannedCharacter(0x2800)); // Braille pattern blank.

    // These are characters that the screen may draw.
    try std.testing.expect(!isBannedCharacter(' '));
    try std.testing.expect(!isBannedCharacter('a'));
    try std.testing.expect(!isBannedCharacter('°'));
    try std.testing.expect(!isBannedCharacter('µ'));
    try std.testing.expect(!isBannedCharacter('┌'));
    try std.testing.expect(!isBannedCharacter('■'));
    try std.testing.expect(!isBannedCharacter('⣿'));
}
