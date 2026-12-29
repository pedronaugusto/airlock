//! The parts of a path airlock takes apart: where its base starts, its
//! parent, its components. The paths are a caller's bytes, so these are
//! pure and fuzzed (src/fuzz_test.zig): any input gives indexes inside it,
//! never a read past either end.

const builtin = @import("builtin");
const std = @import("std");

const is_windows = builtin.target.os.tag == .windows;

/// Whose reading of a name a check goes by.
const Rules = enum { posix, windows };

/// The rules of the system airlock is built for.
const host: Rules = if (is_windows) .windows else .posix;

pub fn isSeparator(c: u8) bool {
    return separates(host, c);
}

fn separates(comptime rules: Rules, c: u8) bool {
    return c == '/' or (rules == .windows and c == '\\');
}

/// Where the last component of `path` starts: after its last separator or
/// its root, or 0. In `C:x` the root is `C:`, with no separator after it.
pub fn baseStart(path: []const u8) usize {
    return baseStartBy(host, path);
}

fn baseStartBy(comptime rules: Rules, path: []const u8) usize {
    const root = rootEndBy(rules, path);
    var i = path.len;
    while (i > root and !separates(rules, path[i - 1])) i -= 1;
    return i;
}

/// The directory part of `path`, given where its base starts (not 0). A
/// name at the root has the whole root: "/", and on Windows `C:\`, since
/// `C:` is that drive's current directory.
pub fn parentPath(path: []const u8, base_start: usize) []const u8 {
    return parentPathBy(host, path, base_start);
}

fn parentPathBy(comptime rules: Rules, path: []const u8, base_start: usize) []const u8 {
    return path[0..@max(rootEndBy(rules, path), base_start - 1)];
}

/// Whether `base`, a path's last part, can be the name of something airlock
/// puts in the directory before it: not empty, `.` or `..`, nor on Windows
/// one the system takes for a path of its own (`a\C:x`, whose `C:x` alone is
/// in that drive's current directory).
pub fn isName(base: []const u8) bool {
    return isNameBy(host, base);
}

fn isNameBy(comptime rules: Rules, base: []const u8) bool {
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return false;
    return rootEndBy(rules, base) == 0;
}

/// Where the separator before `end` is in `path`, or 0: the end of the
/// component before the one that ends at `end`.
pub fn previousSeparator(path: []const u8, end: usize) usize {
    var i = end;
    while (i > 0 and !isSeparator(path[i - 1])) i -= 1;
    while (i > 0 and isSeparator(path[i - 1])) i -= 1;
    return i;
}

/// Where `path`'s root ends, 0 for a relative one: "/", and on Windows a
/// drive (`C:\`, or `C:` for a path relative to that drive's directory) or a
/// share too, under a `\\?\` as without it.
pub fn rootEnd(path: []const u8) usize {
    return rootEndBy(host, path);
}

fn rootEndBy(comptime rules: Rules, path: []const u8) usize {
    const std_path = std.Io.Dir.path;
    if (rules == .posix) return std_path.parsePathPosix(path).root.len;
    const parsed = std_path.parsePathWindows(u8, path);
    const nt_prefix = "\\??\\"; // `\??\`, how the system itself spells `\\?\`
    if (parsed.kind != .local_device and !std.mem.startsWith(u8, path, nt_prefix)) return parsed.root.len;
    // Past the prefix, the names that say which volume: `C:`, `Volume{...}`,
    // or `UNC`, a server and its share.
    var end = componentEnd(rules, path, nt_prefix.len);
    if (std.ascii.eqlIgnoreCase(path[nt_prefix.len..end], "UNC")) {
        for (0..2) |_| end = componentEnd(rules, path, @min(end + 1, path.len));
    }
    return @min(end + 1, path.len);
}

fn componentEnd(comptime rules: Rules, path: []const u8, start: usize) usize {
    var end = start;
    while (end < path.len and !separates(rules, path[end])) end += 1;
    return end;
}

/// `path`'s length without its trailing separators.
pub fn trimmedEnd(path: []const u8) usize {
    var end = path.len;
    while (end > 0 and isSeparator(path[end - 1])) end -= 1;
    return end;
}

/// The components of `path[start..end]`, in order, the empty ones and `.`
/// left out.
pub const Components = struct {
    path: []const u8,
    at: usize,
    end: usize,

    pub fn next(c: *Components) ?[]const u8 {
        while (c.at < c.end) {
            while (c.at < c.end and isSeparator(c.path[c.at])) c.at += 1;
            var j = c.at;
            while (j < c.end and !isSeparator(c.path[j])) j += 1;
            const name = c.path[c.at..j];
            c.at = j;
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            return name;
        }
        return null;
    }
};

