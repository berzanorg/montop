//! Checks the style rules that the compiler does not.

const std = @import("std");
const assert = std.debug.assert;

/// The maximum number of columns in a line.
const column_count_max = 100;

/// The maximum number of files in src.
const file_count_max = 32;

/// The maximum size of a file path in bytes.
const path_size_max = 32;

/// The maximum size of a file in bytes.
const file_size_max = 128 * 1024;

const Errors = struct {
    count: u32 = 0,

    fn addInvalidUtf8(errors: *Errors, path: []const u8, line_number: u32) void {
        assert(line_number >= 1);
        std.debug.print("{s}:{d}: error: invalid UTF-8\n", .{ path, line_number });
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
        std.debug.print("{s}: error: file exceeds {d} KiB\n", .{ path, file_size_max / 1024 });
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
        while (characters.nextCodepoint()) |_| {
            // A character is one column even when stored in several bytes.
            column_count += 1;
        }
        assert(column_count <= line.len);
        if (column_count > column_count_max) errors.addLongLine(path, line_number);
    }
}
