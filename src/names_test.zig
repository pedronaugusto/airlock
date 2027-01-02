//! `rename`, `renamePreserve`, `remove` and `FileId`.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");
const Parent = @import("held.zig").Parent;
const seam = @import("airlock.testing");
const Seam = seam.Seam;
const shakedown = @import("shakedown");
const expectCalls = harness.expectCalls;

const os = builtin.target.os.tag;
const is_windows = os == .windows;
const is_linux = os == .linux;
const is_darwin = os.isDarwin();
const is_tested_os = is_linux or is_darwin or is_windows;

test "a rename within one directory syncs it once; across two, both" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    try s.dir().createDirPath(testing.io, "sub");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    try testing.expectEqual(airlock.Reached.full, try airlock.rename(io, s.dir(), "a", s.dir(), "b", .{}));
    try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));
    h.reset();
    try testing.expectEqual(airlock.Reached.full, try airlock.rename(io, s.dir(), "b", s.dir(), "sub/c", .{}));
    // sub/ received the name and the root lost it: both are synced.
    try testing.expectEqual(@as(u32, 2), h.count(.sync_dir));
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("sub/c", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("b", &buffer));
    h.reset();
    // A rename with no sync syncs nothing, and has no sync that can fail.
    try airlock.renameUnsynced(io, s.dir(), "sub/c", s.dir(), "d", .fromMilliseconds(2000));
    try testing.expectEqual(@as(u32, 0), h.count(.sync_dir));
    try testing.expectEqualStrings("1", s.read("d", &buffer).?);
}

test "a rename replaces, and a missing source is FileNotFound" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "new");
    try s.write("b", "old");
    _ = try airlock.rename(testing.io, s.dir(), "a", s.dir(), "b", .{});
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("new", s.read("b", &buffer).?);
    try testing.expectError(error.FileNotFound, airlock.rename(testing.io, s.dir(), "gone", s.dir(), "b", .{}));
}

test "a directory renamed under a name that ends in a separator syncs the directories that hold the names" {
    if (!is_linux and !is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ "a/x", "b", "c" }) |name| try s.dir().createDirPath(testing.io, name);
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    try testing.expectEqual(airlock.Reached.full, try airlock.rename(io, s.dir(), "a/x", s.dir(), "b/y/", .{}));
    var opened: [2][]const u8 = undefined;
    var n: usize = 0;
    for (h.fio.trace().records()) |r| {
        const f = r.event.foreign orelse continue;
        if (f.call != @backingInt(seam.Call.open_dir)) continue;
        opened[n] = r.event.subject.path.?;
        n += 1;
    }
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("b", opened[0]);
    try testing.expectEqualStrings("a", opened[1]);
    try testing.expectEqual(@as(u32, 2), h.count(.sync_dir));
    // The old name's directory is still there to sync, though the name is not.
    try testing.expectEqual(airlock.Reached.full, try airlock.rename(io, s.dir(), "b/y/", s.dir(), "b/z", .{}));
    try testing.expectEqual(airlock.Reached.full, try airlock.renamePreserve(io, s.dir(), "c/", s.dir(), "d//", .{}));
    try s.dir().access(testing.io, "b/z", .{});
    try s.dir().access(testing.io, "d", .{});
}

/// The call a rename that preserves makes first.
const preserving: seam.Call = if (is_windows) .win_rename_ex else .rename_noreplace;

test "renamePreserve moves a file or a directory to a free name, and syncs as a rename does" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    try s.dir().createDirPath(testing.io, "sub");
    try s.dir().createDirPath(testing.io, "d");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    try testing.expectEqual(airlock.Reached.full, try airlock.renamePreserve(io, s.dir(), "a", s.dir(), "b", .{}));
    try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));
    h.reset();
    // The same base in another directory is another name.
    try testing.expectEqual(airlock.Reached.full, try airlock.renamePreserve(io, s.dir(), "b", s.dir(), "sub/b", .{}));
    try testing.expectEqual(@as(u32, 2), h.count(.sync_dir));
    h.reset();
    // A directory moves as a file does.
    try testing.expectEqual(airlock.Reached.full, try airlock.renamePreserve(io, s.dir(), "d", s.dir(), "sub/d", .{}));
    try testing.expectEqual(@as(u32, 2), h.count(.sync_dir));
    (try s.dir().openDir(testing.io, "sub/d", .{})).close(testing.io);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("sub/b", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("a", &buffer));
    try testing.expectEqual(@as(?[]const u8, null), s.read("b", &buffer));
    try testing.expectError(error.FileNotFound, airlock.renamePreserve(io, s.dir(), "gone", s.dir(), "new", .{}));
}

test "renamePreserve leaves whatever is at the new name, and says PathAlreadyExists for each" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("a", "1");
    try s.write("b", "2");
    try s.dir().createDirPath(io, "d");
    try s.dir().createDirPath(io, "e");
    try airlock.hardLink(io, s.dir(), "a", s.dir(), "second");
    try airlock.hardLink(io, s.dir(), "a", s.dir(), "d/a");
    if (!is_windows) try s.dir().symLink(io, "nothing", "dangling", .{});
    const before = (try s.entries(".")).count;
    const Pair = struct { from: []const u8, to: []const u8 };
    for ([_]Pair{
        .{ .from = "a", .to = "b" },
        .{ .from = "a", .to = "d" },
        .{ .from = "d", .to = "b" },
        .{ .from = "d", .to = "e" },
        .{ .from = "a", .to = if (is_windows) "b" else "dangling" },
        // The file itself, by its name, the name by another path, and its
        // other links.
        .{ .from = "a", .to = "a" },
        .{ .from = "a", .to = "./a" },
        .{ .from = "a", .to = "d/../a" },
        .{ .from = "d", .to = "d" },
        .{ .from = "a", .to = "second" },
        .{ .from = "a", .to = "d/a" },
    }) |pair| {
        const result = airlock.renamePreserve(io, s.dir(), pair.from, s.dir(), pair.to, .{});
        testing.expectError(error.PathAlreadyExists, result) catch |err| {
            std.debug.print("{s} to {s}\n", .{ pair.from, pair.to });
            return err;
        };
    }
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(before, (try s.entries(".")).count);
    for ([_][]const u8{ "a", "second", "d/a" }) |name| try testing.expectEqualStrings("1", s.read(name, &buffer).?);
    try testing.expectEqualStrings("2", s.read("b", &buffer).?);
    // A source that is not there is that, whatever is at the new name.
    try testing.expectError(error.FileNotFound, airlock.renamePreserve(io, s.dir(), "gone", s.dir(), "b", .{}));
}

test "renamePreserve says a name is taken where the system answers for something else first" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    try s.write("b", "2");
    const devices: seam.Code = if (is_windows) .NOT_SAME_DEVICE else .XDEV;
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    for ([_]seam.Code{ devices, denied }) |code| {
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(preserving, code)} });
        defer h.destroy();
        try testing.expectError(error.PathAlreadyExists, airlock.renamePreserve(h.io(), s.dir(), "a", s.dir(), "b", .{}));
        // Asked once: nothing is waited for while the name is taken.
        try testing.expectEqual(@as(u32, 1), h.count(preserving));
        const free = airlock.renamePreserve(h.io(), s.dir(), "a", s.dir(), "c", .{ .busy_deadline = .zero });
        try testing.expectError(if (code == devices) error.CrossDevice else error.AccessDenied, free);
    }
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("a", &buffer).?);
    try testing.expectEqualStrings("2", s.read("b", &buffer).?);
}

