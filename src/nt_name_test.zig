//! Windows: the name a call is given in NT's form, and the stack that takes.
//! airlock converts the two common forms itself (`sys.ntName`), and std's own
//! conversion is the model it is held to, by a table and by shakedown `check`.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const airlock = @import("airlock.zig");
const sys = @import("sys.zig");
const names = @import("names.zig");
const Io = std.Io;
const windows = std.os.windows;
const gen = shakedown.gen;
const Case = shakedown.Case;

const is_windows = builtin.target.os.tag == .windows;

/// `ntName` and std's conversion of `name`, which have to say the same.
fn expectStdName(root: windows.HANDLE, name: []const u8) !void {
    const gpa = std.testing.allocator;
    const ours = try gpa.create(Io.Threaded.WindowsPathSpace);
    defer gpa.destroy(ours);
    const stds = try gpa.create(Io.Threaded.WindowsPathSpace);
    defer gpa.destroy(stds);
    errdefer std.debug.print("the name: {f}\n", .{std.zig.fmtString(name[0..@min(name.len, 200)])});
    sys.ntNameByStd(stds, root, name) catch |err| return std.testing.expectError(err, sys.ntName(ours, root, name));
    try sys.ntName(ours, root, name);
    try std.testing.expectEqualSlices(u16, stds.span(), ours.span());
}

