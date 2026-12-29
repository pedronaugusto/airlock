//! `Root`, and `resolve` with links followed inside: what a path in the folder
//! reaches, and that none reaches anything else.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;

const is_windows = builtin.target.os.tag == .windows;
const is_linux = builtin.target.os.tag == .linux;

/// A folder `in` with files, beside a file `secret` no path in it may reach.
const Folder = struct {
    scratch: harness.Scratch,
    dir: Io.Dir,

    fn init() !Folder {
        var s: harness.Scratch = .init();
        errdefer s.cleanup();
        const io = testing.io;
        try s.dir().createDirPath(io, "in/a/b");
        try s.dir().createDirPath(io, "in/c");
        try s.write("secret", "secret");
        try s.write("in/a/f", "af");
        try s.write("in/a/b/f", "abf");
        const dir = try s.dir().openDir(io, "in", .{ .iterate = true });
        return .{ .scratch = s, .dir = dir };
    }

    fn deinit(f: *Folder) void {
        f.dir.close(testing.io);
        f.scratch.cleanup();
    }

    fn root(f: *const Folder) airlock.Root {
        return .of(f.dir);
    }

    fn link(f: *const Folder, target: []const u8, name: []const u8, is_directory: bool) !void {
        f.dir.symLink(testing.io, target, name, .{ .is_directory = is_directory }) catch |err| switch (err) {
            error.PermissionDenied, error.AccessDenied => return if (is_windows) error.SkipZigTest else err,
            else => |e| return e,
        };
    }

    fn expect(f: *const Folder, io: Io, path: []const u8, contents: []const u8) !void {
        const file = try f.root().openFile(io, .init(path), .{});
        defer file.close(io);
        var buffer: [16]u8 = undefined;
        try testing.expectEqualStrings(contents, buffer[0..try file.readPositionalAll(io, &buffer, 0)]);
    }
};

/// The tests' links, each inside.
const inside = [_]struct { target: []const u8, name: []const u8, is_directory: bool }{
    .{ .target = "a/b", .name = "down", .is_directory = true },
    .{ .target = "../a/./b/../b/", .name = "c/over", .is_directory = true },
    .{ .target = "over/../f", .name = "c/file", .is_directory = false },
    .{ .target = "c/file", .name = "file", .is_directory = false },
    .{ .target = "..", .name = "a/top", .is_directory = true },
    .{ .target = ".", .name = "here", .is_directory = true },
    .{ .target = "a/new", .name = "missing", .is_directory = false },
};

test "links that stay inside are followed, in a directory's place and in the file's, by the kernel's walk and by airlock's" {
    var f: Folder = try .init();
    defer f.deinit();
    for (inside) |l| try f.link(l.target, l.name, l.is_directory);
    // Without `openat2` too, where there is one.
    for ([_][]const seam.Plan.Entry{ &.{}, &.{seam.always(.open_beneath, seam.refused)} }) |plan| {
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = plan });
        defer h.destroy();
        const io = h.io();
        try f.expect(io, "a//./f", "af");
        try f.expect(io, "down/f", "abf");
        try f.expect(io, "c/over/f", "abf");
        // `..` of where the link `over` leads, not of `c`.
        try f.expect(io, "file", "af");
        try f.expect(io, "a/top/a/top/here/c/file", "af");
        var resolved = try airlock.resolve(io, f.dir, .init("a/top/down/g"), .{ .links = .inside });
        defer resolved.close(io);
        try testing.expectEqualStrings("g", resolved.name);
        try testing.expect(airlock.FileId.eql(
            try airlock.FileId.ofPath(io, resolved.dir(), "f", .{}),
            try airlock.FileId.ofPath(io, f.dir, "a/b/f", .{}),
        ));
        const top = try f.root().openDir(io, .init("a/top"));
        defer top.close(io);
        try testing.expect(top.handle != f.dir.handle);
        try testing.expect(airlock.FileId.eql(try airlock.FileId.ofPath(io, top, "a/f", .{}), try airlock.FileId.ofPath(io, f.dir, "a/f", .{})));
        try testing.expectError(error.FileNotFound, f.root().openFile(io, .init("missing"), .{}));
        try testing.expectError(error.IsDir, f.root().openFile(io, .init("a/top"), .{ .allow_directory = false }));
        try testing.expectError(error.NotDir, f.root().openDir(io, .init("a/f/x")));
    }
}

