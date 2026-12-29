//! Room for a file taken before its bytes are written, so that a disk too full
//! for it is met before the work and not in the middle of it.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sys = @import("sys.zig");

/// What `reserve` can fail with.
pub const Error = sys.ReserveError;

/// Takes room on the volume for the first `len` bytes of `file`, which is open for
/// writing. Its length and its contents stay as they are, and bytes it has room for
/// already are not asked for again. A volume without that much for this user is
/// `error.NoSpaceLeft`, before anything is written; a Linux file system may keep
/// what it found for the file until the file is cut or removed.
///
/// The system does it (Linux `fallocate`, macOS `F_PREALLOCATE`, Windows'
/// allocation size) or `error.ReserveUnsupported` says that it does not: nothing
/// is ever written in its place, so a caller for whom it is a help and no more goes on
/// without it. Keep the file open until it is written: on Windows, and on macOS as the
/// file system chooses, closing it gives back what was not. On macOS the
/// room is after what the file has, so holes in it stay holes.
///
/// Nothing is promised about a crash, before or after a sync. A simulated disk
/// reserves nothing, and says nothing of it.
pub fn reserve(io: Io, file: Io.File, len: u64) Error!void {
    return sys.reserve(io, file.handle, len);
}

const testing = std.testing;
const seam = @import("airlock.testing");
const is_windows = builtin.target.os.tag == .windows;

test "room reserved changes neither a file's length nor what is in it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "f", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "bytes", 0);
    for ([_]u64{ 0, 3, 1 << 20, 1 << 16 }) |len| {
        reserve(io, file, len) catch |err| switch (err) {
            error.ReserveUnsupported => return error.SkipZigTest,
            else => |e| return e,
        };
        try testing.expectEqual(5, try file.length(io));
    }
    try file.writePositionalAll(io, "more", 5);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("bytesmore", buffer[0..try file.readPositionalAll(io, &buffer, 0)]);
    try testing.expectError(error.FileTooBig, reserve(io, file, std.math.maxInt(u64)));
}

test "a full disk, and a file system that reserves nothing, are told apart" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "f", .{});
    defer file.close(io);
    const Case = struct { seam.Code, Error };
    const cases: []const Case = if (is_windows)
        &.{ .{ .DISK_FULL, error.NoSpaceLeft }, .{ .INVALID_DEVICE_REQUEST, error.ReserveUnsupported }, .{ .ACCESS_DENIED, error.NotOpenForWriting } }
    else
        &.{ .{ .NOSPC, error.NoSpaceLeft }, .{ .OPNOTSUPP, error.ReserveUnsupported }, .{ .BADF, error.NotOpenForWriting } };
    const h = try seam.Seam.create(testing.allocator, io, .{});
    defer h.destroy();
    for (cases) |case| {
        h.setPlan(&.{seam.always(.reserve, case[0])});
        const unasked = !is_windows and builtin.target.os.tag != .linux and !builtin.target.os.tag.isDarwin();
        try testing.expectError(if (unasked) error.ReserveUnsupported else case[1], reserve(h.io(), file, 1 << 20));
    }
}

test "over a simulated disk nothing is reserved, and nothing changes" {
    const shakedown = @import("shakedown");
    const harness = @import("testing/harness.zig");
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{} });
    defer sim.deinit();
    const Run = struct {
        fn run(base: Io) !void {
            const h = try seam.Seam.create(testing.allocator, base, .{});
            defer h.destroy();
            const io = h.io();
            const file = try Io.Dir.cwd().createFile(io, "f", .{});
            defer file.close(io);
            reserve(io, file, 4096) catch |err| try testing.expectEqual(error.ReserveUnsupported, err);
            try testing.expectEqual(0, try file.length(io));
        }
    };
    try harness.finished(sim.run(Run.run, .{sim.io()}));
}