test "renamePreserve does not call a busy name taken when it is the file's own in another case" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(preserving, .SHARING_VIOLATION)} });
    defer h.destroy();
    try testing.expectError(error.FileBusy, airlock.renamePreserve(h.io(), s.dir(), "a", s.dir(), "A", .{ .busy_deadline = .zero }));
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("a", &buffer).?);
}

test "renamePreserve without the system's own rename links and removes, and refuses without links" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    try s.write("taken", "2");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.rename_noreplace, .INVAL)} });
    defer h.destroy();
    try testing.expectEqual(airlock.Reached.full, try airlock.renamePreserve(h.io(), s.dir(), "a", s.dir(), "b", .{}));
    try testing.expectEqual(@as(u32, 1), h.count(.link));
    try testing.expectEqual(@as(u32, 1), h.count(.unlink));
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("a", &buffer));
    try testing.expectError(error.PathAlreadyExists, airlock.renamePreserve(h.io(), s.dir(), "b", s.dir(), "taken", .{}));

    const nolink = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{
        seam.always(.rename_noreplace, .INVAL),
        seam.always(.link, .PERM),
    } });
    defer nolink.destroy();
    try testing.expectError(error.PathAlreadyExists, airlock.renamePreserve(nolink.io(), s.dir(), "b", s.dir(), "taken", .{}));
    try testing.expectError(error.OperationUnsupported, airlock.renamePreserve(nolink.io(), s.dir(), "b", s.dir(), "c", .{}));
    try testing.expectEqual(@as(u32, 0), nolink.count(.rename) + nolink.count(.unlink));
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
    try testing.expectEqualStrings("2", s.read("taken", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("c", &buffer));
}

test "renamePreserve takes its link away when the old name cannot be removed, and says so when it cannot" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.always(.rename_noreplace, .INVAL), seam.fail(.unlink, 1, .ACCES) } });
    defer h.destroy();
    var diagnostics: airlock.Diagnostics = .{};
    try testing.expectError(error.AccessDenied, airlock.renamePreserve(h.io(), s.dir(), "a", s.dir(), "b", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.LeftError, null), diagnostics.left);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("a", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("b", &buffer));

    const stuck = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.always(.rename_noreplace, .INVAL), seam.always(.unlink, .PERM) } });
    defer stuck.destroy();
    try testing.expectError(error.PermissionDenied, airlock.renamePreserve(stuck.io(), s.dir(), "a", s.dir(), "b", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.LeftError, error.PermissionDenied), diagnostics.left);
    try testing.expectEqualStrings("1", s.read("a", &buffer).?);
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
}

test "renamePreserveUnsynced moves to a free name and leaves a taken one, and syncs nothing" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    try s.write("b", "2");
    try s.dir().createDirPath(testing.io, "sub");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    // An empty directory is no more replaced than a file, nor is the file itself.
    for ([_][]const u8{ "b", "sub", "a" }) |taken| {
        try testing.expectError(error.PathAlreadyExists, airlock.renamePreserveUnsynced(io, s.dir(), "a", s.dir(), taken, .zero));
    }
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("a", &buffer).?);
    try testing.expectEqualStrings("2", s.read("b", &buffer).?);
    try testing.expectError(error.FileNotFound, airlock.renamePreserveUnsynced(io, s.dir(), "gone", s.dir(), "c", .zero));
    try airlock.renamePreserveUnsynced(io, s.dir(), "a", s.dir(), "sub/c", .zero);
    try airlock.renamePreserveUnsynced(io, s.dir(), "sub", s.dir(), "moved", .zero);
    try testing.expectEqualStrings("1", s.read("moved/c", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("a", &buffer));
    try testing.expectEqual(@as(u32, 0), h.count(.sync_dir));
}

test "a rename that preserves moves a read-only file, synced or not" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const file = try s.dir().openFile(testing.io, "a", .{ .mode = .read_write });
    defer file.close(testing.io);
    const was = (try file.stat(testing.io)).permissions;
    // std's own `setReadOnly` does not compile for Windows.
    const read_only: Io.File.Permissions = if (is_windows) @fromBackingInt(1) else was.setReadOnly(true); // FILE_ATTRIBUTE_READONLY
    try file.setPermissions(testing.io, read_only);
    // Writable again, so that the directory can be removed.
    defer file.setPermissions(testing.io, was) catch {};
    var buffer: [4]u8 = undefined;
    try airlock.renamePreserveUnsynced(testing.io, s.dir(), "a", s.dir(), "b", .zero);
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
    _ = try airlock.renamePreserve(testing.io, s.dir(), "b", s.dir(), "c", .{ .busy_deadline = .zero });
    try testing.expectEqualStrings("1", s.read("c", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("a", &buffer));
    try testing.expectEqual(@as(?[]const u8, null), s.read("b", &buffer));
}

test "renamePreserveUnsynced links and removes where a file system says it has no such rename, and leaves one name" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    try s.write("taken", "2");
    // What macOS answers there, where Linux says `EINVAL`.
    const none = seam.always(.rename_noreplace, .OPNOTSUPP);
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{none} });
    defer h.destroy();
    const io = h.io();
    var buffer: [4]u8 = undefined;
    try testing.expectError(error.PathAlreadyExists, airlock.renamePreserveUnsynced(io, s.dir(), "a", s.dir(), "taken", .zero));
    try testing.expectEqualStrings("2", s.read("taken", &buffer).?);
    try airlock.renamePreserveUnsynced(io, s.dir(), "a", s.dir(), "b", .zero);
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("a", &buffer));

    // The old name does not go: the new one does.
    h.setPlan(&.{ none, seam.fail(.unlink, 1, .ACCES) });
    try testing.expectError(error.AccessDenied, airlock.renamePreserveUnsynced(io, s.dir(), "b", s.dir(), "c", .zero));
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("c", &buffer));

    // No links either: nothing is renamed.
    h.setPlan(&.{ none, seam.always(.link, .OPNOTSUPP) });
    try testing.expectError(error.OperationUnsupported, airlock.renamePreserveUnsynced(io, s.dir(), "b", s.dir(), "c", .zero));
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
    try testing.expectEqual(@as(?[]const u8, null), s.read("c", &buffer));
}

test "a directory sync that fails after a rename that preserves is PublishedNotDurable" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.sync_dir, seam.io_error)} });
    defer h.destroy();
    var diagnostics: airlock.Diagnostics = .{};
    try testing.expectError(error.PublishedNotDurable, airlock.renamePreserve(h.io(), s.dir(), "a", s.dir(), "b", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.SyncAfterError, error.InputOutput), diagnostics.cause);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
}

test "a seam over a simulation without a disk is refused, and nothing reaches the system" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = null, .watchdog = null });
    defer sim.deinit();
    try testing.expectError(error.SimulationWithoutDisk, Seam.create(testing.allocator, sim.io(), .{}));
}

test "remove syncs the directory that held the name, even while the file is open" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "sub");
    try s.write("sub/a", "1");
    const held = try s.dir().openFile(testing.io, "sub/a", .{});
    defer held.close(testing.io);
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    try testing.expectEqual(airlock.Reached.full, try airlock.remove(h.io(), s.dir(), "sub/a", .{}));
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), s.read("sub/a", &buffer));
    try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));
    try testing.expectError(error.FileNotFound, airlock.remove(h.io(), s.dir(), "sub/a", .{}));
}