/// Why a path from untrusted input does not stay beneath the directory it
/// is resolved in. The reasons marked Windows are the Windows rules':
/// `escapes` gives them on Windows, `windowsEscapes` on every host.
pub const Escape = enum {
    /// No component: empty, separators alone, or `.` alone.
    empty,
    /// It starts at a root: a separator (Windows: `\`, and so a UNC share,
    /// too).
    absolute,
    /// A `..` component.
    parent,
    /// A NUL byte, which no system call takes.
    nul,
    /// Windows: a `:`, a drive (`C:x` is relative to that drive's own
    /// directory) or an alternate data stream (`a:b`).
    colon,
    /// Windows: a device name, which names the device in every directory:
    /// `CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, and `COM` or `LPT`
    /// with a digit or a superscript one, two or three, in any case, with
    /// any extension and spaces before it.
    device,
    /// Windows: a component ending in `.` or a space, which Windows strips
    /// (`.. ` is `..`).
    trailing,
    /// A component is a symbolic link (on Windows a junction too): found by
    /// the walk, not by a path's text.
    link,
};

/// Where `path` escapes, and why: the component's bounds in it.
pub const Escaped = struct { why: Escape, start: usize, end: usize };

/// Whether `path`, from untrusted input, stays beneath the directory it is
/// resolved in by its text alone: null when it does. Empty components and
/// `.` are passed over; the rules are the host's, so those marked Windows
/// hold there alone, where the system reads names that way. Pure: any input
/// gives bounds inside it.
pub fn escapes(path: []const u8) ?Escaped {
    return escapesBy(host, path);
}

/// As `escapes`, by the Windows rules on every host: `\` separates, and a
/// drive letter, a stream, a device name or a stripped end escapes. For a
/// reader of archives, whose names may be unpacked on another system. Pure.
pub fn windowsEscapes(path: []const u8) ?Escaped {
    return escapesBy(.windows, path);
}

fn escapesBy(comptime rules: Rules, path: []const u8) ?Escaped {
    if (path.len != 0 and separates(rules, path[0])) return .{ .why = .absolute, .start = 0, .end = 1 };
    var named = false;
    var at: usize = 0;
    while (at < path.len) {
        while (at < path.len and separates(rules, path[at])) at += 1;
        var j = at;
        while (j < path.len and !separates(rules, path[j])) j += 1;
        const name = path[at..j];
        defer at = j;
        if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
        const why: ?Escape = if (std.mem.findScalar(u8, name, 0) != null)
            .nul
        else if (std.mem.eql(u8, name, ".."))
            .parent
        else if (rules == .windows) windowsEscape(name) else null;
        if (why) |w| return .{ .why = w, .start = at, .end = j };
        named = true;
    }
    if (!named) return .{ .why = .empty, .start = 0, .end = path.len };
    return null;
}

/// Whether `target`, what a link in an untrusted tree says, leads out by its
/// text alone, whatever directory the link is in: it is absolute or empty, or
/// a component is one no name beneath a directory may be. A `..` is not: where
/// it leads is the walk's to know. Pure.
pub fn targetEscapes(target: []const u8) bool {
    return targetEscapesBy(host, target);
}

fn targetEscapesBy(comptime rules: Rules, target: []const u8) bool {
    if (target.len == 0 or separates(rules, target[0])) return true;
    if (std.mem.findScalar(u8, target, 0) != null) return true;
    if (rules == .posix) return false;
    var components = std.mem.splitAny(u8, target, "/\\");
    while (components.next()) |name| {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (windowsEscape(name) != null) return true;
    }
    return false;
}

test "a link's target leads out by a root, a NUL or, on Windows, a name that is no name, and never by its `..`" {
    const T = std.testing;
    inline for (.{ Rules.posix, Rules.windows }) |rules| {
        for ([_][]const u8{ "a", "../a/..", ".", "a//b/", "..." }) |target| {
            // Windows strips the last one's dots.
            const stripped = rules == .windows and std.mem.eql(u8, target, "...");
            try T.expectEqual(stripped, targetEscapesBy(rules, target));
        }
        for ([_][]const u8{ "", "/", "/a", "a/b\x00" }) |target| try T.expect(targetEscapesBy(rules, target));
    }
    for ([_][]const u8{ "C:\\x", "C:x", "\\x", "\\\\server\\share", "a\\b:s", "../nul", "a. /b" }) |target| {
        try T.expect(targetEscapesBy(.windows, target));
        try T.expectEqual(false, targetEscapesBy(.posix, target));
    }
}

