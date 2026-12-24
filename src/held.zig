//! The handles airlock holds, each with one owner: a file or a directory
//! airlock opened, which an aegis owner releases once, or the caller's
//! directory, lent, which airlock never releases.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const sys = @import("sys.zig");
const paths = @import("paths.zig");

/// A file airlock opened: released once, by `deinit(io)`, through `io`,
/// where a test's seam sees the close. A failure its close must report is
/// taken out first (`take`) and closed by hand.
pub const File = aegis.own.File;

/// A directory airlock opened: released once, by `deinit(io)`, as `File`.
pub const Dir = aegis.own.Dir;

/// The directory a name is in: one airlock opened and closes, the caller's
/// (or a batch's) lent to it, or none once it was let go. Its owner binds
/// where it is first used: one used and then returned by value goes
/// through `move`.
pub const Parent = union(enum) {
    owned: Dir,
    lent: aegis.own.Unowned(Io.Dir),
    closed,

    /// The directory that holds `sub_path`: `root` itself, lent, or the
    /// directory it names, opened. Separators at its end, as a directory's
    /// name may have, are not part of the name.
    pub fn open(io: Io, root: Io.Dir, sub_path: []const u8) sys.OpenDirError!Parent {
        const name = sub_path[0..@max(paths.trimmedEnd(sub_path), paths.rootEnd(sub_path))];
        const base_start = paths.baseStart(name);
        if (base_start == 0) return .{ .lent = .of(root) };
        return .{ .owned = .init(.{ .handle = try sys.openDir(io, root.handle, paths.parentPath(name, base_start)) }) };
    }

    /// The directory, lent to the caller; null once it was let go.
    pub fn get(p: *Parent) ?Io.Dir {
        return switch (p.*) {
            .owned => |*d| d.borrow().*,
            .lent => |d| d.get(),
            .closed => null,
        };
    }

    /// The directory, which is still held.
    pub fn dir(p: *Parent) Io.Dir {
        return switch (p.*) {
            .owned => |*d| d.borrow().*,
            .lent => |d| d.get(),
            .closed => aegis.assert.never("held.Parent.dir: the directory was let go"),
        };
    }

    /// Closes a directory airlock opened, and lets a lent one go.
    /// Idempotent.
    pub fn close(p: *Parent, io: Io) void {
        switch (p.*) {
            .owned => |*d| d.deinit(io),
            .lent, .closed => {},
        }
        p.* = .closed;
    }

    /// The parent at its new address: an opened directory's owner moves,
    /// and binds again where it is next used.
    pub fn move(p: *Parent) Parent {
        return switch (p.*) {
            .owned => |*d| .{ .owned = d.move() },
            .lent => |d| .{ .lent = d },
            .closed => .closed,
        };
    }
};

/// A name and the directory that holds it, opened before a call changes the
/// name and synced after it: one directory for both, whatever a link in the
/// path leads to by then. Its parent binds where it is first used, so it
/// stays in place from then until `close`.
pub const Entry = struct {
    /// The directory to sync.
    parent: Parent,
    /// Where a path is relative to that is no name in `parent`: a root alone,
    /// or on Windows a last part that is a path of its own (`a\C:x`).
    whole: ?aegis.own.Unowned(Io.Dir),
    /// The name in `dir()`, with the separators the caller put at its end:
    /// the system asks for a directory where there are any.
    name: []const u8,

    pub fn open(io: Io, root: Io.Dir, sub_path: []const u8) sys.OpenDirError!Entry {
        const parent: Parent = try .open(io, root, sub_path);
        const end = @max(paths.trimmedEnd(sub_path), paths.rootEnd(sub_path));
        const start = paths.baseStart(sub_path[0..end]);
        const base = sub_path[start..end];
        if (base.len == 0 or paths.rootEnd(base) != 0) return .{ .parent = parent, .whole = .of(root), .name = sub_path };
        return .{ .parent = parent, .whole = null, .name = sub_path[start..] };
    }

    /// The directory `name` is relative to.
    pub fn dir(e: *Entry) Io.Dir {
        return if (e.whole) |root| root.get() else e.parent.dir();
    }

    pub fn close(e: *Entry, io: Io) void {
        e.parent.close(io);
    }
};