test "a file at a drive's root is in the root, not in the drive's current directory" {
    if (!is_windows) return error.SkipZigTest;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const root = try airlock.FileId.ofPath(io, cwd, "C:\\", .{});
    for ([_][]const u8{ "C:\\x", "C:/x", "\\\\?\\C:\\x" }) |path| {
        var parent = try Parent.open(io, cwd, path);
        defer parent.close(io);
        const opened: Io.File = .{ .handle = parent.dir().handle, .flags = .{ .nonblocking = false } };
        try testing.expect(root.eql(try airlock.FileId.of(io, opened)));
    }
}

test "a drive's name after a directory is no name in it on Windows, and nothing is made" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.dir().createDirPath(io, "sub");
    try testing.expectError(error.BadPathName, airlock.writeFile(io, s.dir(), "sub\\C:x", "1", .{}));
    try testing.expectError(error.BadPathName, airlock.lock(io, s.dir(), "sub/C:x", .{}));
    try testing.expectError(error.BadPathName, airlock.symLink(io, s.dir(), "target", "sub/C:x", .{}));
    var sub = try s.dir().openDir(io, "sub", .{ .iterate = true });
    defer sub.close(io);
    var it = sub.iterate();
    try testing.expectEqual(null, try it.next(io));
}

test "remove leaves a directory, an empty one too, and says so" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.dir().createDirPath(io, "d");
    // macOS answers for a directory as it does for a file it protects.
    const refused: anyerror = if (is_darwin) error.PermissionDenied else error.IsDir;
    try testing.expectError(refused, airlock.remove(io, s.dir(), "d", .{}));
    (try s.dir().openDir(io, "d", .{})).close(io);
    // A link to a directory is a name of its own, and goes.
    s.dir().symLink(io, "d", "to-d", .{ .is_directory = true }) catch |err| switch (err) {
        // Windows without the right to make links.
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    _ = try airlock.remove(io, s.dir(), "to-d", .{});
    try testing.expectEqual(@as(usize, 1), (try s.entries("d")).count);
    try testing.expectEqual(@as(usize, 1), (try s.entries("d")).prefixed);
}

test "a refused directory sync after a rename leaves it ordered" {
    if (!is_linux) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.sync_dir, .INVAL)} });
    defer h.destroy();
    try testing.expectEqual(airlock.Reached.ordered, try airlock.rename(h.io(), s.dir(), "a", s.dir(), "b", .{}));
    try testing.expectEqual(airlock.Reached.ordered, try airlock.remove(h.io(), s.dir(), "b", .{}));
}

test "a link whose directory sync is refused is written at best, or refused before its rename" {
    if (!is_linux) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.sync_dir, .INVAL)} });
    defer h.destroy();
    try testing.expectError(error.LevelUnavailable, airlock.symLinkOrRefuse(h.io(), s.dir(), "target", "current", .{}));
    try testing.expectEqual(@as(u32, 0), h.count(.rename));
    const listed = try s.entries(".");
    try testing.expectEqual(@as(usize, 0), listed.count);
    try testing.expect(!(try airlock.symLink(h.io(), s.dir(), "target", "current", .{})).atLeast(.ordered));
    try testing.expectEqual(@as(u32, 1), h.count(.rename));
}

test "two handles to one file are one file; two files are two" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("one", "1");
    try s.write("two", "2");
    const one = try s.dir().openFile(io, "one", .{});
    defer one.close(io);
    const again = try s.dir().openFile(io, "one", .{});
    defer again.close(io);
    const two = try s.dir().openFile(io, "two", .{});
    defer two.close(io);
    const a = try airlock.FileId.of(io, one);
    try testing.expect(a.eql(try airlock.FileId.of(io, again)));
    const b = try airlock.FileId.of(io, two);
    try testing.expect(!a.eql(b));
    try testing.expectEqual(a.volume, b.volume);
    const dir_file: Io.File = .{ .handle = s.dir().handle, .flags = .{ .nonblocking = false } };
    try testing.expect(!a.eql(try airlock.FileId.of(io, dir_file)));
}

test "a path names what a handle to it is open on, file or directory" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("one", "1");
    try s.dir().createDirPath(io, "sub");
    const one = try s.dir().openFile(io, "one", .{});
    defer one.close(io);
    const sub = try s.dir().openDir(io, "sub", .{ .iterate = true });
    defer sub.close(io);
    try testing.expect((try airlock.FileId.ofPath(io, s.dir(), "one", .{})).eql(try airlock.FileId.of(io, one)));
    const sub_file: Io.File = .{ .handle = sub.handle, .flags = .{ .nonblocking = false } };
    try testing.expect((try airlock.FileId.ofPath(io, s.dir(), "sub", .{})).eql(try airlock.FileId.of(io, sub_file)));
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const absolute = buffer[0..try s.dir().realPathFile(io, "one", &buffer)];
    try testing.expect((try airlock.FileId.ofPath(io, Io.Dir.cwd(), absolute, .{})).eql(try airlock.FileId.of(io, one)));
    try testing.expectError(error.FileNotFound, airlock.FileId.ofPath(io, s.dir(), "gone", .{}));
}

test "a symbolic link is followed unless asked not to" {
    if (is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("target", "1");
    try s.dir().symLink(io, "target", "link", .{});
    const target = try airlock.FileId.ofPath(io, s.dir(), "target", .{});
    try testing.expect(target.eql(try airlock.FileId.ofPath(io, s.dir(), "link", .{})));
    try testing.expect(!target.eql(try airlock.FileId.ofPath(io, s.dir(), "link", .{ .follow_symlinks = false })));
}

test "a socket cannot be opened as a file, and still has an identity" {
    if (is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = buffer[0..try s.dir().realPath(io, &buffer)];
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const sock_path = try std.mem.print(&path_buffer, "{s}/s.sock", .{dir_path});
    if (sock_path.len >= 100) return error.SkipZigTest; // sun_path holds about 104 bytes
    const address = try Io.net.UnixAddress.init(sock_path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const by_path = try airlock.FileId.ofPath(io, Io.Dir.cwd(), sock_path, .{});
    try testing.expect(by_path.eql(try airlock.FileId.ofPath(io, s.dir(), "s.sock", .{})));
}

test "a directory sync that fails after a rename or a remove is PublishedNotDurable" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const io_error: seam.Code = if (is_windows) .IO_DEVICE_ERROR else .IO;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.sync_dir, io_error)} });
    defer h.destroy();
    // The name moved; only its durability is in doubt.
    var diagnostics: airlock.Diagnostics = .{};
    try testing.expectError(error.PublishedNotDurable, airlock.rename(h.io(), s.dir(), "a", s.dir(), "b", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.SyncAfterError, error.InputOutput), diagnostics.cause);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("b", &buffer).?);
    diagnostics = .{};
    try testing.expectError(error.PublishedNotDurable, airlock.remove(h.io(), s.dir(), "b", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.SyncAfterError, error.InputOutput), diagnostics.cause);
    try testing.expectEqual(@as(?[]const u8, null), s.read("b", &buffer));
}

/// The three calls that change a name and sync its directory.
const Change = enum { rename, rename_preserve, remove };

/// Moves `in/a` to `out/b`, or removes it.
fn changeName(change: Change, io: Io, dir: Io.Dir, options: airlock.RenameOptions) !airlock.Reached {
    return switch (change) {
        .rename => airlock.rename(io, dir, "in/a", dir, "out/b", options),
        .rename_preserve => airlock.renamePreserve(io, dir, "in/a", dir, "out/b", options),
        .remove => airlock.remove(io, dir, "in/a", options),
    };
}

