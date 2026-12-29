//! A directory removed with all that is in it, in constant memory and with
//! two directories open, whatever its depth. A directory is opened by its
//! name in an open one, without following a link, so a link in the tree is
//! removed and what it leads to is never touched.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const sys = @import("sys.zig");
const held = @import("held.zig");
const names = @import("names.zig");
const platform = @import("platform.zig");
const Staged = @import("Staged.zig");

/// Everything a removal of a tree can meet. The names in it are the
/// system's own, but a caller's name may be one no file has.
pub const Error = Io.Dir.Iterator.Error || sys.OpenDirNoFollowError || sys.RemoveDirError || sys.StatPathError || Io.Dir.RenameError;

/// Removes `name` in `parent`: a file, a link, or a directory and all that is
/// in it, as `empty` says.
pub fn remove(io: Io, parent: Io.Dir, name: []const u8) Error!void {
    switch (try removeOne(io, parent, name, .unknown)) {
        .removed => return,
        .not_empty => {},
    }
    var top: held.Dir = .init(.{
        .handle = sys.openDirNoFollow(io, parent.handle, name) catch |err| switch (err) {
            // A link took its place since.
            error.IsLink => return sys.unlink(io, parent.handle, name),
            else => |e| return e,
        },
    });
    {
        defer top.deinit(io);
        try empty(io, top.borrow().*);
    }
    return sys.removeDir(io, parent.handle, name);
}

/// Removes everything in `top`, which stays. What can be removed goes, and the
/// first error of what cannot is returned; a cancel ends it at once. A directory
/// below the first level that is not empty is moved into `top` under a random
/// name and met there on the next pass, so where the call fails one may be left
/// under such a name.
pub fn empty(io: Io, top: Io.Dir) Error!void {
    // Every pass that goes on has removed a name or lifted one, and a name is
    // lifted once: a tree nobody adds to ends.
    while (true) {
        var pass: Pass = .{};
        var it = top.iterate();
        while (try it.next(io)) |entry| {
            try io.checkCancel();
            removeTop(io, top, entry, &pass) catch |err| try pass.note(err);
        }
        if (pass.progress) continue;
        if (pass.first) |err| return err;
        return;
    }
}

/// What one listing of the top directory came to.
const Pass = struct {
    /// A name went, or came up a level.
    progress: bool = false,
    first: ?Error = null,

    fn note(p: *Pass, err: Error) Io.Cancelable!void {
        switch (err) {
            error.Canceled => return error.Canceled,
            // Somebody else removed it since the listing.
            error.FileNotFound => {},
            else => if (p.first == null) {
                p.first = err;
            },
        }
    }
};

/// One entry of the top directory: removed, or a directory that is not empty
/// emptied of its files, its own directories lifted into `top`, and removed.
fn removeTop(io: Io, top: Io.Dir, entry: Io.Dir.Entry, pass: *Pass) Error!void {
    switch (try removeOne(io, top, entry.name, entry.kind)) {
        .removed => {
            pass.progress = true;
            return;
        },
        .not_empty => {},
    }
    var sub: held.Dir = .init(.{
        .handle = sys.openDirNoFollow(io, top.handle, entry.name) catch |err| switch (err) {
            // A link took its place since the listing.
            error.IsLink => {
                try sys.unlink(io, top.handle, entry.name);
                pass.progress = true;
                return;
            },
            else => |e| return e,
        },
    });
    {
        defer sub.deinit(io);
        const dir = sub.borrow().*;
        var it = dir.iterate();
        while (try it.next(io)) |inner| {
            try io.checkCancel();
            removeInner(io, top, dir, inner, pass) catch |err| try pass.note(err);
        }
    }
    try sys.removeDir(io, top.handle, entry.name);
    pass.progress = true;
}

/// One entry of a directory in the top one: removed, or lifted.
fn removeInner(io: Io, top: Io.Dir, dir: Io.Dir, entry: Io.Dir.Entry, pass: *Pass) Error!void {
    switch (try removeOne(io, dir, entry.name, entry.kind)) {
        .removed => {},
        .not_empty => {
            const lifted = Staged.drawName(io, ".");
            try names.renameUnsynced(io, dir, entry.name, top, lifted.constItems(), platform.default_busy_deadline);
        },
    }
    pass.progress = true;
}

/// Removes `name` in `dir` unless it is a directory that is not empty. `kind` is
/// what the listing said, which may say nothing.
fn removeOne(io: Io, dir: Io.Dir, name: []const u8, kind: Io.File.Kind) Error!enum { removed, not_empty } {
    if (kind != .directory and try removeFile(io, dir, name)) return .removed;
    sys.removeDir(io, dir.handle, name) catch |err| switch (err) {
        error.DirNotEmpty => return .not_empty,
        // A file or a link took its place since the listing.
        error.NotDir => try sys.unlink(io, dir.handle, name),
        else => |e| return e,
    };
    return .removed;
}

/// Removes a file or a link; false where `name` is a directory.
fn removeFile(io: Io, dir: Io.Dir, name: []const u8) Error!bool {
    sys.unlink(io, dir.handle, name) catch |err| switch (err) {
        error.IsDir => return false,
        // What macOS and the BSDs answer for a directory, and what every
        // system does for a file that may not be removed.
        error.PermissionDenied, error.AccessDenied => {
            const stat = try sys.statPath(io, dir.handle, name, false);
            return if (stat.kind == .directory) false else err;
        },
        else => |e| return e,
    };
    return true;
}