test "nothing leads out: not a path, not a link, not a link's link, and the component to blame is the caller's" {
    var f: Folder = try .init();
    defer f.deinit();
    const outside = if (is_windows) "C:\\" else "/";
    try f.link("../secret", "up", false);
    try f.link("a/../../secret", "a-up", false);
    try f.link(outside, "absolute", true);
    try f.link("../../in", "c/round", true);
    try f.link("up", "c/hop", false);
    try f.link("../up", "a/hop", false);
    try f.link("..", "parent", true);
    const root = f.root();
    for ([_][]const seam.Plan.Entry{ &.{}, &.{seam.always(.open_beneath, seam.refused)} }) |plan| {
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = plan });
        defer h.destroy();
        const io = h.io();
        for ([_][]const u8{ "../secret", "a/../../secret", "/etc/passwd", "", "a\x00b", "up", "a-up", "a/hop", "parent/secret", "c/round/a/f", "absolute/x" }) |path| {
            errdefer std.debug.print("path: {s}\n", .{path});
            try testing.expectError(error.Escapes, root.openFile(io, .init(path), .{}));
            try testing.expectError(error.Escapes, root.createFile(io, .init(path), .{}));
            try testing.expectError(error.Escapes, root.stat(io, .init(path), .{ .follow_symlinks = true }));
            var unused: [8]u8 = undefined;
            try testing.expectError(error.Escapes, root.writeFile(io, .init(path), "x", .{ .create = .{ .links = .{ .follow = &unused } } }));
        }
        try testing.expectError(error.Escapes, root.openDir(io, .init("parent")));
        try testing.expectError(error.Escapes, root.makePath(io, .init("parent/made"), .{}));
        try testing.expectError(error.Escapes, root.remove(io, .init("parent/secret"), .{}));
        try testing.expectError(error.Escapes, root.rename(io, .init("a/f"), .init("parent/f"), .{}));
        try testing.expectError(error.Escapes, root.hardLink(io, .init("parent/secret"), .init("mine")));
        try testing.expectError(error.Escapes, root.removeTree(io, .init("parent/in")));
        var refusal: airlock.Refusal = undefined;
        try testing.expectError(error.Escapes, airlock.resolve(io, f.dir, .init("a/../b"), .{ .links = .inside, .refusal = &refusal }));
        try testing.expectEqual(airlock.Escape.parent, refusal.why);
        try testing.expectError(error.Escapes, airlock.resolve(io, f.dir, .init("c/round/x"), .{ .links = .inside, .refusal = &refusal }));
        try testing.expectEqual(airlock.Escape.link, refusal.why);
        try testing.expectEqualStrings("round", refusal.component);
    }
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("secret", f.scratch.read("secret", &buffer).?);
    try testing.expectEqual(2, (try f.scratch.entries("")).count);
}

test "a ring of links, more than forty of them and targets past the buffer end in an error" {
    if (is_windows) return error.SkipZigTest;
    var f: Folder = try .init();
    defer f.deinit();
    const io = testing.io;
    try f.link("ring/x", "ring", true);
    try testing.expectError(error.SymLinkLoop, f.root().openFile(io, .init("ring/f"), .{}));
    // l0 leads to a, and each other to the one before.
    try f.link("a", "l0", true);
    var name: [8]u8 = undefined;
    var before: [8]u8 = undefined;
    for (1..41) |i| try f.link(try std.mem.print(&before, "l{d}", .{i - 1}), try std.mem.print(&name, "l{d}", .{i}), true);
    try f.expect(io, "l39/f", "af");
    try testing.expectError(error.SymLinkLoop, f.root().openFile(io, .init("l40/f"), .{}));
    // Each time it is followed it is longer, and goes to and fro.
    const turns: [900]u8 = @bitCast(@as([180][5]u8, @splat("a/../".*))); // safe: as many bytes, laid out alike
    try f.link(&turns ++ "wide/x", "wide", true);
    if (f.root().openFile(io, .init("wide/f"), .{})) |file| {
        file.close(io);
        return error.TestUnexpectedResult;
    } else |err| try testing.expect(err == error.NameTooLong or err == error.SymLinkLoop);
}