fn windowsEscape(name: []const u8) ?Escape {
    if (std.mem.findScalar(u8, name, ':') != null) return .colon;
    const last = name[name.len - 1];
    if (last == '.' or last == ' ') return .trailing;
    if (isDevice(name)) return .device;
    return null;
}

/// Whether `name`'s stem (up to its first `.`, trailing spaces off) is one
/// of Windows' device names, in any case: `COM` and `LPT` with a digit or
/// a superscript one, two or three.
fn isDevice(name: []const u8) bool {
    var stem = name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
    while (stem.len != 0 and stem[stem.len - 1] == ' ') stem = stem[0 .. stem.len - 1];
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device| {
        if (std.ascii.eqlIgnoreCase(stem, device)) return true;
    }
    if (stem.len < 4) return false;
    const prefix = stem[0..3];
    if (!std.ascii.eqlIgnoreCase(prefix, "COM") and !std.ascii.eqlIgnoreCase(prefix, "LPT")) return false;
    const digit = stem[3..];
    if (digit.len == 1) return std.ascii.isDigit(digit[0]);
    // ¹ ² ³ in UTF-8.
    return digit.len == 2 and digit[0] == 0xc2 and (digit[1] == 0xb9 or digit[1] == 0xb2 or digit[1] == 0xb3);
}

test "a path escapes by a root, a parent, a NUL, or nothing named, by either system's rules" {
    const T = std.testing;
    for ([_]*const fn ([]const u8) ?Escaped{ &escapes, &windowsEscapes }) |check| {
        try T.expectEqual(null, check("a/b/c.txt"));
        try T.expectEqual(null, check("a//./b/"));
        try T.expectEqual(null, check("..a/b..c/...d"));
        try T.expectEqual(Escape.absolute, check("/etc/passwd").?.why);
        try T.expectEqual(Escape.parent, check("a/../../b").?.why);
        try T.expectEqualStrings("..", "a/../../b"[check("a/../../b").?.start..check("a/../../b").?.end]);
        try T.expectEqual(Escape.nul, check("a/b\x00c").?.why);
        for ([_][]const u8{ "", ".", "./." }) |p| try T.expectEqual(Escape.empty, check(p).?.why);
        for ([_][]const u8{ "/", "//" }) |p| try T.expectEqual(Escape.absolute, check(p).?.why);
    }
}

test "the Windows rules hold on every host: a root, a drive, a stream, a stripped end, a parent past a backslash" {
    const T = std.testing;
    const Case = struct { path: []const u8, why: Escape, part: []const u8 };
    for ([_]Case{
        .{ .path = "\\\\server\\share\\x", .why = .absolute, .part = "\\" },
        .{ .path = "\\x", .why = .absolute, .part = "\\" },
        .{ .path = "C:\\x", .why = .colon, .part = "C:" },
        .{ .path = "C:x", .why = .colon, .part = "C:x" },
        .{ .path = "a/b:stream", .why = .colon, .part = "b:stream" },
        .{ .path = "a\\..\\..\\b", .why = .parent, .part = ".." },
        .{ .path = "a/.. ", .why = .trailing, .part = ".. " },
        .{ .path = "a\\b.\\c", .why = .trailing, .part = "b." },
        .{ .path = ".\\", .why = .empty, .part = ".\\" },
    }) |c| {
        const found = windowsEscapes(c.path).?;
        try T.expectEqual(c.why, found.why);
        try T.expectEqualStrings(c.part, c.path[found.start..found.end]);
        if (is_windows) try T.expectEqual(found, escapes(c.path).?);
    }
    try T.expectEqual(null, windowsEscapes("a\\b\\c.txt"));
}

test "every Windows device name escapes on every host, in any case, with an extension and spaces before it" {
    const T = std.testing;
    const devices = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" };
    const ends = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "\xc2\xb9", "\xc2\xb2", "\xc2\xb3" };
    var buffer: [32]u8 = undefined;
    for (devices) |device| try expectDevice(device);
    for ([_][]const u8{ "COM", "LPT" }) |port| {
        for (ends) |end| try expectDevice(try std.mem.print(&buffer, "{s}{s}", .{ port, end }));
    }
    for ([_][]const u8{ "console", "nul1", "com", "lpt", "com10", "lpt\xc2\xb4", "conin", "a.nul", "x nul" }) |name| {
        try T.expectEqual(null, windowsEscapes(name));
    }
    if (!is_windows) try T.expectEqual(null, escapes("C:x/nul.txt/a. "));
}

