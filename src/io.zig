//! This file holds the names that every IO shares.
//! It also checks that two IOs have the same functions.

const std = @import("std");

/// This is what an operation is for.
/// It tells which part of the program gets the completion.
pub const Operation = enum(u8) {
    file_read,
    inotify_read,
    signalfd_read,
    terminal_read,
    socket,
    line_write,
    frame_write,
};

/// This is an IPv4 address and port, both in network byte order (`man 7 ip`).
pub const Address = std.os.linux.sockaddr.in;

/// This is the `user_data` of an operation.
/// It holds no pointer.
pub const UserData = packed struct(u64) {
    operation: Operation,
    slot: u16 = 0,
    generation: u32 = 0,
    padding: u8 = 0,
};

/// This is one finished operation.
/// Its `result` is a negative errno on failure.
pub const Completion = struct { user_data: UserData, result: i32 };

/// This is what the `cpuid` instruction gives for one leaf.
pub const CpuidRegisters = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

/// This is the number of a device, as `statx` gives it.
pub const DeviceNumber = struct { major: u32, minor: u32 };

/// This is the size of a terminal in characters (`man 2 ioctl_tty`).
pub const Dimensions = struct { row_count: u16, column_count: u16 };

/// This returns the name of a public function that differs between two IOs, or `null`.
/// Each public function must have a function of the same name in the other IO.
/// Two functions match when their return types and their parameters after the first are the same.
/// The first parameter must be `*A` in `A` and `*B` in `B`.
/// Both must be variadic, or neither.
/// A generic function, or one with no parameters, never matches.
/// The function `init` is not compared.
/// A name that is a function in neither IO is not compared.
pub fn findDifferentFunction(comptime A: type, comptime B: type) ?[:0]const u8 {
    // The second call finds the functions that only `B` has.
    return findDifferentFunctionOf(A, B) orelse findDifferentFunctionOf(B, A);
}

/// This returns the name of a public function of `A` with no match in `B`, or `null`.
fn findDifferentFunctionOf(comptime A: type, comptime B: type) ?[:0]const u8 {
    inline for (comptime @typeInfo(A).@"struct".decl_names) |name| {
        // Each IO makes itself in its own way, so `init` differs.
        if (comptime std.mem.eql(u8, name, "init")) continue;
        const a = @typeInfo(@TypeOf(@field(A, name)));
        if (a != .@"fn") continue;
        // From another file, `@hasDecl` sees only public names.
        if (!@hasDecl(B, name)) return name;
        const b = @typeInfo(@TypeOf(@field(B, name)));
        if (b != .@"fn") return name;
        if (!isSameFunction(A, a.@"fn", B, b.@"fn")) return name;
    }
    return null;
}

/// This says if a function of `A` matches a function of `B`.
fn isSameFunction(
    comptime A: type,
    comptime a: std.builtin.Type.Fn,
    comptime B: type,
    comptime b: std.builtin.Type.Fn,
) bool {
    // A `comptime` parameter still has its type in `param_types`.
    // Only `is_generic` shows that the function is generic.
    if (a.is_generic or b.is_generic) return false;
    // The `...` of a variadic function does not show in `param_types`.
    if (a.attrs.varargs != b.attrs.varargs) return false;
    if (a.param_types.len != b.param_types.len) return false;
    // Each function compared here must take its IO first.
    if (a.param_types.len == 0) return false;
    // Each `.?` holds: a function that is not generic has no `null` type (`std/lang.zig`).
    if (a.param_types[0].? != *A) return false;
    if (b.param_types[0].? != *B) return false;
    for (a.param_types[1..], b.param_types[1..]) |a_type, b_type| {
        if (a_type.? != b_type.?) return false;
    }
    return a.return_type.? == b.return_type.?;
}

const testing = std.testing;

/// This checks that `findDifferentFunction` gives `name` for `A` and `B`, both ways.
/// It fails the build at the `.?` when there is no difference.
fn expectDifferent(comptime name: []const u8, comptime A: type, comptime B: type) !void {
    try testing.expectEqualStrings(name, comptime findDifferentFunction(A, B).?);
    try testing.expectEqualStrings(name, comptime findDifferentFunction(B, A).?);
}

test "findDifferentFunction" {
    const Real = struct {
        pub const Kind = u8;

        pub fn init() @This() {
            return .{};
        }

        pub fn read(_: *@This(), _: i32, _: []u8) ?usize {
            return null;
        }

        pub fn close(_: *@This(), _: i32) void {}
    };
    // A missing `init`, a private function, and a name that is not a function are skipped.
    const Same = struct {
        pub const Kind = u16;

        pub fn read(_: *@This(), _: i32, _: []u8) ?usize {
            return null;
        }

        pub fn close(_: *@This(), _: i32) void {}

        fn helper(_: *@This()) void {}
    };
    try testing.expectEqual(null, comptime findDifferentFunction(Real, Real));
    try testing.expectEqual(null, comptime findDifferentFunction(Real, Same));
    try testing.expectEqual(null, comptime findDifferentFunction(Same, Real));
}

test "findDifferentFunction when a function differs" {
    const Close = struct {
        pub fn close(_: *@This(), _: i32) void {}
    };
    // Each type differs from `Close` only in `close`.
    inline for (.{
        struct {},
        struct {
            pub const close = 0;
        },
        struct {
            pub fn close(_: *@This()) void {}
        },
        struct {
            pub fn close(_: i32, _: i32) void {}
        },
        struct {
            pub fn close(_: *Close, _: i32) void {}
        },
        struct {
            pub fn close(_: *const @This(), _: i32) void {}
        },
        struct {
            pub fn close(_: *@This(), _: u32) void {}
        },
        struct {
            pub fn close(_: *@This(), comptime _: i32) void {}
        },
        struct {
            pub fn close(_: *@This(), _: i32) bool {
                return true;
            }
        },
    }) |Other| {
        try expectDifferent("close", Close, Other);
    }
}

test "findDifferentFunction when a function is variadic" {
    // A variadic function needs the C calling convention, so both use it.
    const Fixed = struct {
        pub fn close(_: *@This(), _: i32) callconv(.c) void {}
    };
    const Variadic = struct {
        pub fn close(_: *@This(), _: i32, ...) callconv(.c) void {}
    };
    try testing.expectEqual(null, comptime findDifferentFunction(Fixed, Fixed));
    try expectDifferent("close", Fixed, Variadic);
}

test "findDifferentFunction when a function never matches" {
    // Each type differs even from itself.
    inline for (.{
        struct {
            pub fn flush() void {}
        },
        struct {
            pub fn flush(_: *@This(), comptime T: type) T {
                return undefined;
            }
        },
    }) |Flush| {
        try expectDifferent("flush", Flush, Flush);
    }
}