test "a directory that cannot be opened fails a rename or a remove with nothing changed" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ "in", "out" }) |name| try s.dir().createDirPath(testing.io, name);
    try s.write("in/a", "1");
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    const Case = struct { change: Change, open: u32 };
    var buffer: [4]u8 = undefined;
    for ([_]Case{
        .{ .change = .rename, .open = 1 },
        .{ .change = .rename, .open = 2 },
        .{ .change = .rename_preserve, .open = 1 },
        .{ .change = .rename_preserve, .open = 2 },
        .{ .change = .remove, .open = 1 },
    }) |case| {
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.open_dir, case.open, denied)} });
        defer h.destroy();
        var diagnostics: airlock.Diagnostics = .{};
        try testing.expectError(error.AccessDenied, changeName(case.change, h.io(), s.dir(), .{ .diagnostics = &diagnostics }));
        try testing.expectEqual(@as(?airlock.SyncAfterError, null), diagnostics.cause);
        try testing.expectEqual(@as(u32, 0), h.syncs());
        try testing.expectEqualStrings("1", s.read("in/a", &buffer).?);
        try testing.expectEqual(@as(?[]const u8, null), s.read("out/b", &buffer));
    }
    // What is at the new name is said all the same.
    try s.write("out/b", "2");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.open_dir, 1, denied)} });
    defer h.destroy();
    try testing.expectError(error.PathAlreadyExists, changeName(.rename_preserve, h.io(), s.dir(), .{}));
    try testing.expectEqualStrings("2", s.read("out/b", &buffer).?);
}

test "a rename or a remove opens the directories it syncs before it changes a name in them" {
    if (!is_tested_os) return error.SkipZigTest;
    for ([_]Change{ .rename, .rename_preserve, .remove }) |change| {
        var s: harness.Scratch = .init();
        defer s.cleanup();
        for ([_][]const u8{ "in", "out" }) |name| try s.dir().createDirPath(testing.io, name);
        try s.write("in/a", "1");
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        try testing.expectEqual(airlock.Reached.full, try changeName(change, h.io(), s.dir(), .{}));
        var opened: u32 = 0;
        var changed = false;
        for (h.fio.trace().records()) |r| {
            const f = r.event.foreign orelse continue;
            switch (@as(seam.Call, @fromBackingInt(@as(u8, @intCast(f.call))))) {
                .rename, .rename_noreplace, .win_rename_ex, .link, .unlink, .dispose => {
                    changed = true;
                    // The name alone, in the directory held.
                    try testing.expect(std.mem.findAny(u8, r.event.subject.path.?, "/\\") == null);
                },
                .open_dir => {
                    // Windows opens the held directory itself again, to flush it.
                    if (is_windows and r.event.subject.path.?.len == 0) continue;
                    try testing.expect(!changed);
                    opened += 1;
                },
                else => {},
            }
        }
        try testing.expect(changed);
        try testing.expectEqual(@as(u32, if (change == .remove) 1 else 2), opened);
    }
}

test "a rename to a root changes nothing" {
    if (!is_linux and !is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const io = testing.io;
    try testing.expectError(error.PathAlreadyExists, airlock.renamePreserve(io, s.dir(), "a", s.dir(), "/", .{}));
    if (airlock.rename(io, s.dir(), "a", s.dir(), "/", .{})) |_| return error.TestUnexpectedResult else |err| try testing.expect(err != error.PublishedNotDurable);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("a", &buffer).?);
}

test "makePath creates each missing directory and syncs the one it went into" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    const made = try airlock.makePath(io, s.dir(), "objects/ab/cd", .{});
    try testing.expectEqual(@as(u32, 3), made.created);
    try testing.expect(made.reached.atLeast(.data));
    try testing.expectEqual(@as(u32, 3), h.count(.make_dir));
    // The root, objects/ and objects/ab/ each received a name.
    try testing.expectEqual(@as(u32, 3), h.count(.sync_dir));
    (try s.dir().openDir(testing.io, "objects/ab/cd", .{})).close(testing.io);

    // Only what is missing: objects/ab exists, objects/ab/ef does not.
    h.reset();
    const one = try airlock.makePath(io, s.dir(), "objects/ab/ef/", .{});
    try testing.expectEqual(@as(u32, 1), one.created);
    try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));

    // Nothing missing: nothing created, nothing synced, and nothing claimed.
    h.reset();
    const none = try airlock.makePath(io, s.dir(), "objects/ab", .{});
    try testing.expectEqual(airlock.Made{ .reached = .none, .created = 0 }, none);
    try testing.expectEqual(@as(u32, 0), h.count(.make_dir) + h.count(.sync_dir));

    // A file in the way.
    try s.write("objects/file", "x");
    try testing.expectError(error.NotDir, airlock.makePath(io, s.dir(), "objects/file/x", .{}));
}

test "makePath syncs the names that were there already when asked to" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "objects/ab");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    // The root and objects/ for the names there, objects/ab for the new one.
    const one = try airlock.makePath(io, s.dir(), "objects/./ab//cd", .{ .sync_existing = true });
    try testing.expectEqual(airlock.Made{ .reached = .full, .created = 1 }, one);
    try testing.expectEqual(@as(u32, 3), h.count(.sync_dir));

    // Nothing missing: three names, each synced once.
    h.reset();
    const none = try airlock.makePath(io, s.dir(), "objects/ab/cd/", .{ .sync_existing = true });
    try testing.expectEqual(airlock.Made{ .reached = .full, .created = 0 }, none);
    try testing.expectEqual(@as(u32, 3), h.count(.sync_dir));

    // `..` is no name: objects, ab, and cd in the directory `..` led to.
    try s.dir().createDirPath(testing.io, "objects/cd");
    h.reset();
    _ = try airlock.makePath(io, s.dir(), "objects/ab/../cd", .{ .sync_existing = true });
    try testing.expectEqual(@as(u32, 3), h.count(.sync_dir));

    // A level that syncs nothing syncs none of them.
    h.reset();
    const ordered = try airlock.makePath(io, s.dir(), "objects/ab", .{ .sync_existing = true, .sync = .{ .level = .ordered } });
    try testing.expectEqual(airlock.Made{ .reached = .none, .created = 0 }, ordered);
    try testing.expectEqual(@as(u32, 0), h.count(.sync_dir));
}

test "makePath passes over a directory it may not open, and says so; a failed sync is an error" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "a/b");
    // Refused every time: the directory b is in, and on Windows, where it is
    // opened again for the sync, the one a is in.
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    for (@as([]const []const u8, if (is_windows) &.{ "a", "" } else &.{"a"})) |name| {
        const refused = try existingWith(&s, openOf(name, denied, 0));
        try testing.expectEqual(airlock.Made{ .reached = .full, .created = 0, .unsynced = 1 }, try refused.made);
        // Another user's directory is not waited for.
        try testing.expectEqual(@as(u64, 0), refused.sleeps);
    }

    const io_error: seam.Code = if (is_windows) .IO_DEVICE_ERROR else .IO;
    for (1..3) |at| {
        const failing = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.sync_dir, @intCast(at), io_error)} });
        defer failing.destroy();
        try testing.expectError(error.InputOutput, airlock.makePath(failing.io(), s.dir(), "a/b", .{ .sync_existing = true }));
    }
}

