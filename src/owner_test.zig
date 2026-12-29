//! `CreateOptions.owner`: whose a file that replaces another is, and what it
//! gives to others where its owner or its group could not be kept.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;

const os = builtin.target.os.tag;
const is_windows = os == .windows;
const is_tested_os = os == .linux or os.isDarwin() or is_windows;

fn modeOf(dir: Io.Dir, name: []const u8) !u32 {
    return (try airlock.stat(testing.io, dir, name, .{})).mode & 0o7777;
}

test "over a simulation a replace keeps another user's file theirs, and its permissions" {
    if (is_windows) return error.SkipZigTest;
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .uid = 501, .gid = 20 } });
    defer sim.deinit();
    const Run = struct {
        fn run(base: Io) !void {
            const h = try Seam.create(testing.allocator, base, .{});
            defer h.destroy();
            const io = h.io();
            const dir = Io.Dir.cwd();
            for ([_]airlock.Owner{ .keep, .keep_if_allowed, .process }) |owner| {
                {
                    const file = try dir.createFile(io, "a", .{ .permissions = .fromMode(0o640) });
                    defer file.close(io);
                    try file.setOwner(io, 7, 8);
                }
                _ = try airlock.writeFile(io, dir, "a", "new", .{ .create = .{ .owner = owner } });
                const now = try airlock.stat(io, dir, "a", .{});
                const kept = owner != .process;
                try testing.expectEqual(@as(u32, if (kept) 7 else 501), now.uid);
                try testing.expectEqual(@as(u32, if (kept) 8 else 20), now.gid);
                try testing.expectEqual(@as(u32, 0o640), now.mode & 0o7777);
                try dir.deleteFile(io, "a");
            }
            // With nothing to replace there is no owner to keep.
            _ = try airlock.writeFile(io, dir, "b", "new", .{ .create = .{ .owner = .keep } });
            try testing.expectEqual(@as(u32, 501), (try airlock.stat(io, dir, "b", .{})).uid);
        }
    };
    try testing.expect(sim.run(Run.run, .{sim.io()}) == .finished);
}

test "an owner that may not be given fails the create, with nothing changed" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.set_owner, .PERM)} });
    defer h.destroy();
    try testing.expectError(error.OwnerNotKept, airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .create = .{ .owner = .keep } }));
    try testing.expectEqual(1, h.count(.set_owner));
    try testing.expectEqual(1, (try s.entries("")).count);
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("old", s.read("a", &buffer).?);
}

test "a group kept alone, and neither kept: the permissions give nobody more" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const Case = struct { refused: u32, mode: u32 };
    for ([_]Case{ .{ .refused = 0, .mode = 0o664 }, .{ .refused = 1, .mode = 0o664 }, .{ .refused = 2, .mode = 0o644 } }) |c| {
        try s.write("a", "old");
        try s.dir().setFilePermissions(testing.io, "a", .fromMode(0o664), .{});
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        const plan = [_]seam.Plan.Entry{ seam.fail(.set_owner, 1, .PERM), seam.fail(.set_owner, 2, .PERM) };
        h.setPlan(plan[0..c.refused]);
        _ = try airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .create = .{ .owner = .keep_if_allowed } });
        try testing.expectEqual(@min(c.refused + 1, 2), h.count(.set_owner));
        try testing.expectEqual(c.mode, try modeOf(s.dir(), "a"));
    }
}

test "the temp is its owner's alone until it has its group" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    try s.dir().setFilePermissions(testing.io, "a", .fromMode(0o664), .{});
    // Stopped at the owner, the temp left behind: its mode is the create's.
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.fail(.set_owner, 1, .IO), seam.fail(.unlink, 1, .ACCES) } });
    defer h.destroy();
    var diagnostics: airlock.Diagnostics = .{};
    try testing.expectError(error.InputOutput, airlock.create(h.io(), s.dir(), "a", .{ .owner = .keep, .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.LeftError, error.AccessDenied), diagnostics.left);
    var it = s.dir().iterate();
    while (try it.next(testing.io)) |entry| {
        if (std.mem.eql(u8, entry.name, "a")) continue;
        try testing.expectEqual(@as(u32, 0o600), try modeOf(s.dir(), entry.name));
    }
}

test "a clone in the temp's place is given its owner again" {
    if (!os.isDarwin()) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("src", "new");
    try s.write("a", "old");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const copied = try airlock.copyFile(h.io(), s.dir(), "src", s.dir(), "a", .{ .owner = .keep });
    try testing.expectEqual(@as(u32, if (copied.by == .clone) 2 else 1), h.count(.set_owner));
}

test "on Windows an owner cannot be kept, which is said or let go as asked" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    _ = try airlock.writeFile(io, s.dir(), "a", "old", .{ .create = .{ .owner = .keep } });
    try testing.expectError(error.OwnerNotKept, airlock.writeFile(io, s.dir(), "a", "new", .{ .create = .{ .owner = .keep } }));
    _ = try airlock.writeFile(io, s.dir(), "a", "new", .{ .create = .{ .owner = .keep_if_allowed } });
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("new", s.read("a", &buffer).?);
}
