//! A temporary folder: private to its user, under a name nobody can foresee,
//! removed with all that is in it.
//!
//! What it promises ends with the process: after a crash or a kill the folder
//! may be there, whole or in part, and is the caller's to remove, since nothing in
//! it says whether a process still uses it. Nothing in it is synced.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const aegis = @import("aegis");
const sys = @import("sys.zig");
const paths = @import("paths.zig");
const held = @import("held.zig");
const tree = @import("tree.zig");
const Staged = @import("Staged.zig");

const TempDir = @This();

const is_windows = builtin.target.os.tag == .windows;

/// Private: the folder while it is open.
handle: ?held.Dir,
/// The directory it was made in, lent: the caller closes it.
parent: aegis.own.Unowned(Io.Dir),
/// Its name there.
drawn: Staged.DrawnName,

/// How `create` names the folder.
pub const Options = struct {
    /// What its name starts with, before 26 random characters: at most 32
    /// bytes and no separator. A leading `.` hides it.
    prefix: []const u8 = ".",
};

/// What `create` can fail with.
pub const CreateError = sys.MakeDirError || sys.OpenDirNoFollowError || Io.RandomSecureError || error{
    /// The folder was made, but could be neither opened nor removed again: it
    /// is still in `parent`, empty.
    FolderLeft,
};

/// What `remove` can fail with.
pub const RemoveError = tree.Error;

/// The directory the system keeps temporary files in, read as the system reads it:
/// `TMPDIR`, or `/tmp`; on Windows `TMP`, `TEMP` or `USERPROFILE`, null where
/// none is set. Borrowed from `environ`, and not looked at: it may not be there.
pub fn systemPath(environ: *const std.process.Environ.Map) ?[]const u8 {
    const variables: []const []const u8 = if (is_windows) &.{ "TMP", "TEMP", "USERPROFILE" } else &.{"TMPDIR"};
    for (variables) |variable| {
        const path = environ.get(variable) orelse continue;
        if (path.len != 0) return path;
    }
    return if (is_windows) null else "/tmp";
}

/// Makes a folder in `parent`, which is borrowed until it ends. Only its user
/// may enter it, from the call that makes it: mode 0700, on Windows an access
/// list of its own, which what is made inside inherits. On macOS a `parent` with
/// an access list that is inherited gives it to the folder too, as to any other
/// made there. Its name has 128 bits from `Io.randomSecure`; without entropy
/// there is no folder. End it with `deinit`, `remove` or `keep`.
pub fn create(io: Io, parent: Io.Dir, options: Options) CreateError!TempDir {
    if (options.prefix.len > Staged.max_prefix or paths.baseStart(options.prefix) != 0) return error.BadPathName;
    var draws: u32 = 0;
    const drawn = while (true) {
        const candidate = try Staged.drawSecureName(io, options.prefix);
        sys.makeDir(io, parent.handle, candidate.constItems(), .private) catch |err| switch (err) {
            error.PathAlreadyExists => {
                draws += 1;
                if (draws < Staged.max_draws) continue;
                return err;
            },
            else => |e| return e,
        };
        break candidate;
    };
    const handle = sys.openDirNoFollow(io, parent.handle, drawn.constItems()) catch |err| {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        sys.removeDir(io, parent.handle, drawn.constItems()) catch |refused| {
            // Another took it away: none of it is left.
            if (refused == error.FileNotFound) return err;
            // A cancel is told at the task's next cancelation point.
            if (err == error.Canceled) io.recancel();
            return error.FolderLeft;
        };
        return err;
    };
    return .{ .handle = .init(.{ .handle = handle }), .parent = .of(parent), .drawn = drawn };
}

/// The folder, lent until it ends: open for listing, and for names relative to it.
pub fn dir(t: *TempDir) Io.Dir {
    if (t.handle) |*h| return h.borrow().*;
    aegis.assert.never("TempDir.dir: the folder was removed or kept");
}

/// Its name in the directory it was made in.
pub fn name(t: *const TempDir) []const u8 {
    return t.drawn.constItems();
}

/// The folder at its new address: what holds it binds where it is first used.
pub fn move(t: *TempDir) TempDir {
    return .{ .handle = if (t.handle) |*h| h.move() else null, .parent = t.parent, .drawn = t.drawn };
}

/// Closes the folder and leaves it, with what is in it, for the caller to use
/// by its name. Idempotent, and nothing after `remove`.
pub fn keep(t: *TempDir, io: Io) void {
    if (t.handle) |*h| h.deinit(io);
    t.handle = null;
}

/// Removes the folder and all that is in it. A link in it is removed and never
/// followed. What can be removed goes and the first error is returned; the
/// folder is then still there and `remove` may be called again. Nothing where
/// it was removed or kept.
pub fn remove(t: *TempDir, io: Io) RemoveError!void {
    if (t.handle == null) return;
    try tree.empty(io, t.dir());
    try sys.removeDir(io, t.parent.get().handle, t.name());
    t.keep(io);
}

/// `remove`, for a `defer`: idempotent, not ended by a cancel, and silent.
/// What cannot be removed stays; `remove` first says why.
pub fn deinit(t: *TempDir, io: Io) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // A deinit has nobody to tell, and its doc sends who needs to know to `remove`
    t.remove(io) catch t.keep(io);
}