test "names that many threads make, rename, link, open and remove at once fail with errors that say why" {
    const Worker = struct {
        dir: Io.Dir,
        seed: u64,
        unnamed: *std.atomic.Value(u32),

        const Step = enum { write, create, make, open, stat, rename, preserve, link, remove, make_dir, remove_dir };
        /// The last one in a directory that comes and goes.
        const names = [_][]const u8{ "a", "b", "d/f" };

        fn run(w: *const @This()) void {
            var prng: std.Random.DefaultPrng = .init(w.seed);
            const random = prng.random();
            for (0..200) |_| {
                const each = random.enumValue(Step);
                const one = names[random.uintLessThan(usize, names.len)];
                const two = names[random.uintLessThan(usize, names.len)];
                w.step(each, one, two) catch |err| if (err == error.Unexpected or err == error.BadPathName) {
                    std.debug.print("{t} of {s} and {s}: {t}\n", .{ each, one, two, err });
                    _ = w.unnamed.fetchAdd(1, .monotonic);
                };
            }
        }

        fn step(w: *const @This(), each: Step, one: []const u8, two: []const u8) !void {
            const io = testing.io;
            const root: airlock.Root = .of(w.dir);
            switch (each) {
                .write => _ = try airlock.writeFile(io, w.dir, one, "x", .{ .commit = .{ .level = .none, .busy_deadline = .zero } }),
                .create => (try root.createFile(io, .init(one), .{})).close(io),
                .make => (try airlock.openOrCreate(io, w.dir, one, .{})).close(io),
                .open => (try root.openFile(io, .init(one), .{})).close(io),
                .stat => _ = try airlock.stat(io, w.dir, one, .{}),
                .rename => try airlock.renameUnsynced(io, w.dir, one, w.dir, two, .zero),
                .preserve => try airlock.renamePreserveUnsynced(io, w.dir, one, w.dir, two, .zero),
                .link => try airlock.hardLink(io, w.dir, one, w.dir, two),
                .remove => _ = try airlock.remove(io, w.dir, one, .{ .sync = .{ .level = .none } }),
                .make_dir => _ = try airlock.makePath(io, w.dir, "d/e", .{ .sync = .{ .level = .none } }),
                .remove_dir => {
                    try root.removeDir(io, .init("d/e"));
                    try root.removeDir(io, .init("d"));
                },
            }
        }
    };
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var unnamed: std.atomic.Value(u32) = .init(0);
    var workers: [8]Worker = undefined;
    var threads: [workers.len]std.Thread = undefined;
    for (&workers, &threads, 0..) |*worker, *thread, n| {
        worker.* = .{ .dir = tmp.dir, .seed = testing.random_seed + n, .unnamed = &unnamed };
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }
    for (threads) |thread| thread.join();
    try testing.expectEqual(@as(u32, 0), unnamed.load(.acquire));
}

test "Windows makePath waits for a directory another process holds, and syncs the name in it" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "a/b");
    for ([_][]const u8{ "a", "" }) |name| for ([_]seam.Code{ .SHARING_VIOLATION, .DELETE_PENDING, .FILE_DELETED }) |held| {
        const once = try existingWith(&s, openOf(name, held, 1));
        try testing.expectEqual(airlock.Made{ .reached = .full, .created = 0 }, try once.made);
        try testing.expectEqual(@as(u64, 1), once.sleeps);
        // Held past the deadline, it is counted like one that refuses.
        const always = try existingWith(&s, openOf(name, held, 0));
        try testing.expectEqual(airlock.Made{ .reached = .full, .created = 0, .unsynced = 1 }, try always.made);
        try testing.expect(always.sleeps >= 15);
    };
}

test "Windows a directory no flush can open leaves every operation on a name ordered" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("from", "x");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{openOf("", .INVALID_DEVICE_REQUEST, 0)} });
    defer h.destroy();
    const io = h.io();
    try testing.expectEqual(airlock.Reached.none, try airlock.syncDir(io, s.dir(), .{}));
    try testing.expectEqual(airlock.Reached.ordered, try airlock.rename(io, s.dir(), "from", s.dir(), "to", .{}));
    try testing.expectEqual(airlock.Reached.ordered, try airlock.remove(io, s.dir(), "to", .{}));
    try testing.expectEqual(airlock.Made{ .reached = .ordered, .created = 1 }, try airlock.makePath(io, s.dir(), "d", .{}));
    try testing.expectEqual(airlock.Made{ .reached = .ordered, .created = 0 }, try airlock.makePath(io, s.dir(), "d", .{ .sync_existing = true }));
    if (airlock.symLinkOrRefuse(io, s.dir(), "d", "link", .{})) |_| return error.TestUnexpectedResult else |err| switch (err) {
        // Without the right to make links.
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => try testing.expectEqual(error.LevelUnavailable, err),
    }
    try testing.expectEqual(@as(usize, 1), (try s.entries(".")).count);
}

test "Windows a rename waits for a directory that denies its sync once" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("from", "x");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{openOf("", .ACCESS_DENIED, 1)}, .clock = true });
    defer h.destroy();
    var task: struct {
        io: Io,
        dir: Io.Dir,
        result: anyerror!airlock.Reached = undefined,

        pub fn run(t: *@This()) void {
            t.result = airlock.rename(t.io, t.dir, "from", t.dir, "to", .{});
        }
    } = .{ .io = h.io(), .dir = s.dir() };
    try h.drive(testing.io, &task);
    try testing.expectEqual(airlock.Reached.full, try task.result);
    try testing.expectEqual(@as(u64, 1), h.fio.count(.sleep));
}

test "Windows a rename waits for the file it renames while another process holds it" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("from", "x");
    const at: seam.Plan.At = .{ .nth = .{ .call = .open_file, .n = 1, .path = .{ .exact = "from" } } };
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{.{ .at = at, .fault = .{ .code = .SHARING_VIOLATION } }} });
    defer h.destroy();
    const io = h.io();
    try testing.expect((try airlock.rename(io, s.dir(), "from", s.dir(), "to", .{})).atLeast(.data));
    const waits = h.fio.count(.sleep);
    try testing.expect(waits != 0);

    // Held past the deadline; and where the new name is taken, whoever holds
    // the old one, that is said without a wait.
    try s.write("from", "y");
    h.setPlan(&.{.{ .at = at, .fault = .{ .code = .SHARING_VIOLATION }, .times = 0 }});
    try testing.expectError(error.FileBusy, airlock.renameUnsynced(io, s.dir(), "from", s.dir(), "to", .zero));
    try testing.expectError(error.PathAlreadyExists, airlock.renamePreserve(io, s.dir(), "from", s.dir(), "to", .{}));
    try testing.expectEqual(waits, h.fio.count(.sleep));
}

/// Answers `times` opens of the directory at `name` with `code`, every one for 0.
fn openOf(name: []const u8, code: seam.Code, times: u32) seam.Plan.Entry {
    return .{ .at = .{ .nth = .{ .call = .open_dir, .n = 1, .path = .{ .exact = name } } }, .fault = .{ .code = code }, .times = times };
}

const Existing = struct { made: airlock.MakePathError!airlock.Made, sleeps: u64 };

/// `makePath` over a/b, which is there, with one fault, on a clock that moves
/// only when it sleeps.
fn existingWith(s: *harness.Scratch, fault: seam.Plan.Entry) !Existing {
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{fault}, .clock = true });
    defer h.destroy();
    var task: struct {
        io: Io,
        dir: Io.Dir,
        made: airlock.MakePathError!airlock.Made = undefined,

        pub fn run(t: *@This()) void {
            t.made = airlock.makePath(t.io, t.dir, "a/b", .{ .sync_existing = true });
        }
    } = .{ .io = h.io(), .dir = s.dir() };
    try h.drive(testing.io, &task);
    return .{ .made = task.made, .sleeps = h.fio.count(.sleep) };
}

