//! `openOrCreate`: what is there is opened as it is, what is not is made, and
//! a create that is told "not found" is asked for once more.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");

test "openOrCreate makes a file, and opens one with what is in it" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    for ([_][]const u8{ "first", "again" }) |text| {
        const file = try airlock.openOrCreate(io, s.dir(), "log", .{ .read = true });
        defer file.close(io);
        const end = try file.length(io);
        try file.writePositionalAll(io, text, end);
        var buffer: [16]u8 = undefined;
        const n = try file.readPositionalAll(io, &buffer, 0);
        try testing.expect(std.mem.endsWith(u8, buffer[0..n], text));
    }
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("firstagain", s.read("log", &buffer).?);
}

test "openOrCreate gives a new file the permissions asked, and an old one keeps its own" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    for ([_]std.posix.mode_t{ 0o600, 0o644 }) |mode| {
        (try airlock.openOrCreate(io, s.dir(), "f", .{ .permissions = .fromMode(mode) })).close(io);
        try testing.expectEqual(0o600, (try s.dir().statFile(io, "f", .{})).permissions.toMode() & 0o777);
    }
}

test "openOrCreate tells that another holds the lock where it is not to wait" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const held = try airlock.openOrCreate(io, s.dir(), "lock", .{ .lock = .exclusive });
    defer held.close(io);
    try testing.expectError(error.WouldBlock, airlock.openOrCreate(io, s.dir(), "lock", .{ .lock = .exclusive, .lock_nonblocking = true }));
}

test "openOrCreate asks once more after FileNotFound, and only then" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const fio: *shakedown.FaultIo = try .init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1 } }, .fault = .{ .fail = error.FileNotFound } }});
    (try airlock.openOrCreate(io, s.dir(), "f", .{})).close(io);
    try testing.expectEqual(2, fio.count(.dirCreateFile));
    // Any other answer stands at once.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1 } }, .fault = .{ .fail = error.AccessDenied } }});
    const before = fio.count(.dirCreateFile);
    try testing.expectError(error.AccessDenied, airlock.openOrCreate(io, s.dir(), "f", .{}));
    try testing.expectEqual(before + 1, fio.count(.dirCreateFile));
}

test "openOrCreate of a name whose directory is not there is FileNotFound" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try testing.expectError(error.FileNotFound, airlock.openOrCreate(testing.io, s.dir(), "gone/f", .{}));
    if (builtin.target.os.tag != .windows) return;
    const long: [256]u8 = @splat('n');
    try testing.expectError(error.NameTooLong, airlock.openOrCreate(testing.io, s.dir(), &long, .{}));
}