fn expectDevice(device: []const u8) !void {
    var buffer: [32]u8 = undefined;
    for ([_][]const u8{ "", ".txt", " .txt", "  .tar.gz" }) |rest| {
        const path = try std.mem.print(&buffer, "a/{s}{s}/b", .{ device, rest });
        for (0..2) |_| {
            const found = windowsEscapes(path) orelse return error.DeviceNotFound;
            try std.testing.expectEqual(Escape.device, found.why);
            try std.testing.expectEqualStrings(path[2 .. path.len - 2], path[found.start..found.end]);
            for (path) |*c| c.* = std.ascii.toLower(c.*);
        }
    }
}

test "a name's directory is the whole root for a name at it, by either system's rules" {
    const Case = struct { path: []const u8, parent: []const u8, base: []const u8 };
    for ([_]Case{
        .{ .path = "/x", .parent = "/", .base = "x" },
        .{ .path = "/a/x", .parent = "/a", .base = "x" },
        .{ .path = "a/C:x", .parent = "a", .base = "C:x" },
    }) |c| try expectSplit(.posix, c.path, c.parent, c.base);
    for ([_]Case{
        .{ .path = "/x", .parent = "/", .base = "x" },
        .{ .path = "\\x", .parent = "\\", .base = "x" },
        .{ .path = "a\\x", .parent = "a", .base = "x" },
        .{ .path = "C:\\x", .parent = "C:\\", .base = "x" },
        .{ .path = "C:/x", .parent = "C:/", .base = "x" },
        .{ .path = "C:\\a\\x", .parent = "C:\\a", .base = "x" },
        // Relative to the drive's own current directory.
        .{ .path = "C:x", .parent = "C:", .base = "x" },
        .{ .path = "C:a\\x", .parent = "C:a", .base = "x" },
        .{ .path = "\\\\server\\share\\x", .parent = "\\\\server\\share\\", .base = "x" },
        .{ .path = "\\\\?\\C:\\x", .parent = "\\\\?\\C:\\", .base = "x" },
        .{ .path = "\\\\?\\C:\\a\\x", .parent = "\\\\?\\C:\\a", .base = "x" },
        .{ .path = "\\??\\C:\\x", .parent = "\\??\\C:\\", .base = "x" },
        .{ .path = "\\\\?\\UNC\\server\\share\\x", .parent = "\\\\?\\UNC\\server\\share\\", .base = "x" },
    }) |c| try expectSplit(.windows, c.path, c.parent, c.base);
    // A root names no file, with a separator at its end or without.
    for ([_][]const u8{ "C:", "C:\\", "\\\\server\\share", "\\\\?\\C:", "\\\\?\\C:\\", "\\\\?\\", "\\\\?\\UNC", "\\\\?\\UNC\\server" }) |root| {
        try std.testing.expectEqual(root.len, rootEndBy(.windows, root));
        try std.testing.expectEqual(root.len, baseStartBy(.windows, root));
    }
}

fn expectSplit(comptime rules: Rules, path: []const u8, parent: []const u8, base: []const u8) !void {
    const start = baseStartBy(rules, path);
    try std.testing.expectEqualStrings(base, path[start..]);
    try std.testing.expectEqualStrings(parent, parentPathBy(rules, path, start));
}

test "a name after a directory is no path of its own, by either system's rules" {
    const T = std.testing;
    for ([_][]const u8{ "", ".", ".." }) |base| {
        try T.expect(!isNameBy(.posix, base));
        try T.expect(!isNameBy(.windows, base));
    }
    for ([_][]const u8{ "x", "x.lock", "...", "config:x" }) |base| {
        try T.expect(isNameBy(.posix, base));
        try T.expect(isNameBy(.windows, base));
    }
    for ([_][]const u8{ "C:", "C:x" }) |base| {
        try T.expect(isNameBy(.posix, base));
        try T.expect(!isNameBy(.windows, base));
    }
}

test "a path's components are found from the end" {
    try std.testing.expectEqual(@as(usize, 1), previousSeparator("a/b", 3));
    try std.testing.expectEqual(@as(usize, 0), previousSeparator("a/b", 1));
    try std.testing.expectEqual(@as(usize, 1), previousSeparator("a//b", 4));
    try std.testing.expectEqual(@as(usize, 0), previousSeparator("abc", 3));
}