test "makePath with an absolute path syncs its names from the root down" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try s.dir().realPath(testing.io, &buffer)];
    const path = try std.Io.Dir.path.join(testing.allocator, &.{ base, "a", "b" });
    defer testing.allocator.free(path);
    // The system's own directories are on the way: some of them are read-only
    // or not this user's, and the path is made all the same.
    const made = try airlock.makePath(testing.io, .cwd(), path, .{ .sync_existing = true });
    try testing.expectEqual(@as(u32, 2), made.created);
    (try s.dir().openDir(testing.io, "a/b", .{})).close(testing.io);
}

test "makePath makes a missing directory of the root in the root" {
    // The simulator's root has no drive.
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{}, .watchdog = null });
    defer sim.deinit();
    try sim.fs().mkdir("sub");
    const outcome = sim.run(struct {
        fn run(io: Io, gpa: std.mem.Allocator) !void {
            const h = try Seam.create(gpa, io, .{ .trace = .off });
            defer h.destroy();
            var sub = try Io.Dir.cwd().openDir(h.io(), "sub", .{});
            defer sub.close(h.io());
            try testing.expectEqual(@as(u32, 1), (try airlock.makePath(h.io(), sub, "/data", .{})).created);
            (try Io.Dir.cwd().openDir(h.io(), "/data", .{})).close(h.io());
            try testing.expectError(error.FileNotFound, sub.openDir(h.io(), "data", .{}));
            // The root alone is there, and has no name to make or to sync.
            try testing.expectEqual(airlock.Made{ .reached = .none, .created = 0 }, try airlock.makePath(h.io(), sub, "/", .{ .sync_existing = true }));
        }
    }.run, .{ sim.io(), testing.allocator });
    try harness.finished(outcome);
}

test "makePath starts again when a directory vanishes under it" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const gone: seam.Code = if (is_windows) .OBJECT_PATH_NOT_FOUND else .NOENT;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.make_dir, 1, gone)} });
    defer h.destroy();
    const made = try airlock.makePath(h.io(), s.dir(), "a/b", .{});
    try testing.expectEqual(@as(u32, 2), made.created);
    (try s.dir().openDir(testing.io, "a/b", .{})).close(testing.io);
}

test "makePath reports a failed sync after a create as PublishedNotDurable" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io_error: seam.Code = if (is_windows) .IO_DEVICE_ERROR else .IO;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.sync_dir, 1, io_error)} });
    defer h.destroy();
    var diagnostics: airlock.Diagnostics = .{};
    try testing.expectError(error.PublishedNotDurable, airlock.makePath(h.io(), s.dir(), "a/b", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.SyncAfterError, error.InputOutput), diagnostics.cause);
}

test "symLink swaps a link in one rename, and syncs the link before its name" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("release-1", "1");
    try s.write("release-2", "2");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    if (is_windows) {
        // A link reparse point, its directory synced, renamed by handle over
        // the name, the directory synced again.
        _ = try airlock.symLink(io, s.dir(), "release-1", "current", .{});
        try testing.expectEqual(@as(u32, 1), h.count(.symlink));
        try testing.expectEqual(@as(u32, 1), h.count(.win_rename_ex));
        try testing.expectEqual(@as(u32, 2), h.count(.sync_dir));
        _ = try airlock.symLink(io, s.dir(), "release-2", "current", .{ .sync = .{ .level = .ordered } });
    } else {
        try testing.expect((try airlock.symLink(io, s.dir(), "release-1", "current", .{})).atLeast(.data));
        try expectCalls(h, &.{ .symlink, .sync_dir, .rename, .sync_dir });
        h.reset();
        _ = try airlock.symLink(io, s.dir(), "release-2", "current", .{ .sync = .{ .level = .ordered } });
        try expectCalls(h, &.{ .symlink, .sync_dir, .rename });
    }
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("release-2", buffer[0..try s.dir().readLink(testing.io, "current", &buffer)]);
    try testing.expectEqualStrings("2", s.read("current", &buffer).?);
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).prefixed);
}

test "on Windows a link to a directory is a directory link, entered, and any other a file link" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.dir().createDirPath(io, "dir");
    try s.write("dir/f", "in");
    try s.write("file", "out");
    _ = try airlock.symLink(io, s.dir(), "dir", "to-dir", .{});
    _ = try airlock.symLink(io, s.dir(), "file", "to-file", .{});
    _ = try airlock.symLink(io, s.dir(), "missing", "dangling", .{});
    // A directory link for a target that comes later, as asked.
    _ = try airlock.symLink(io, s.dir(), "later", "to-later", .{ .target_kind = .directory });
    try s.dir().createDirPath(io, "later");
    try s.write("later/g", "late");
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("in", s.read("to-dir/f", &buffer).?);
    try testing.expectEqualStrings("out", s.read("to-file", &buffer).?);
    try testing.expectEqualStrings("late", s.read("to-later/g", &buffer).?);
    try testing.expectEqualStrings("missing", buffer[0..try s.dir().readLink(io, "dangling", &buffer)]);
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).prefixed);
}

test "a stat of a path the disk cannot read is InputOutput, as one of an open file is" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "x");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.always(.stat, seam.io_error), seam.always(.stat_id, seam.io_error) } });
    defer h.destroy();
    try testing.expectError(error.InputOutput, airlock.stat(h.io(), s.dir(), "a", .{}));
    try testing.expectError(error.InputOutput, airlock.FileId.ofPath(h.io(), s.dir(), "a", .{}));
}

test "setTimes sets a directory's times and a link's own, never its target's" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const at: Io.Timestamp = .{ .nanoseconds = 1_000_000_000 * 1_000_000_000 };
    const later: Io.Timestamp = .{ .nanoseconds = 1_100_000_000 * 1_000_000_000 };
    try s.dir().createDirPath(io, "d");
    try airlock.setTimes(io, s.dir(), "d", .{ .modify_timestamp = .{ .new = at } });
    try testing.expectEqual(at.nanoseconds, (try airlock.stat(io, s.dir(), "d", .{})).mtime.nanoseconds);
    try s.write("target", "x");
    try airlock.setTimes(io, s.dir(), "target", .{ .modify_timestamp = .{ .new = at } });
    try s.dir().symLink(io, "target", "link", .{});
    try airlock.setTimes(io, s.dir(), "link", .{ .modify_timestamp = .{ .new = later } });
    const link = try airlock.stat(io, s.dir(), "link", .{});
    try testing.expectEqual(Io.File.Kind.sym_link, link.kind);
    try testing.expectEqual(later.nanoseconds, link.mtime.nanoseconds);
    try testing.expectEqual(at.nanoseconds, (try airlock.stat(io, s.dir(), "target", .{})).mtime.nanoseconds);
    // Unchanged leaves it, and a missing name says so.
    try airlock.setTimes(io, s.dir(), "d", .{});
    try testing.expectEqual(at.nanoseconds, (try airlock.stat(io, s.dir(), "d", .{})).mtime.nanoseconds);
    try testing.expectError(error.FileNotFound, airlock.setTimes(io, s.dir(), "absent", .{ .modify_timestamp = .now }));
}

test "setTimes gives a time past what the system can hold as the nearest one" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("a", "x");
    const at: Io.Timestamp = .{ .nanoseconds = 1_000_000_000 * 1_000_000_000 };
    for ([_]i96{ std.math.maxInt(i96), std.math.maxInt(i64) * std.time.ns_per_s }) |after| {
        try airlock.setTimes(io, s.dir(), "a", .{ .modify_timestamp = .{ .new = at } });
        try airlock.setTimes(io, s.dir(), "a", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = after } } });
        // As far as the file system goes, which is past 2030 in every one.
        try testing.expect((try airlock.stat(io, s.dir(), "a", .{})).mtime.nanoseconds > 1_900_000_000 * 1_000_000_000);
    }
    // 1601 itself is the time that leaves a file's own on Windows.
    const filetime_zero: i96 = -11_644_473_600 * 1_000_000_000;
    for ([_]i96{ std.math.minInt(i96), std.math.minInt(i64) * std.time.ns_per_s, filetime_zero }) |before| {
        try airlock.setTimes(io, s.dir(), "a", .{ .modify_timestamp = .{ .new = at } });
        try airlock.setTimes(io, s.dir(), "a", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = before } } });
        try testing.expect((try airlock.stat(io, s.dir(), "a", .{})).mtime.nanoseconds <= 0);
    }
}