test "createFile opens, truncates or makes a file, and makes what a link inside leads to" {
    var f: Folder = try .init();
    defer f.deinit();
    const io = testing.io;
    const root = f.root();
    {
        const kept = try root.createFile(io, .init("a/f"), .{ .truncate = false, .read = true });
        defer kept.close(io);
        try testing.expectEqual(2, try kept.length(io));
        const cut = try root.createFile(io, .init("a/f"), .{});
        defer cut.close(io);
        try testing.expectEqual(0, try cut.length(io));
        const made = try root.createFile(io, .init("a/made"), .{});
        defer made.close(io);
        try made.writePositionalAll(io, "made", 0);
    }
    try f.expect(io, "a/made", "made");
    try testing.expectError(error.PathAlreadyExists, root.createFile(io, .init("a/made"), .{ .exclusive = true }));
    try testing.expectError(error.FileNotFound, root.createFile(io, .init("none/made"), .{}));
    try testing.expectError(error.IsDir, root.createFile(io, .init("a/b"), .{}));
    try f.link("a/new", "missing", false);
    try testing.expectError(error.PathAlreadyExists, root.createFile(io, .init("missing"), .{ .exclusive = true }));
    (try root.createFile(io, .init("missing"), .{})).close(io);
    try f.expect(io, "a/new", "");
}

test "createFile asks again when another makes the file first, and not for ever" {
    var f: Folder = try .init();
    defer f.deinit();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    // Made by airlock's own call on Windows, and by std's elsewhere.
    if (is_windows) {
        h.setPlan(&.{seam.fail(.create_temp, 1, .OBJECT_NAME_COLLISION)});
        (try f.root().createFile(io, .init("late"), .{})).close(io);
        try testing.expectEqual(2, h.count(.create_temp));
        h.setPlan(&.{seam.always(.create_temp, .OBJECT_NAME_COLLISION)});
    } else {
        try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1 } }, .fault = .{ .fail = error.PathAlreadyExists } }});
        (try f.root().createFile(io, .init("late"), .{})).close(io);
        try testing.expectEqual(2, h.fio.count(.dirCreateFile));
        try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1 } }, .fault = .{ .fail = error.PathAlreadyExists }, .times = 0 }});
    }
    try testing.expectError(error.PathAlreadyExists, f.root().createFile(io, .init("later"), .{}));
}

test "a file made only where nothing is there is not made where a link there leads" {
    var f: Folder = try .init();
    defer f.deinit();
    const io = testing.io;
    try f.link("../new", "out", false);
    try testing.expectError(error.PathAlreadyExists, f.root().createFile(io, .init("out"), .{ .exclusive = true }));
    try testing.expectError(error.FileNotFound, f.scratch.dir().statFile(io, "new", .{}));
    // Nor a directory.
    try f.link("../dir", "way", true);
    try testing.expectError(error.FileNotFound, airlock.makePath(io, f.dir, "way", .{}));
    try testing.expectError(error.FileNotFound, f.scratch.dir().statFile(io, "dir", .{}));
}

test "a link that took a file's place since the walk is SymLinkLoop on Windows, and a file held for now is waited for" {
    if (!is_windows) return error.SkipZigTest;
    var f: Folder = try .init();
    defer f.deinit();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.fail(.open_file, 1, @fromBackingInt(0xC000050B)), seam.fail(.open_file, 2, .SHARING_VIOLATION) } });
    defer h.destroy();
    try testing.expectError(error.SymLinkLoop, f.root().openFile(h.io(), .init("a/f"), .{}));
    try f.expect(h.io(), "a/f", "af");
    try testing.expectEqual(3, h.count(.open_file));
}