test "on Windows a name is converted to NT's form as std converts it" {
    if (!is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    for ([_][]const u8{
        // Relative.
        "",            ".",           "a",            "a/b",          "a\\b",      "./a",                   "a/.",                 "a//b",         "a/./b/",         "a/../b",
        "a/..",        "a. ",         "a./b .",       "...",          "a/.../b",   "..a",                   "NUL",                 "a/COM1",       "a:b",            "\u{e9}/\u{1f600}",
        "a\x00b",      "a?*",         "\xff",         "\xed\xa0\x80", "..",        "../a",                  "a/../../b",
        // A drive's absolute.
                  "C:\\",         "C:/",            "C:\\a",
        "c:/a/b",      "C:\\\\a//b",  "C:\\.",        "C:\\a\\..",    "C:\\..\\a", "C:\\a\\.\\b",           "C:\\a\\..\\..\\b",    "C:\\a. ",      "C:\\a.\\b",      "C:\\a \\b. ",
        "C:\\NUL",     "C:\\a\\NUL",  "C:\\COM1.txt", "C:\\a\\",      "C:\\a:b",   "C:\\\u{e9}\\\u{1f600}", "C:\\a\x00b",          "C:\\\xff",     "\u{e9}:\\a",     "C:\\...",
        "Z:\\none\\a",
        // The forms that are std's.
        "C:",          "C:a",          "\\a",          "/a/../b",   "\\\\server\\share\\a",  "//server/share/../a", "\\\\.\\C:\\a", "\\\\?\\C:\\a/b", "//?/C:/a/../b",
        "\\\\.",       "\\??\\C:\\a",
    }) |name| try expectStdName(root, name);

    // About the half of the buffer, and about the longest a path is.
    const gpa = std.testing.allocator;
    const long = try gpa.alloc(u8, windows.PATH_MAX_WIDE + 2);
    defer gpa.free(long);
    for ([_][]const u8{ "", "C:\\" }) |start| {
        @memset(long, 'n');
        @memcpy(long[0..start.len], start);
        const half = windows.PATH_MAX_WIDE / 2;
        for ([_]usize{ half - 8, half - 4, half - 1, half, half + 1, half + 2, windows.PATH_MAX_WIDE - 5, windows.PATH_MAX_WIDE - 4, windows.PATH_MAX_WIDE - 3, windows.PATH_MAX_WIDE, windows.PATH_MAX_WIDE + 1 }) |len| {
            expectStdName(root, long[0..len]) catch |err| {
                std.debug.print("{d} bytes, from \"{s}\"\n", .{ len, start });
                return err;
            };
        }
    }
}

test "on Windows a name of any form is converted up to the longest path in UTF-16 units, and one unit more is NameTooLong" {
    if (!is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    const ours = try gpa.create(Io.Threaded.WindowsPathSpace);
    defer gpa.destroy(ours);
    // Four bytes a unit are more than any character takes.
    const buffer = try gpa.alloc(u8, 4 * (windows.PATH_MAX_WIDE + 1));
    defer gpa.free(buffer);
    for ([_][]const u8{ "", "..\\", "C:\\", "C:", "\\", "\\\\server\\share\\", "\\\\.\\", "\\\\?\\", "//?/", "\\??\\" }) |start| {
        // One byte a unit, two, and four for two units.
        for ([_][]const u8{ "n", "\u{e9}", "\u{1f600}" }) |piece| {
            errdefer std.debug.print("from \"{s}\", of \"{s}\"\n", .{ start, piece });
            // What std puts before a name takes the last few units from it.
            for (windows.PATH_MAX_WIDE - 8..windows.PATH_MAX_WIDE + 1) |units| {
                errdefer std.debug.print("{d} units\n", .{units});
                try expectStdName(root, nameOf(buffer, start, piece, units));
            }
            const past = nameOf(buffer, start, piece, windows.PATH_MAX_WIDE + 1);
            try std.testing.expectError(error.NameTooLong, sys.ntName(ours, root, past));
            try std.testing.expectError(error.NameTooLong, sys.ntNameByStd(ours, root, past));
            try std.testing.expectError(error.NameTooLong, sys.openFile(io, root, past, .sync));
        }
    }
    // What nothing is put before is converted whole at the longest.
    for ([_][]const u8{ "", "\\\\?\\", "\\??\\" }) |start| {
        try sys.ntName(ours, root, nameOf(buffer, start, "\u{e9}", windows.PATH_MAX_WIDE));
        try std.testing.expectEqual(windows.PATH_MAX_WIDE, ours.len);
    }
}

test "on Windows a lock asked for by a path near the longest is held, and its holder is read where the holder's path fits" {
    if (!is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var lock = try airlock.lock(io, tmp.dir, "xx", .{ .holder = .pid_file });
    defer lock.release(io);
    // `a\..` comes to nothing: the path is long, and the name it comes to is not.
    const long: [6552][5]u8 = @splat("a\\..\\".*);
    const bytes = std.mem.sliceAsBytes(&long);
    const path = try std.mem.concat(std.testing.allocator, u8, &.{ bytes, "xx" });
    defer std.testing.allocator.free(path);
    try std.testing.expectEqual(windows.PATH_MAX_WIDE, path.len + ".lock".len);
    try std.testing.expectEqual(null, (try airlock.lockHolder(io, tmp.dir, path)).?.pid);
    try std.testing.expectEqual(sys.processId(), (try airlock.lockHolder(io, tmp.dir, path[5..])).?.pid);
}

/// A name of `units` UTF-16 units in `buffer`: `start`, `n` where one unit is over, and `piece` again and again.
fn nameOf(buffer: []u8, start: []const u8, piece: []const u8, units: usize) []const u8 {
    const each: usize = if (piece.len == 4) 2 else 1;
    @memcpy(buffer[0..start.len], start);
    var len = start.len;
    if ((units - start.len) % each != 0) {
        buffer[len] = 'n';
        len += 1;
    }
    for (0..(units - start.len) / each) |_| {
        @memcpy(buffer[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buffer[0..len];
}

test "on Windows a file and a directory are opened and a file renamed by name, relative or absolute, in 256 KiB of stack" {
    if (!is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/file", .data = "a" });
    var file_buffer: [1024]u8 = undefined;
    var dir_buffer: [1024]u8 = undefined;
    const file = file_buffer[0..try tmp.dir.realPathFile(io, "sub/file", &file_buffer)];
    const dir = dir_buffer[0..try tmp.dir.realPathFile(io, "sub", &dir_buffer)];
    try std.testing.expectEqual(.drive_absolute, Io.Dir.path.getWin32PathType(u8, file));

    // A thread's stack is committed a page at a time as it is reached, and the
    // system keeps how far that went. The size `std.Thread` is given bounds no
    // stack on Windows: it is what is committed at the start.
    const Error = sys.OpenDirError || sys.OpenFileError || Io.Dir.RenameError;
    const Call = struct {
        what: enum { file, dir, rename },
        root: Io.Dir,
        name: []const u8,
        new: []const u8 = "",
        made: Error!void = {},
        reached: usize = 0,

        fn run(c: *@This()) void {
            c.made = c.make();
            const block = windows.teb();
            c.reached = @intFromPtr(block.NtTib.StackBase) - @intFromPtr(block.NtTib.StackLimit);
        }

        fn make(c: *@This()) Error!void {
            const own = std.testing.io;
            switch (c.what) {
                .file => sys.release(own, try sys.openFile(own, c.root.handle, c.name, .sync)),
                .dir => sys.release(own, try sys.openDir(own, c.root.handle, c.name)),
                .rename => try names.renameUnsynced(own, c.root, c.name, c.root, c.new, .fromSeconds(2)),
            }
        }
    };
    for ([_]Call{
        .{ .what = .file, .root = tmp.dir, .name = "sub/file" },
        .{ .what = .file, .root = tmp.dir, .name = file },
        .{ .what = .dir, .root = tmp.dir, .name = "sub" },
        .{ .what = .dir, .root = tmp.dir, .name = dir },
        .{ .what = .rename, .root = tmp.dir, .name = "sub/file", .new = "sub/other" },
        .{ .what = .rename, .root = tmp.dir, .name = "sub/other", .new = file },
    }) |case| {
        var call = case;
        const thread = try std.Thread.spawn(.{ .stack_size = 64 << 10 }, Call.run, .{&call});
        thread.join();
        errdefer std.debug.print("{t} \"{s}\" \"{s}\" reached {d} KiB of stack\n", .{ call.what, call.name, call.new, call.reached >> 10 });
        try call.made;
        try std.testing.expect(call.reached <= 256 << 10);
    }
}

test "on Windows a name of any form is converted to NT's as std converts it" {
    if (!is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try shakedown.check(std.testing.allocator, tmp.dir, fuzzNtName, .{});
}

fn fuzzNtName(root: std.Io.Dir, c: *Case) !void {
    const s = c.source;
    const starts = [_][]const u8{ "", "C:\\", "c:/", "C:", "\\", "\\\\", "\\\\.\\", "\\\\?\\" };
    const pieces = [_][]const u8{ "a", "b.txt", ".", "..", "...", " ", "NUL", "\\", "/", ":", "\u{e9}", "\u{1f600}" };
    var name: [128]u8 = undefined;
    // Half are of the two forms airlock converts itself.
    const start = starts[if (gen.int(s, u1) == 0) gen.intRange(s, usize, 0, 2) else gen.intRange(s, usize, 0, starts.len - 1)];
    @memcpy(name[0..start.len], start);
    var len = start.len;
    for (0..gen.intRange(s, usize, 0, 12)) |_| {
        const piece = pieces[gen.intRange(s, usize, 0, pieces.len - 1)];
        @memcpy(name[len..][0..piece.len], piece);
        len += piece.len;
    }
    const rest = gen.intRange(s, usize, 0, 4);
    for (name[len..][0..rest]) |*byte| byte.* = gen.int(s, u8);
    try expectStdName(root.handle, name[0 .. len + rest]);
}
