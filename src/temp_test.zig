//! `TempDir` and `TempFile`: private, removed whole, and never through a link.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;

const is_windows = builtin.target.os.tag == .windows;

fn modeOf(dir: Io.Dir, name: []const u8) !u32 {
    return @intCast((try dir.statFile(testing.io, name, .{ .follow_symlinks = false })).permissions.toMode() & 0o777);
}

test "a temporary folder is its user's alone, and goes with all that is in it" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var t = try airlock.tempDir(io, s.dir(), .{ .prefix = "work-" });
    defer t.deinit(io);
    try testing.expect(std.mem.startsWith(u8, t.name(), "work-"));
    try testing.expectEqual(5 + 26, t.name().len);
    if (!is_windows) try testing.expectEqual(0o700, try modeOf(s.dir(), t.name()));
    try t.dir().createDirPath(io, "a/b/c/d/e");
    try t.dir().createDirPath(io, "a/b2/c");
    for ([_][]const u8{ "f", "a/f", "a/b/f", "a/b/c/d/e/f", "a/b2/c/f" }) |path| {
        try t.dir().writeFile(io, .{ .sub_path = path, .data = path });
    }
    try t.remove(io);
    try testing.expectEqual(0, (try s.entries("")).count);
    // Nothing is left to do.
    try t.remove(io);
}

test "a temporary folder deeper than a path may be long is removed" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var t = try airlock.tempDir(io, s.dir(), .{});
    defer t.deinit(io);
    const name: [200]u8 = @splat('d');
    {
        var deepest = try t.dir().openDir(io, ".", .{});
        // Windows moves no directory that holds an open one.
        defer deepest.close(io);
        // Windows takes no path past its limit even through a handle's own.
        for (0..if (is_windows) 20 else 60) |_| {
            try deepest.createDir(io, &name, .default_dir);
            const next = try deepest.openDir(io, &name, .{});
            deepest.close(io);
            deepest = next;
        }
    }
    try t.remove(io);
    try testing.expectEqual(0, (try s.entries("")).count);
}

test "removing a temporary folder never follows a link out of it" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.dir().createDirPath(io, "outside/deep");
    try s.write("outside/kept", "1");
    try s.write("outside/deep/kept", "1");
    var t = try airlock.tempDir(io, s.dir(), .{});
    defer t.deinit(io);
    try t.dir().createDirPath(io, "x/y");
    const links = [_]struct { []const u8, []const u8 }{ .{ "../outside", "up" }, .{ "../../outside", "x/up" }, .{ "../../../outside/deep", "x/y/up" } };
    for (links) |link| {
        t.dir().symLink(io, link[0], link[1], .{ .is_directory = true }) catch |err| switch (err) {
            // Windows without the right to make links.
            error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
            else => |e| return e,
        };
    }
    try t.dir().symLink(io, "../outside/kept", "file", .{});
    try t.remove(io);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("outside/kept", &buffer).?);
    try testing.expectEqualStrings("1", s.read("outside/deep/kept", &buffer).?);
    try testing.expectEqual(1, (try s.entries("")).count);
}

test "a temporary folder kept stays with what is in it, and a moved one is the same" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var first = try airlock.tempDir(io, s.dir(), .{});
    try first.dir().writeFile(io, .{ .sub_path = "f", .data = "1" });
    var t = first.move();
    t.keep(io);
    // Neither removes it now.
    try t.remove(io);
    t.deinit(io);
    var dir = try s.dir().openDir(io, t.name(), .{});
    defer dir.close(io);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", try dir.readFile(io, "f", &buffer));
}

test "what cannot be removed keeps the folder, says why, and goes once it can" {
    if (is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.unlink, .ACCES)} });
    defer h.destroy();
    const io = h.io();
    var t = try airlock.tempDir(io, s.dir(), .{});
    defer t.deinit(io);
    try t.dir().createDirPath(testing.io, "empty");
    try t.dir().writeFile(testing.io, .{ .sub_path = "f", .data = "1" });
    try testing.expectError(error.AccessDenied, t.remove(io));
    // The rest went.
    try testing.expectError(error.FileNotFound, t.dir().statFile(testing.io, "empty", .{}));
    _ = try t.dir().statFile(testing.io, "f", .{});
    h.setPlan(&.{});
    try t.remove(io);
    try testing.expectEqual(0, (try s.entries("")).count);
}

