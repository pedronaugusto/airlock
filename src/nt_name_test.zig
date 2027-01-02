//! Windows: the name a call is given in NT's form, and the stack that takes.
//! airlock converts the two common forms itself (`sys.ntName`), and std's own
//! conversion is the model it is held to, by a table and by shakedown `check`.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const sys = @import("sys.zig");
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

test "on Windows a file and a directory are opened by name, relative or absolute, in 384 KiB of stack" {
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
    const Opener = struct {
        root: windows.HANDLE,
        name: []const u8,
        is_dir: bool,
        opened: (sys.OpenDirError || sys.OpenFileError)!void = {},
        reached: usize = 0,

        fn run(o: *@This()) void {
            o.opened = o.open();
            const block = windows.teb();
            o.reached = @intFromPtr(block.NtTib.StackBase) - @intFromPtr(block.NtTib.StackLimit);
        }

        fn open(o: *@This()) (sys.OpenDirError || sys.OpenFileError)!void {
            const task_io = std.testing.io;
            sys.release(task_io, if (o.is_dir) try sys.openDir(task_io, o.root, o.name) else try sys.openFile(task_io, o.root, o.name, .sync));
        }
    };
    for ([_]Opener{
        .{ .root = tmp.dir.handle, .name = "sub/file", .is_dir = false },
        .{ .root = tmp.dir.handle, .name = file, .is_dir = false },
        .{ .root = tmp.dir.handle, .name = "sub", .is_dir = true },
        .{ .root = tmp.dir.handle, .name = dir, .is_dir = true },
    }) |case| {
        var opener = case;
        const thread = try std.Thread.spawn(.{ .stack_size = 64 << 10 }, Opener.run, .{&opener});
        thread.join();
        try opener.opened;
        errdefer std.debug.print("\"{s}\" took {d} KiB of stack\n", .{ opener.name, opener.reached >> 10 });
        try std.testing.expect(opener.reached <= 384 << 10);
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