test "a file opened with a lock holds it, and one another holds is WouldBlock" {
    var f: Folder = try .init();
    defer f.deinit();
    const io = testing.io;
    const root = f.root();
    const held = try root.createFile(io, .init("lock"), .{ .lock = .exclusive });
    defer held.close(io);
    try testing.expectError(error.WouldBlock, root.openFile(io, .init("lock"), .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true }));
    try testing.expectError(error.WouldBlock, root.createFile(io, .init("lock"), .{ .lock = .exclusive, .lock_nonblocking = true }));
}

test "the rest of the interface acts on the name in the folder, a link there as a link" {
    var f: Folder = try .init();
    defer f.deinit();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    const root = f.root();
    try f.link("a", "way", true);
    const made = try root.makePath(io, .init("way/x/y"), .{});
    try testing.expectEqual(2, made.created);
    try testing.expectEqual(0, (try root.makePath(io, .init("way/x/y"), .{})).created);
    _ = try root.writeFile(io, .init("way/x/y/g"), "1", .{});
    try f.expect(io, "a/x/y/g", "1");
    _ = try root.symLink(io, "x/y/g", .init("way/g"), .{});
    try f.expect(io, "a/g", "1");
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqual(5, (try root.readLink(io, .init("way/g"), &buffer)).len);
    try testing.expectError(error.NotLink, root.readLink(io, .init("a/f"), &buffer));
    try testing.expectEqual(.sym_link, (try root.stat(io, .init("a/g"), .{})).kind);
    try testing.expectEqual(1, (try root.stat(io, .init("a/g"), .{ .follow_symlinks = true })).size);
    try testing.expectEqual(.directory, (try root.stat(io, .init("a"), .{})).kind);
    // Through the link, asked for; then the link itself replaced.
    _ = try root.writeFile(io, .init("a/g"), "2", .{ .create = .{ .links = .{ .follow = &.{} } } });
    try f.expect(io, "a/x/y/g", "2");
    _ = try root.writeFile(io, .init("a/g"), "3", .{});
    try f.expect(io, "a/x/y/g", "2");
    try root.hardLink(io, .init("a/g"), .init("c/h"));
    try testing.expectError(error.PathAlreadyExists, root.renamePreserve(io, .init("c/h"), .init("a/f"), .{}));
    _ = try root.rename(io, .init("c/h"), .init("way/moved"), .{});
    try f.expect(io, "a/moved", "3");
    try root.setTimes(io, .init("a/moved"), .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    try testing.expectEqual(1_000_000_000, (try root.stat(io, .init("a/moved"), .{})).mtime.nanoseconds);
    _ = try root.remove(io, .init("a/moved"), .{});
    try testing.expectError(error.FileNotFound, root.stat(io, .init("a/moved"), .{}));
    try testing.expectError(error.DirNotEmpty, root.removeDir(io, .init("a/x")));
    try root.removeTree(io, .init("a/x"));
    try root.removeDir(io, .init("c"));
    // The link goes, and what it leads to stays.
    try root.removeTree(io, .init("way"));
    try f.expect(io, "a/f", "af");
}

test "a link replaced by writeFile gives the file nothing of what it led to outside" {
    if (is_windows) return error.SkipZigTest;
    var f: Folder = try .init();
    defer f.deinit();
    const io = testing.io;
    try f.scratch.dir().setFilePermissions(io, "secret", .fromMode(0o600), .{});
    try f.link("../secret", "out", false);
    // A new file's, whatever the umask makes of it.
    (try f.dir.createFile(io, "new", .{})).close(io);
    const wanted = (try airlock.stat(io, f.dir, "new", .{})).mode;
    _ = try f.root().writeFile(io, .init("out"), "mine", .{ .create = .{ .owner = .keep } });
    const now = try airlock.stat(io, f.dir, "out", .{});
    try testing.expectEqual(.file, now.kind);
    try testing.expectEqual(wanted, now.mode);
    // A file's are kept.
    try f.dir.setFilePermissions(io, "a/f", .fromMode(0o640), .{});
    _ = try f.root().writeFile(io, .init("a/f"), "mine", .{});
    try testing.expectEqual(@as(u32, 0o640), (try airlock.stat(io, f.dir, "a/f", .{})).mode & 0o7777);
}

test "beneath a root on a simulated disk" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{} });
    defer sim.deinit();
    const Run = struct {
        fn run(base: Io) !void {
            const h = try Seam.create(testing.allocator, base, .{});
            defer h.destroy();
            const io = h.io();
            const cwd = Io.Dir.cwd();
            try cwd.createDirPath(io, "in/a");
            try cwd.writeFile(io, .{ .sub_path = "secret", .data = "secret" });
            const dir = try cwd.openDir(io, "in", .{});
            defer dir.close(io);
            const root: airlock.Root = .of(dir);
            _ = try root.writeFile(io, .init("a/f"), "1", .{});
            try dir.symLink(io, "a", "way", .{ .is_directory = true });
            try dir.symLink(io, "../secret", "out", .{});
            const file = try root.openFile(io, .init("way/f"), .{});
            defer file.close(io);
            try testing.expectEqual(1, try file.length(io));
            (try root.createFile(io, .init("way/g"), .{})).close(io);
            try testing.expectError(error.Escapes, root.openFile(io, .init("out"), .{}));
            try testing.expectError(error.Escapes, root.createFile(io, .init("out"), .{}));
        }
    };
    try testing.expect(sim.run(Run.run, .{sim.io()}) == .finished);
}

