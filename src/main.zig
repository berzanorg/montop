const std = @import("std");

pub fn main() !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.File.stderr().writeStreamingAll(io, "error: montop has no screen\n");
    std.process.exit(1);
}