test "a folder that cannot be opened is not left, and a taken name is drawn again" {
    if (is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.fail(.make_dir, 1, .EXIST), seam.fail(.open_dir, 1, .MFILE) } });
    defer h.destroy();
    try testing.expectError(error.ProcessFdQuotaExceeded, airlock.tempDir(h.io(), s.dir(), .{}));
    try testing.expectEqual(2, h.count(.make_dir));
    try testing.expectEqual(0, (try s.entries("")).count);
    // One that cannot be removed either is there still, and the caller is told.
    h.setPlan(&.{ seam.fail(.open_dir, 1, .MFILE), seam.fail(.remove_dir, 1, .ACCES) });
    try testing.expectError(error.FolderLeft, airlock.tempDir(h.io(), s.dir(), .{}));
    try testing.expectEqual(1, (try s.entries("")).count);
    // One that another took away meanwhile is not.
    h.setPlan(&.{ seam.fail(.open_dir, 1, .MFILE), seam.fail(.remove_dir, 1, .NOENT) });
    try testing.expectError(error.ProcessFdQuotaExceeded, airlock.tempDir(h.io(), s.dir(), .{}));
    // A file system that says every name is taken is not asked for ever.
    h.setPlan(&.{seam.always(.make_dir, .EXIST)});
    try testing.expectError(error.PathAlreadyExists, airlock.tempDir(h.io(), s.dir(), .{}));
}

test "a prefix that is a path or too long is refused, for a folder and for a file" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    for ([_][]const u8{ "a/b", "../x", &@as([33]u8, @splat('p')) }) |prefix| {
        try testing.expectError(error.BadPathName, airlock.tempDir(io, s.dir(), .{ .prefix = prefix }));
        try testing.expectError(error.BadPathName, airlock.tempFile(io, s.dir(), .{ .prefix = prefix }));
    }
    try testing.expectEqual(0, (try s.entries("")).count);
}

test "a temporary file is its user's alone, read and written, and goes" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var t = try airlock.tempFile(io, s.dir(), .{});
    defer t.deinit(io);
    if (!is_windows) try testing.expectEqual(0o600, try modeOf(s.dir(), t.name()));
    try t.file().writePositionalAll(io, "bytes", 0);
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("bytes", buffer[0..try t.file().readPositionalAll(io, &buffer, 0)]);
    try t.remove(io);
    try testing.expectEqual(0, (try s.entries("")).count);

    var kept = try airlock.tempFile(io, s.dir(), .{ .prefix = "keep-" });
    kept.keep(io);
    kept.deinit(io);
    _ = try s.dir().statFile(io, kept.name(), .{});
}

test "an unnamed file is read and written, and leaves nothing once it is closed" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const file = try airlock.unnamedFile(io, s.dir());
    {
        defer file.close(io);
        if (!is_windows) try testing.expectEqual(0, (try s.entries("")).count);
        try file.writePositionalAll(io, "bytes", 0);
        var buffer: [8]u8 = undefined;
        try testing.expectEqualStrings("bytes", buffer[0..try file.readPositionalAll(io, &buffer, 0)]);
    }
    try testing.expectEqual(0, (try s.entries("")).count);
}

test "an unnamed file whose name cannot be removed is not handed out" {
    if (is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.unlink, 1, .ACCES)} });
    defer h.destroy();
    try testing.expectError(error.AccessDenied, airlock.unnamedFile(h.io(), s.dir()));
    try testing.expectEqual(0, (try s.entries("")).count);
}

test "the system's folder for temporary files is read from the environment" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    const none: ?[]const u8 = if (is_windows) null else "/tmp";
    try testing.expectEqualDeep(none, airlock.TempDir.systemPath(&environ));
    const last = if (is_windows) "USERPROFILE" else "TMPDIR";
    try environ.put(last, "");
    try testing.expectEqualDeep(none, airlock.TempDir.systemPath(&environ));
    try environ.put(last, "/var/folders/x");
    try testing.expectEqualStrings("/var/folders/x", airlock.TempDir.systemPath(&environ).?);
    if (!is_windows) return;
    try environ.put("TMP", "D:\\tmp");
    try testing.expectEqualStrings("D:\\tmp", airlock.TempDir.systemPath(&environ).?);
}
