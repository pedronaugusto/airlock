//! `CreateOptions.links`: a link at the destination replaced, or what it
//! leads to.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;

const is_windows = builtin.target.os.tag == .windows;

/// `name`, a link to `target`; without the right to make links on Windows the test is skipped.
fn link(dir: Io.Dir, target: []const u8, name: []const u8) !void {
    dir.symLink(testing.io, target, name, .{}) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => return if (is_windows) error.SkipZigTest else err,
        else => |e| return e,
    };
}

fn follow(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8) !void {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    _ = try airlock.writeFile(io, dir, name, bytes, .{ .create = .{ .links = .{ .follow = &buffer } } });
}

fn kindOf(dir: Io.Dir, name: []const u8) !Io.File.Kind {
    return (try dir.statFile(testing.io, name, .{ .follow_symlinks = false })).kind;
}

test "a link's target is replaced through every link to it, and the links stay" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.dir().createDirPath(io, "store/deep");
    try s.dir().createDirPath(io, "etc");
    try s.write("store/deep/conf", "old");
    try link(s.dir(), "../store/hop", "etc/conf");
    try link(s.dir(), "deep/conf", "store/hop");
    try follow(io, s.dir(), "etc/conf", "new");
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("new", s.read("store/deep/conf", &buffer).?);
    try testing.expectEqual(Io.File.Kind.sym_link, try kindOf(s.dir(), "etc/conf"));
    try testing.expectEqual(Io.File.Kind.sym_link, try kindOf(s.dir(), "store/hop"));
    // Without it the link is the name that is replaced.
    _ = try airlock.writeFile(io, s.dir(), "etc/conf", "own", .{});
    try testing.expectEqual(Io.File.Kind.file, try kindOf(s.dir(), "etc/conf"));
    try testing.expectEqualStrings("new", s.read("store/deep/conf", &buffer).?);
}

test "a target relative to a directory that is itself reached by a link is found as the system finds it" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.dir().createDirPath(io, "real/inner");
    try s.write("real/conf", "old");
    try s.write("conf", "not this one");
    s.dir().symLink(io, "real/inner", "way", .{ .is_directory = true }) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => return if (is_windows) error.SkipZigTest else err,
        else => |e| return e,
    };
    // `..` of `way` is `real`, not the scratch directory.
    try link(s.dir(), "../conf", "real/inner/link");
    try follow(io, s.dir(), "way/link", "new");
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("new", s.read("real/conf", &buffer).?);
    try testing.expectEqualStrings("not this one", s.read("conf", &buffer).?);
    try testing.expectEqual(Io.File.Kind.sym_link, try kindOf(s.dir(), "real/inner/link"));
}

test "an absolute target is replaced, and one that is not there is made" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("target", "old");
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const target = path[0..try s.dir().realPathFile(io, "target", &path)];
    try link(s.dir(), target, "absolute");
    try follow(io, s.dir(), "absolute", "new");
    try link(s.dir(), "missing", "dangling");
    try follow(io, s.dir(), "dangling", "made");
    // No link at all: the name itself.
    try follow(io, s.dir(), "plain", "1");
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("new", s.read("target", &buffer).?);
    try testing.expectEqualStrings("made", s.read("missing", &buffer).?);
    try testing.expectEqualStrings("1", s.read("plain", &buffer).?);
}

test "a ring of links, a buffer too small and a link to a directory are errors with nothing changed" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try link(s.dir(), "b", "a");
    try link(s.dir(), "a", "b");
    try link(s.dir(), "a-target-longer-than-the-buffer", "long");
    try link(s.dir(), "..", "up");
    const before = (try s.entries("")).count;
    try testing.expectError(error.SymLinkLoop, follow(io, s.dir(), "a", "new"));
    var small: [8]u8 = undefined;
    try testing.expectError(error.NameTooLong, airlock.create(io, s.dir(), "long", .{ .links = .{ .follow = &small } }));
    try testing.expectError(error.NameTooLong, airlock.create(io, s.dir(), "long", .{ .links = .{ .follow = &.{} } }));
    try testing.expectError(error.BadPathName, follow(io, s.dir(), "up", "new"));
    try testing.expectEqual(before, (try s.entries("")).count);
}

test "a copy goes where its destination leads, and a pending retried or batched keeps the target" {
    if (is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "d");
    try s.write("src", "copy");
    try s.write("d/t", "old");
    try link(s.dir(), "d/t", "link");
    var path: [64]u8 = undefined;
    _ = try airlock.copyFile(testing.io, s.dir(), "src", s.dir(), "link", .{ .links = .{ .follow = &path } });
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("copy", s.read("d/t", &buffer).?);

    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.rename, 1, .ACCES)} });
    defer h.destroy();
    const io = h.io();
    var p = try airlock.create(io, s.dir(), "link", .{ .links = .{ .follow = &path } });
    defer p.discard(io);
    try p.file().writePositionalAll(io, "new", 0);
    try testing.expectError(error.AccessDenied, p.commit(io, .{}));
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &p, .replace);
    _ = try batch.commit(io, .{});
    try testing.expectEqualStrings("new", s.read("d/t", &buffer).?);
    try testing.expectEqual(Io.File.Kind.sym_link, try kindOf(s.dir(), "link"));
}