test "a link's target with a NUL in it is BadPathName, and nothing is made" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    try testing.expectError(error.BadPathName, airlock.symLink(h.io(), s.dir(), "safe\x00other", "l", .{}));
    try testing.expectEqual(@as(u32, 0), h.count(.symlink));
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).count);
}

test "a name with a NUL in it is BadPathName, never the name before it" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const dir = s.dir();
    try s.write("a", "1");
    const bad = "a\x00b";
    try testing.expectError(error.BadPathName, airlock.stat(io, dir, bad, .{}));
    try testing.expectError(error.BadPathName, airlock.FileId.ofPath(io, dir, bad, .{}));
    try testing.expectError(error.BadPathName, airlock.syncPath(io, dir, bad, .{}));
    try testing.expectError(error.BadPathName, airlock.remove(io, dir, bad, .{}));
    try testing.expectError(error.BadPathName, airlock.rename(io, dir, bad, dir, "c", .{}));
    try testing.expectError(error.BadPathName, airlock.rename(io, dir, "a", dir, "c\x00d", .{}));
    try testing.expectError(error.BadPathName, airlock.renamePreserve(io, dir, "a", dir, "c\x00d", .{}));
    try testing.expectError(error.BadPathName, airlock.hardLink(io, dir, "a", dir, "c\x00d"));
    try testing.expectError(error.BadPathName, airlock.symLink(io, dir, "a", "c\x00d", .{}));
    try testing.expectError(error.BadPathName, airlock.makePath(io, dir, "c\x00d", .{}));
    try testing.expectError(error.BadPathName, airlock.setTimes(io, dir, bad, .{ .modify_timestamp = .now }));
    // The file alone is there, under its name.
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("1", s.read("a", &buffer).?);
    try testing.expectEqual(@as(usize, 1), (try s.entries(".")).count);
}

test "symLink leaves nothing behind when the rename fails" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.rename, 1, .ACCES)} });
    defer h.destroy();
    try testing.expectError(error.AccessDenied, airlock.symLink(h.io(), s.dir(), "release-1", "current", .{}));
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).count);
}

test "a link's target past the longest path of any system is NameTooLong, whatever its kind, and leaves nothing" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const long: [(32 << 10) + 1]u8 = @splat('n');
    for (std.enums.values(@FieldType(airlock.SymLinkOptions, "target_kind"))) |kind| {
        try testing.expectError(error.NameTooLong, airlock.symLink(testing.io, s.dir(), &long, "current", .{ .target_kind = kind }));
        try testing.expectError(error.NameTooLong, airlock.symLinkOrRefuse(testing.io, s.dir(), &long, "current", .{ .target_kind = kind }));
    }
    try testing.expectEqual(0, (try s.entries("")).count);
}

test "on Windows a link that cannot be made leaves nothing behind, a file link or a directory link" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    // A target too long to be put in a link, which std finds once it has
    // made the name; the right to make links is not needed to get there.
    const target = "C:\\" ++ @as([32763]u8, @splat('a'));
    for ([_]@FieldType(airlock.SymLinkOptions, "target_kind"){ .file, .directory }) |kind| {
        var diagnostics: airlock.Diagnostics = .{};
        if (airlock.symLink(testing.io, s.dir(), target, "current", .{ .target_kind = kind, .diagnostics = &diagnostics })) |_| {
            return error.TestUnexpectedLink;
        } else |_| {}
        try testing.expectEqual(@as(usize, 0), (try s.entries(".")).count);
        try testing.expectEqual(@as(?airlock.LeftError, null), diagnostics.left);
    }
}

test "symLink tells its diagnostics of a temp link it made and could not remove" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.fail(.rename, 1, .ACCES), seam.always(.unlink, .PERM) } });
    defer h.destroy();
    var diagnostics: airlock.Diagnostics = .{};
    try testing.expectError(error.AccessDenied, airlock.symLink(h.io(), s.dir(), "release-1", "current", .{ .diagnostics = &diagnostics }));
    try testing.expectEqual(@as(?airlock.LeftError, error.PermissionDenied), diagnostics.left);
    try testing.expectEqual(@as(?airlock.SyncAfterError, null), diagnostics.cause);
    // The temp link is there, under the prefix `pruneTemps` removes by.
    try testing.expectEqual(@as(usize, 1), (try s.entries(".")).prefixed);
}

/// Every temp is this old, one made just now too, and one made just before the system set its clock
/// back: a prune compares the clock with the time the file system gave the file.
const any_age: Io.Duration = .fromSeconds(-60);

test "pruneTemps removes old random temps and nothing else" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const temps = [_][]const u8{ ".aaaaaaaaaaaaaaaaaaaaaaaaaa", ".h7777777777777777777777777" };
    const kept = [_][]const u8{ "keep", ".gitignore", "main.lock", ".i7777777777777777777777777", "tmp_obj_aaaaaaaaaaaaaaaaaaaaaaaaaa" };
    for (temps ++ kept) |name| try s.write(name, "x");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    // Fresh temps may be another process's work in progress.
    try testing.expectEqual(@as(u32, 0), try airlock.pruneTemps(h.io(), s.dir(), ".", .{}));
    try testing.expectEqual(@as(u32, 2), try airlock.pruneTemps(h.io(), s.dir(), ".", .{ .older_than = any_age }));
    // Windows deletes by handle.
    try testing.expectEqual(@as(u32, 2), h.count(if (is_windows) .dispose else .unlink));
    var buffer: [4]u8 = undefined;
    for (temps) |name| try testing.expectEqual(@as(?[]const u8, null), s.read(name, &buffer));
    for (kept) |name| try testing.expect(s.read(name, &buffer) != null);
    try testing.expectError(error.BadPathName, airlock.pruneTemps(h.io(), s.dir(), "a/", .{}));
}

test "pruneTemps removes every temp it can and returns the first error" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ ".aaaaaaaaaaaaaaaaaaaaaaaaaa", ".bbbbbbbbbbbbbbbbbbbbbbbbbb", ".cccccccccccccccccccccccccc" }) |name| try s.write(name, "x");
    const removal: seam.Call = if (is_windows) .dispose else .unlink;
    const refusal: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(removal, 1, refusal)} });
    defer h.destroy();
    try testing.expectError(error.AccessDenied, airlock.pruneTemps(h.io(), s.dir(), ".", .{ .older_than = any_age }));
    try testing.expectEqual(@as(usize, 1), (try s.entries(".")).count);
    // The one that stayed goes once it can.
    try testing.expectEqual(@as(u32, 1), try airlock.pruneTemps(h.io(), s.dir(), ".", .{ .older_than = any_age }));
}

test "pruneTemps leaves a temp its writer gave an old file's times" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var p = try airlock.create(io, s.dir(), "a", .{});
    defer p.discard(io);
    try p.file().writePositionalAll(io, "from an archive", 0);
    try p.file().setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * 1_000_000_000 } } });
    try testing.expectEqual(@as(u32, 0), try airlock.pruneTemps(io, s.dir(), ".", .{}));
    _ = try p.commit(io, .{});
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("from an archive", s.read("a", &buffer).?);
}