test "whatever the links in a folder say, a path reaches what the system would, inside, or nothing" {
    if (is_windows) return error.SkipZigTest;
    try shakedown.check(testing.allocator, {}, fuzzLinks, .{});
}

/// Text made of the parts that matter: the names there are, `..`, and a root.
fn textInto(s: *shakedown.Source, out: *std.ArrayList(u8)) []const u8 {
    if (gen.intRange(s, u8, 0, 15) == 0) out.appendAssumeCapacity('/');
    for (0..gen.intRange(s, usize, 1, 5)) |i| {
        if (i != 0) out.appendAssumeCapacity('/');
        out.appendSliceAssumeCapacity(gen.oneOf(s, []const u8, &.{ "a", "b", "c", "f", "l0", "l1", "l2", "..", "..", ".", "" }));
    }
    return out.items;
}

fn fuzzLinks(_: void, c: *shakedown.Case) !void {
    var f: Folder = try .init();
    defer f.deinit();
    const io = testing.io;
    for ([_][]const u8{ "l0", "a/l1", "a/b/l2", "c/l0", "l1" }) |name| {
        var buffer: [64]u8 = undefined;
        var text: std.ArrayList(u8) = .initBuffer(&buffer);
        const target = textInto(c.source, &text);
        // No system makes a link to nothing.
        if (target.len != 0) try f.link(target, name, false);
    }
    var path_buffer: [64]u8 = undefined;
    var path_text: std.ArrayList(u8) = .initBuffer(&path_buffer);
    const path = textInto(c.source, &path_text);
    const h = try Seam.create(testing.allocator, io, .{ .plan = &.{seam.always(.open_beneath, seam.refused)} });
    defer h.destroy();
    const options: airlock.StatOptions = .{ .follow_symlinks = true };
    const walked = f.root().stat(h.io(), .init(path), options);
    if (is_linux) {
        // The kernel's walk and airlock's come to one answer.
        const direct = f.root().stat(io, .init(path), options);
        if (walked) |w| try testing.expectEqual(w.inode, (try direct).inode) else |err| try testing.expectError(err, direct);
    }
    // glint-ignore: Z026 -- a path that reaches nothing is held to its error above, and has no file to look for
    const found = walked catch return;
    // What the system finds by the same path: it is let out, and this did not go.
    if (airlock.stat(io, f.dir, path, options)) |same| {
        try testing.expectEqual(same.inode, found.inode);
    } else |err| switch (err) {
        // A separator after a file's name is passed over here, and some
        // systems follow fewer links.
        error.NotDir, error.SymLinkLoop => {},
        else => |e| return e,
    }
    for ([_][]const u8{ ".", "a", "a/b", "c", "a/f", "a/b/f" }) |name| {
        if ((try airlock.stat(io, f.dir, name, .{})).inode == found.inode) return;
    }
    return error.LeftTheFolder;
}