test "pruneTemps lists a directory its caller opened without iteration" {
    if (!is_tested_os) return error.SkipZigTest;
    // Opened as `std.testing.tmpDir(.{})` opens it: on Linux an `O_PATH` handle, whose own
    // listing fails, and on Windows one with no right to list.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = ".aaaaaaaaaaaaaaaaaaaaaaaaaa", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep", .data = "x" });
    try testing.expectEqual(@as(u32, 1), try airlock.pruneTemps(io, tmp.dir, ".", .{ .older_than = any_age }));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".aaaaaaaaaaaaaaaaaaaaaaaaaa", .{}));
    _ = try tmp.dir.statFile(io, "keep", .{});
}

/// Lists every entry with no type, as a file system does that keeps none in
/// its directories.
const Untyped = shakedown.Layer(struct { unused: u8 = 0 }, .{ .dirRead = UntypedImpl.dirRead });
const UntypedImpl = struct {
    fn dirRead(userdata: ?*anyopaque, reader: *Io.Dir.Reader, entries: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
        const n = try reader.read(Untyped.of(userdata).base, entries);
        for (entries[0..n]) |*entry| entry.kind = .unknown;
        return n;
    }
};

test "pruneTemps asks what an entry is where the listing does not say" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write(".aaaaaaaaaaaaaaaaaaaaaaaaaa", "x");
    try s.write("keep", "x");
    // A directory of such a name is not a temp of airlock's.
    try s.dir().createDirPath(io, ".bbbbbbbbbbbbbbbbbbbbbbbbbb");
    var untyped: Untyped = .init(io, .{});
    try testing.expectEqual(@as(u32, 1), try airlock.pruneTemps(untyped.io(), s.dir(), ".", .{ .older_than = any_age }));
    try testing.expectError(error.FileNotFound, s.dir().statFile(io, ".aaaaaaaaaaaaaaaaaaaaaaaaaa", .{}));
    _ = try s.dir().statFile(io, "keep", .{});
    (try s.dir().openDir(io, ".bbbbbbbbbbbbbbbbbbbbbbbbbb", .{})).close(io);
}

test "a hard link is a second name for the file, across directories, and never replaces one" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("a", "1");
    try s.dir().createDirPath(io, "sub");
    var sub = try s.dir().openDir(io, "sub", .{});
    defer sub.close(io);
    try airlock.hardLink(io, s.dir(), "a", sub, "b");
    try testing.expect(airlock.FileId.eql(
        try airlock.FileId.ofPath(io, s.dir(), "a", .{}),
        try airlock.FileId.ofPath(io, s.dir(), "sub/b", .{}),
    ));
    // Written through one name, read through the other.
    try s.write("a", "22");
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("22", s.read("sub/b", &buffer).?);
    try s.write("c", "3");
    try testing.expectError(error.PathAlreadyExists, airlock.hardLink(io, s.dir(), "c", sub, "b"));
    try testing.expectEqualStrings("22", s.read("sub/b", &buffer).?);
    try testing.expectError(error.FileNotFound, airlock.hardLink(io, s.dir(), "gone", sub, "d"));
}

test "a filesystem without hard links refuses one by name" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "1");
    const no_links: seam.Code = if (is_windows) .NOT_SUPPORTED else .PERM;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.link, no_links)} });
    defer h.destroy();
    try testing.expectError(error.HardLinksUnsupported, airlock.hardLink(h.io(), s.dir(), "a", s.dir(), "b"));
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), s.read("b", &buffer));
}

test "a path from untrusted input resolves beneath its root, its missing directories made and synced on request" {
    // On every platform: a path's staying beneath its root asks no platform's
    // durability rows, the BSDs' among them.
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    // Missing, and not asked to make them.
    try testing.expectError(error.FileNotFound, airlock.resolve(io, s.dir(), .init("a/b/c.txt"), .{}));
    var r = try airlock.resolve(io, s.dir(), .init("a//./b/c.txt"), .{ .create = .{} });
    try testing.expectEqualStrings("c.txt", r.name);
    // Each directory made is synced into its parent before anything goes under it.
    try testing.expectEqual(@as(u32, 2), h.count(.sync_dir));
    var file = try r.dir().createFile(testing.io, r.name, .{});
    file.close(testing.io);
    r.close(io);
    var buffer: [4]u8 = undefined;
    try testing.expectEqualStrings("", s.read("a/b/c.txt", &buffer).?);
    // One component: the root itself, which closing leaves open.
    var top = try airlock.resolve(io, s.dir(), .init("top"), .{});
    try testing.expectEqual(s.dir().handle, top.dir().handle);
    top.close(io);
    _ = try s.dir().statFile(testing.io, "a", .{});
    // A file where a directory is named.
    try testing.expectError(error.NotDir, airlock.resolve(io, s.dir(), .init("a/b/c.txt/d"), .{ .create = .{} }));
}

test "a cancel while resolve asks what is in a directory's place is told to the task" {
    if (!is_linux and !is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("f", "1");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .stat, .n = 1 } }, .fault = .canceled }} });
    defer h.destroy();
    try testing.expectError(error.Canceled, airlock.resolve(h.io(), s.dir(), .init("f/x"), .{}));
    try testing.expectError(error.NotDir, airlock.resolve(h.io(), s.dir(), .init("f/x"), .{}));
}

test "a path that leaves its root is refused, by its text or by a link in it, and says where" {
    // On every platform: a path's staying beneath its root asks no platform's
    // durability rows, the BSDs' among them.
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var refusal: airlock.Refusal = undefined;
    const Case = struct { path: []const u8, why: airlock.Escape, component: []const u8 };
    const cases = [_]Case{
        .{ .path = "../outside", .why = .parent, .component = ".." },
        .{ .path = "a/../../outside", .why = .parent, .component = ".." },
        .{ .path = "/etc/passwd", .why = .absolute, .component = "/" },
        .{ .path = "./", .why = .empty, .component = "./" },
        .{ .path = "a/b\x00/c", .why = .nul, .component = "b\x00" },
    };
    for (cases) |c| {
        try testing.expectError(error.Escapes, airlock.resolve(io, s.dir(), .init(c.path), .{ .create = .{}, .refusal = &refusal }));
        try testing.expectEqual(c.why, refusal.why);
        try testing.expectEqualStrings(c.component, refusal.component);
    }
    // Nothing was made for any of them.
    try testing.expectEqual(0, (try s.entries("")).count);
    // A link in the tree is never entered, wherever it points: outside the
    // root, or to a directory inside it.
    try s.dir().createDirPath(io, "inside/deeper");
    s.dir().symLink(io, "..", "up", .{ .is_directory = true }) catch |err| switch (err) {
        // Windows without the right to make links.
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    try s.dir().symLink(io, "inside", "across", .{ .is_directory = true });
    try s.dir().symLink(io, "../up", "inside/back", .{ .is_directory = true });
    for ([_][]const u8{ "up/escaped", "across/deeper/x", "inside/back/x" }) |path| {
        try testing.expectError(error.Escapes, airlock.resolve(io, s.dir(), .init(path), .{ .create = .{}, .refusal = &refusal }));
        try testing.expectEqual(airlock.Escape.link, refusal.why);
    }
    try testing.expectEqualStrings("back", refusal.component);
    // A link as the last component is the caller's name to act on.
    var leaf = try airlock.resolve(io, s.dir(), .init("inside/back"), .{});
    defer leaf.close(io);
    try testing.expectEqualStrings("back", leaf.name);
}
