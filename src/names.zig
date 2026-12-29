//! Names made durable: renames, removals, new directories and symbolic
//! links, each with the directory syncs that make it survive a power cut,
//! and the removal of temps a crash left behind.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Blocking = @import("Blocking.zig");
const sys = @import("sys.zig");
const platform = @import("platform.zig");
const level_mod = @import("level.zig");
const aegis = @import("aegis");
const assert = aegis.assert;
const Staged = @import("Staged.zig");
const paths = @import("paths.zig");
const held = @import("held.zig");
const Parent = held.Parent;
const Entry = held.Entry;
const Level = level_mod.Level;
const Reached = level_mod.Reached;
const SyncOptions = level_mod.SyncOptions;
const Fallback = level_mod.Fallback;

const is_windows = builtin.target.os.tag == .windows;
const is_darwin = builtin.target.os.tag.isDarwin();

const diagnostics_mod = @import("diagnostics.zig");
/// The errors behind `error.PublishedNotDurable`.
pub const SyncAfterError = diagnostics_mod.SyncAfterError;
/// Where a call puts what its result hides.
pub const Diagnostics = diagnostics_mod.Diagnostics;
/// What a removal of a name airlock made can fail with.
pub const LeftError = diagnostics_mod.LeftError;
const noteLeft = diagnostics_mod.noteLeft;

pub const RenameOptions = struct {
    sync: SyncOptions = .{},
    /// Windows: how long to retry a rename a scanner or indexer is
    /// blocking. 0 = once.
    busy_deadline: Io.Duration = platform.default_busy_deadline,
    /// Filled in when the call returns `error.PublishedNotDurable`, and when
    /// `renamePreserve` cannot take away a link it made and gave up.
    diagnostics: ?*Diagnostics = null,
};

pub const RenameError = Io.Dir.RenameError || error{
    /// The rename happened; a directory sync after it failed or was
    /// canceled. `diagnostics` says which.
    PublishedNotDurable,
};

/// Renames `old` (relative to `old_dir`) to `new` (relative to `new_dir`),
/// replacing `new` if it exists, then syncs the directory that holds `new`
/// and, when it is a different one, the directory that held `old`: on a
/// filesystem that does not journal both entries together a crash must not
/// leave both names or neither. Both directories are opened before the rename
/// and held, so the ones synced are the ones it changed, and one that cannot be
/// opened (a directory this process may write to and not read) fails the call
/// with nothing renamed. Any error after the rename is
/// `error.PublishedNotDurable`, so a caller can tell "not renamed" from
/// "renamed, not yet durable". A directory sync the filesystem refuses
/// leaves the rename `.ordered`. The level is `.data` or `.full`: a rename
/// that syncs nothing is `renameUnsynced`, which has no sync to fail.
pub fn rename(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, options: RenameOptions) RenameError!Reached {
    assert.invariant(@backingInt(options.sync.level) >= @backingInt(Level.data), "airlock.rename: a rename that syncs nothing is renameUnsynced");
    var to = Entry.open(io, new_dir, new) catch |err| return notRenamed(err);
    defer to.close(io);
    var from = Entry.open(io, old_dir, old) catch |err| return notRenamed(err);
    defer from.close(io);
    try renameUnsynced(io, from.dir(), from.name, to.dir(), to.name, options.busy_deadline);
    return syncRenamed(io, &from, &to, options) catch |err| return notDurable(options.diagnostics, err);
}

/// A rename not made, for a directory that could not be opened, in the
/// rename's own errors.
fn notRenamed(err: sys.OpenDirError) Io.Dir.RenameError {
    return switch (err) {
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        error.InputOutput => error.HardwareFailure,
        else => |e| e,
    };
}

/// The rename `rename` makes, with no sync after it: `old` (relative to
/// `old_dir`) to `new` (relative to `new_dir`), replacing `new`, atomic for
/// the name but not durable, as git renames. On Windows it is retried for
/// up to `busy_deadline` while a scanner or indexer holds either name.
pub fn renameUnsynced(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, busy_deadline: Io.Duration) Io.Dir.RenameError!void {
    if (is_windows) return switch (try renameWindows(io, old_dir, old, new_dir, new, busy_deadline, true)) {
        .renamed => {},
        .taken => error.DirNotEmpty,
    };
    return sys.rename(io, old_dir.handle, old, new_dir.handle, new);
}

/// What `renamePreserveUnsynced` can fail with.
pub const RenamePreserveUnsyncedError = Io.Dir.RenamePreserveError;

/// What `renamePreserve` can fail with.
pub const RenamePreserveError = RenamePreserveUnsyncedError || error{
    /// The rename happened; a directory sync after it failed or was
    /// canceled. `diagnostics` says which.
    PublishedNotDurable,
};

/// Renames `old` (relative to `old_dir`) to `new` (relative to `new_dir`)
/// only where nothing is at `new`, then syncs as `rename` does. The level is
/// `.data` or `.full`: one that syncs nothing is `renamePreserveUnsynced`,
/// which has no sync to fail. Whatever is at `new`, a file, a directory, a
/// link to nothing or `old` itself, is left as it is and the call is
/// `error.PathAlreadyExists`, the same on every host. A new spelling of
/// `old`'s own name, where the file system reads both as one name (another
/// case), is the file system's to rename or refuse.
///
/// The check and the rename are one step (`renameat2(NOREPLACE)`,
/// `renameatx_np(RENAME_EXCL)`, a Windows rename that does not replace). A
/// file system without that step is given a hard link at `new`, which never
/// replaces, and `old` is removed after it: a crash between the two leaves
/// the file under both names. An `old` that cannot be removed fails the
/// call, and the link is taken away again; `diagnostics` says when it could
/// not be. Without hard links either, or where `old` is a directory, which
/// has none, it is `error.OperationUnsupported`, and nothing changed.
pub fn renamePreserve(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, options: RenameOptions) RenamePreserveError!Reached {
    assert.invariant(@backingInt(options.sync.level) >= @backingInt(Level.data), "airlock.renamePreserve: a rename that syncs nothing is renamePreserveUnsynced");
    var to = Entry.open(io, new_dir, new) catch |err| return unlessTaken(io, notRenamed(err), old_dir, old, new_dir, new);
    defer to.close(io);
    var from = Entry.open(io, old_dir, old) catch |err| return unlessTaken(io, notRenamed(err), old_dir, old, new_dir, new);
    defer from.close(io);
    try renameNew(io, from.dir(), from.name, to.dir(), to.name, options.busy_deadline, options.diagnostics);
    return syncRenamed(io, &from, &to, options) catch |err| return notDurable(options.diagnostics, err);
}

/// The rename `renamePreserve` makes, with no sync after it: `old` (relative
/// to `old_dir`) to `new` (relative to `new_dir`) only where nothing is at
/// `new`, refused and left as `renamePreserve` says, but not durable. On
/// Windows it is retried for up to `busy_deadline` while a scanner or indexer
/// holds either name. Where the file was linked at `new` and neither `old` nor
/// that link can be removed, the call fails and the file has both names: only
/// `renamePreserve`, with `diagnostics`, tells that from a rename not made.
pub fn renamePreserveUnsynced(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, busy_deadline: Io.Duration) RenamePreserveUnsyncedError!void {
    return renameNew(io, old_dir, old, new_dir, new, busy_deadline, null);
}

fn renameNew(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, busy: Io.Duration, diagnostics: ?*Diagnostics) Io.Dir.RenamePreserveError!void {
    if (is_darwin or is_windows) {
        if (try isSameFile(io, old_dir, old, new_dir, new)) return error.PathAlreadyExists;
    }
    const how = claim(io, old_dir, old, new_dir, new, busy) catch |err| return unlessTaken(io, err, old_dir, old, new_dir, new);
    if (how == .linked) try dropLinked(io, old_dir, old, new_dir, new, diagnostics);
}

/// `err`, or `error.PathAlreadyExists` where it is one a system may answer
/// before it looks at `new`, and something is there.
fn unlessTaken(io: Io, err: Io.Dir.RenamePreserveError, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8) Io.Dir.RenamePreserveError {
    return switch (err) {
        error.AccessDenied,
        error.PermissionDenied,
        error.FileBusy,
        error.IsDir,
        error.NotDir,
        error.DirNotEmpty,
        error.CrossDevice,
        error.ReadOnlyFileSystem,
        error.OperationUnsupported,
        => if (isTaken(io, old_dir, old, new_dir, new) catch |canceled| return canceled) error.PathAlreadyExists else err,
        else => err,
    };
}

/// How the file came to be under its new name: moved, or linked there with
/// its old name still to remove.
const Claimed = enum { renamed, linked };

fn claim(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, busy: Io.Duration) Io.Dir.RenamePreserveError!Claimed {
    if (is_windows) return switch (try renameWindows(io, old_dir, old, new_dir, new, busy, false)) {
        .renamed => .renamed,
        .taken => error.PathAlreadyExists,
    };
    sys.renameNoReplace(io, old_dir.handle, old, new_dir.handle, new) catch |err| switch (err) {
        error.AlreadyExists => return error.PathAlreadyExists,
        error.Refused => {
            sys.link(io, old_dir.handle, old, new_dir.handle, new) catch |link_err| return switch (link_err) {
                error.AlreadyExists => error.PathAlreadyExists,
                error.Refused => error.OperationUnsupported,
                else => |e| e,
            };
            return .linked;
        },
        else => |e| return e,
    };
    return .renamed;
}

/// Removes `old` once its file is linked at `new`, or takes the link away
/// again. A cancel waits for the task's next cancelation point: it must not
/// leave the file under both names.
fn dropLinked(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, diagnostics: ?*Diagnostics) Io.Dir.RenameError!void {
    sys.unlinkLeftover(io, old_dir.handle, old) catch |err| switch (err) {
        // Gone by another's hand: the file is under its new name alone.
        error.FileNotFound => {},
        else => |e| {
            sys.unlinkLeftover(io, new_dir.handle, new) catch |left| noteLeft(diagnostics, left);
            return switch (e) {
                error.FileSystem => error.HardwareFailure,
                else => |x| x,
            };
        },
    };
}

/// Whether something is at `new`, a link itself and not what it names.
/// What cannot be asked is not known to be there. On Windows `old`'s own
/// file there is `old`'s name spelled another way, `isSameFile` having told
/// every other name of it apart: that name is not taken, only busy or denied.
fn isTaken(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8) Io.Cancelable!bool {
    const there = try identify(io, new_dir, new, false) orelse return false;
    return !is_windows or !sameId(there, try identify(io, old_dir, old, false));
}

/// The identity of what is at `name`, or null where it cannot be asked.
fn identify(io: Io, dir: Io.Dir, name: []const u8, follow: bool) Io.Cancelable!?sys.Id {
    return sys.statIdPath(io, dir.handle, name, follow) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        else => null,
    };
}

/// Whether `new` names the file `old` does and is not `old`'s own name
/// spelled another way: Darwin and Windows take a rename of a name to itself
/// for one already made, whatever they are told of replacing, and Windows
/// may take one between two hard links of a file so.
fn isSameFile(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8) Io.Cancelable!bool {
    const from = old[0..paths.trimmedEnd(old)];
    const to = new[0..paths.trimmedEnd(new)];
    const from_start = paths.baseStart(from);
    const to_start = paths.baseStart(to);
    const same_base = std.mem.eql(u8, from[from_start..], to[to_start..]);
    // Darwin refuses a second link of the file itself.
    if (!is_windows and !same_base) return false;
    if (!sameId(try identify(io, new_dir, new, false), try identify(io, old_dir, old, false))) return false;
    if (same_base) return true;
    const from_parent = if (from_start == 0) "." else paths.parentPath(from, from_start);
    const to_parent = if (to_start == 0) "." else paths.parentPath(to, to_start);
    if (!sameId(try identify(io, new_dir, to_parent, true), try identify(io, old_dir, from_parent, true))) return true;
    return !sys.isRespelled(from[from_start..], to[to_start..]);
}

/// Whether both were found, and are one file.
fn sameId(a: ?sys.Id, b: ?sys.Id) bool {
    const x = a orelse return false;
    const y = b orelse return false;
    return x.volume == y.volume and x.file == y.file;
}

/// Syncs the directory that holds the new name, then the one that held the
/// old, once where they are one.
fn syncRenamed(io: Io, from: *Entry, to: *Entry, options: RenameOptions) SyncAfterError!Reached {
    var reached = try syncOne(io, options.sync.blocking, to.parent.dir(), options.busy_deadline);
    if (!try sameDirectory(io, to.parent.dir(), from.parent.dir())) {
        reached = Reached.min(reached, try syncOne(io, options.sync.blocking, from.parent.dir(), options.busy_deadline));
    }
    return reached;
}

/// Records `cause` and returns `error.PublishedNotDurable`.
fn notDurable(diagnostics: ?*Diagnostics, cause: SyncAfterError) error{PublishedNotDurable} {
    if (diagnostics) |d| d.cause = cause;
    return error.PublishedNotDurable;
}

const Renamed = enum { renamed, taken };

/// Renames by a handle on `old`, retried while another process holds either
/// name: the open of `old` as well as the rename, in one `busy`. `taken`:
/// what is at `new` stays, whatever it is without `replace`, a directory with
/// it.
fn renameWindows(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8, busy: Io.Duration, replace: bool) Io.Dir.RenameError!Renamed {
    var backoff: platform.Backoff = .start(io, busy);
    const handle = while (true) {
        break sys.openFileWindows(io, old_dir.handle, old, .rename) catch |err| switch (err) {
            // Held without sharing the right to rename it.
            error.FileBusy => {
                // For what is there: no wait ends that.
                if (!replace and try isTaken(io, old_dir, old, new_dir, new)) return .taken;
                if (try backoff.wait(io)) continue;
                return error.FileBusy;
            },
            else => |e| return switch (e) {
                error.FileNotFound => error.FileNotFound,
                error.AccessDenied => error.AccessDenied,
                error.PermissionDenied => error.PermissionDenied,
                error.IsDir => error.IsDir,
                error.NotDir => error.NotDir,
                error.NameTooLong => error.NameTooLong,
                error.BadPathName => error.BadPathName,
                error.NetworkNotFound => error.NetworkNotFound,
                error.NoDevice => error.NoDevice,
                error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
                error.SystemResources => error.SystemResources,
                error.AntivirusInterference => error.AntivirusInterference,
                error.Canceled => error.Canceled,
                else => error.Unexpected,
            },
        };
    };
    defer sys.release(io, handle);
    while (true) {
        const outcome = try sys.renameByHandle(io, handle, old_dir.handle, old, new_dir.handle, new, replace);
        switch (outcome) {
            .renamed => return .renamed,
            .collision => return .taken,
            .denied, .sharing => {
                // Denied for what is there: no wait ends that.
                if (!replace and try isTaken(io, old_dir, old, new_dir, new)) return .taken;
                if (try backoff.wait(io)) continue;
                return if (outcome == .denied) error.AccessDenied else error.FileBusy;
            },
        }
    }
}

pub const RemoveError = sys.UnlinkError || error{
    /// The name is gone; the directory sync after it failed or was
    /// canceled. `diagnostics` says which.
    PublishedNotDurable,
};

/// Removes a file, or a link itself, and syncs the directory that held it;
/// a directory is an error and stays, an empty one too. On Windows the
/// delete has POSIX semantics: the name goes at once, even while another
/// process holds the file open. The directory to sync is opened before the
/// removal and held, so one that cannot be opened fails the call with nothing
/// removed. Any error after the removal is `error.PublishedNotDurable`. Below
/// `.data` nothing is synced, and only the name is asked for.
pub fn remove(io: Io, dir: Io.Dir, sub_path: []const u8, options: RenameOptions) RemoveError!Reached {
    if (@backingInt(options.sync.level) < @backingInt(Level.data)) {
        try sys.unlink(io, dir.handle, sub_path);
        return .none;
    }
    var entry = Entry.open(io, dir, sub_path) catch |err| return notRemoved(err);
    defer entry.close(io);
    try sys.unlink(io, entry.dir().handle, entry.name);
    return syncOne(io, options.sync.blocking, entry.parent.dir(), options.busy_deadline) catch |err| return notDurable(options.diagnostics, err);
}

/// A removal not made, for a directory that could not be opened, in the
/// removal's own errors.
fn notRemoved(err: sys.OpenDirError) sys.UnlinkError {
    return switch (err) {
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        error.InputOutput, error.NoDevice => error.FileSystem,
        else => |e| e,
    };
}

// ---------------------------------------------------------------------
// New directories
// ---------------------------------------------------------------------

pub const MakePathOptions = struct {
    sync: SyncOptions = .{},
    /// Sync the names of the path's directories that were there already too,
    /// each in the directory it is in. A process that died after creating a
    /// directory and before syncing its name leaves one that looks like any
    /// other and that a power cut can still take, with all that was made
    /// durable in it since. For a program that can tell its directory may be
    /// such a one: it costs a directory sync for each name in the path. A
    /// directory this process may not open or sync is passed over, at once,
    /// and `Made.unsynced` counts it; on Windows one another process holds is
    /// waited for first, up to 2 s. The names are the path's own: those that
    /// lead to `dir`, or to what a link in the path points at, are not in it.
    sync_existing: bool = false,
    /// Filled in when the call returns `error.PublishedNotDurable`.
    diagnostics: ?*Diagnostics = null,
};

pub const MakePathError = sys.MakeDirError || sys.OpenDirError || platform.DirSyncError || error{
    /// A directory was created; the sync of the directory that received
    /// it failed or was canceled.
    PublishedNotDurable,
};

/// What `makePath` did: how many directories it created, and what the
/// syncs of their parents reached. `.none` when it synced nothing: nothing
/// airlock did made the existing directories durable.
pub const Made = struct {
    reached: Reached,
    created: u32,
    /// With `MakePathOptions.sync_existing`: how many names that were there
    /// already are in a directory this process may not open or sync.
    /// `reached` says nothing of them.
    unsynced: u32 = 0,
};

/// How many times `makePath` starts again when a directory it was about to
/// create into vanished (a concurrent prune).
const max_vanished = 8;

/// Creates every missing directory of `sub_path`, relative to `dir`, and
/// syncs the directory each new one was created in, so a file published
/// into the deepest one later is not lost with a parent nobody synced (the
/// mkdir case of Pillai et al., OSDI '14). A directory another process
/// creates first is taken as it is, and its parent is synced all the same.
/// When a parent vanishes under it, it starts again, a few times. A
/// directory that was there already is taken for durable, unless
/// `options.sync_existing` says to sync its name too.
pub fn makePath(io: Io, dir: Io.Dir, sub_path: []const u8, options: MakePathOptions) MakePathError!Made {
    var made: Made = .{ .reached = .full, .created = 0 };
    var synced = false;
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        makeMissing(io, dir, sub_path, options, &made, &synced) catch |err| switch (err) {
            error.FileNotFound => if (tries + 1 < max_vanished) continue else return err,
            else => |e| return e,
        };
        break;
    }
    if (!synced) made.reached = .none;
    return made;
}

/// One pass of `makePath`: the deepest directory of `sub_path` that
/// exists, then each missing one under it. `FileNotFound` means a
/// directory vanished on the way, and the caller starts again.
fn makeMissing(io: Io, dir: Io.Dir, sub_path: []const u8, options: MakePathOptions, made: *Made, synced: *bool) MakePathError!void {
    const root = paths.rootEnd(sub_path);
    const end = @max(root, paths.trimmedEnd(sub_path));
    // The deepest prefix that exists, from the whole path back to its root:
    // an absolute path's names are never `dir`'s.
    var start = end;
    const deepest: ?sys.Handle = while (start > 0) {
        if (sys.openDir(io, dir.handle, sub_path[0..start])) |handle| break handle else |err| switch (err) {
            error.FileNotFound => {
                if (start == root) return error.FileNotFound;
                start = @max(root, paths.previousSeparator(sub_path, start));
            },
            else => |e| return e,
        }
    } else null;
    var parent: Parent = if (deepest) |handle| .{ .owned = .init(.{ .handle = handle }) } else .{ .lent = .of(dir) };
    defer parent.close(io);
    if (options.sync_existing and @backingInt(options.sync.level) >= @backingInt(Level.data)) {
        made.unsynced = 0;
        syncExisting(io, dir, sub_path[0..start], root, options.sync.blocking, made, synced) catch |err| {
            if (err == error.FileNotFound or made.created == 0) return err;
            return notDurable(options.diagnostics, err);
        };
    }
    var components: paths.Components = .{ .path = sub_path, .at = start, .end = end };
    while (components.next()) |name| {
        const created = if (sys.makeDir(io, parent.dir().handle, name, .shared)) true else |err| switch (err) {
            error.PathAlreadyExists => false,
            else => |e| return e,
        };
        if (created) made.created += 1;
        if (@backingInt(options.sync.level) >= @backingInt(Level.data)) {
            // Whoever created it, its entry is synced before anything goes
            // under it.
            const reached = syncOne(io, options.sync.blocking, parent.dir(), platform.default_busy_deadline) catch |err| {
                if (made.created == 0) return err;
                return notDurable(options.diagnostics, err);
            };
            made.reached = Reached.min(made.reached, reached);
            synced.* = true;
        }
        const child = try sys.openDir(io, parent.dir().handle, name);
        parent.close(io);
        parent = .{ .owned = .init(.{ .handle = child }) };
    }
}

/// Syncs the name of each directory of `path`, all of them there, from the
/// first one down. The directory a name is in is opened by the path that
/// leads to it, so `..` and a link lead where the system takes them, and one
/// that may be entered and not read hides only the names in it.
fn syncExisting(io: Io, dir: Io.Dir, path: []const u8, root: usize, blocking: ?*Blocking, made: *Made, synced: *bool) platform.DirSyncError!void {
    var components: paths.Components = .{ .path = path, .at = root, .end = path.len };
    while (components.next()) |name| {
        // Not a name in a directory: the way back out of one.
        if (std.mem.eql(u8, name, "..")) continue;
        const before = path[0 .. components.at - name.len];
        const reached = syncAt(io, dir, before[0..@max(root, paths.trimmedEnd(before))], blocking) catch |err| switch (err) {
            // Its owner's to sync, not this process's.
            error.AccessDenied, error.PermissionDenied => {
                made.unsynced += 1;
                continue;
            },
            else => |e| return e,
        };
        made.reached = Reached.min(made.reached, reached);
        synced.* = true;
    }
}

/// Syncs the directory at `path`, `dir` itself for an empty one. On Windows
/// another process's hold on it is waited for, and a refusal is not: the
/// directories above a user's own refuse this open every time.
fn syncAt(io: Io, dir: Io.Dir, path: []const u8, blocking: ?*Blocking) platform.DirSyncError!Reached {
    if (is_windows) {
        const flush = try platform.openDirFlush(io, dir.handle, path, platform.default_busy_deadline, .answer);
        defer if (flush) |h| sys.release(io, h);
        return reachedBy(try platform.flushDir(io, blocking, flush, null));
    }
    if (path.len == 0) return syncOne(io, blocking, dir, platform.default_busy_deadline);
    var opened: Parent = .{ .owned = .init(.{ .handle = try sys.openDir(io, dir.handle, path) }) };
    defer opened.close(io);
    return syncOne(io, blocking, opened.dir(), platform.default_busy_deadline);
}

// ---------------------------------------------------------------------
// A path beneath a root
// ---------------------------------------------------------------------

/// Why and where a path was refused: the component, a slice of the path.
pub const Refusal = struct { why: paths.Escape, component: []const u8 };

/// What `resolve` does with a missing directory, and where it says why it
/// failed.
pub const ResolveOptions = struct {
    /// Create the directories the path names that are missing, each synced
    /// into its parent as `makePath` syncs (an extractor's); null: a missing
    /// one is `error.FileNotFound`.
    create: ?SyncOptions = null,
    /// Filled in when the call returns `error.Escapes`.
    refusal: ?*Refusal = null,
    /// Filled in when the call returns `error.PublishedNotDurable`.
    diagnostics: ?*Diagnostics = null,
};

/// What `resolve` can fail with. Only `Escapes` says the path is not to be
/// trusted; the rest is the filesystem's.
pub const ResolveError = sys.OpenDirError || sys.MakeDirError || platform.DirSyncError || error{
    /// The path leaves the root: by its text (absolute, `..`, and on
    /// Windows a drive, a stream, a device or a stripped end) or through a
    /// symbolic link (on Windows a junction too) in a directory component.
    /// `ResolveOptions.refusal` says which and where.
    Escapes,
    /// A directory was created; the sync of the directory that received it
    /// failed or was canceled.
    PublishedNotDurable,
};

/// A path resolved beneath a root: the directory its last component is
/// named in, held, and that name.
pub const Resolved = struct {
    /// Private: the directory, the root itself lent or one opened.
    parent: Parent,
    /// The last component: what the caller creates, opens, renames or
    /// removes in `dir()`. It may itself be a link: airlock's own calls on
    /// it replace the name in one step and never write through it; a caller
    /// opening it says not to follow one.
    name: []const u8,

    /// The directory `name` is in.
    pub fn dir(r: *Resolved) Io.Dir {
        return r.parent.dir();
    }

    /// Closes the directory, when it is not the root.
    pub fn close(r: *Resolved, io: Io) void {
        r.parent.close(io);
    }
};

/// Resolves `path`, from untrusted input (an archive's member, a patch's
/// file), beneath `root`: refused (`error.Escapes`) unless every component
/// stays below it, by its text (`paths.escapes`) and on disk, each directory
/// opened from the one before without following a link, so a link planted
/// in the tree (an archive's earlier member) is never entered, and nothing
/// can be swapped in between the check and the use. With
/// `options.create`, the missing directories are created on the way.
pub fn resolve(io: Io, root: Io.Dir, path: aegis.input.Untrusted([]const u8), options: ResolveOptions) ResolveError!Resolved {
    const text = path.readForParse();
    if (paths.escapes(text)) |e| return refuse(options.refusal, e.why, text[e.start..e.end]);
    const end = paths.trimmedEnd(text);
    var count: usize = 0;
    var name: []const u8 = "";
    var each: paths.Components = .{ .path = text, .at = 0, .end = end };
    while (each.next()) |c| {
        name = c;
        count += 1;
    }
    assert.invariant(count != 0, "a path that does not escape names something");
    var parent: Parent = .{ .lent = .of(root) };
    errdefer parent.close(io);
    var components: paths.Components = .{ .path = text, .at = 0, .end = end };
    var created: u32 = 0;
    for (0..count - 1) |_| {
        const component = components.next() orelse unreachable; // count is how many there are
        const child = sys.openDirNoFollow(io, parent.dir().handle, component) catch |err| switch (err) {
            error.IsLink => return refuse(options.refusal, .link, component),
            error.FileNotFound => missing: {
                const sync = options.create orelse return error.FileNotFound;
                if (sys.makeDir(io, parent.dir().handle, component, .shared)) {
                    created += 1;
                } else |e| switch (e) {
                    error.PathAlreadyExists => {},
                    else => |x| return x,
                }
                if (@backingInt(sync.level) >= @backingInt(Level.data)) {
                    // Whoever created it, its entry is synced before
                    // anything goes under it, as `makePath` does.
                    _ = syncOne(io, sync.blocking, parent.dir(), platform.default_busy_deadline) catch |e| {
                        if (created == 0) return e;
                        return notDurable(options.diagnostics, e);
                    };
                }
                break :missing sys.openDirNoFollow(io, parent.dir().handle, component) catch |e| switch (e) {
                    error.IsLink => return refuse(options.refusal, .link, component),
                    else => |x| return x,
                };
            },
            error.SymLinkLoop => return refuse(options.refusal, .link, component),
            else => |e| return e,
        };
        parent.close(io);
        parent = .{ .owned = .init(.{ .handle = child }) };
    }
    return .{ .parent = parent.move(), .name = name };
}

fn refuse(refusal: ?*Refusal, why: paths.Escape, component: []const u8) error{Escapes} {
    if (refusal) |r| r.* = .{ .why = why, .component = component };
    return error.Escapes;
}

// ---------------------------------------------------------------------
// Symbolic links
// ---------------------------------------------------------------------

pub const SymLinkOptions = struct {
    sync: SyncOptions = .{},
    /// The temp link's prefix, as `Temp.random`: at most 32 bytes, no
    /// separator.
    temp_prefix: []const u8 = ".",
    /// Filled in when the call returns `error.PublishedNotDurable`
    /// (`cause`), or failed after making its temp link and could not remove
    /// it (`left`).
    diagnostics: ?*Diagnostics = null,
    /// What the link points at, which Windows records in it: a directory
    /// link is entered, a file link opened. `detect` asks the target, from
    /// the link's directory, as libarchive does: a directory there makes a
    /// directory link, and anything else, a missing target too, a file
    /// link. POSIX links have no kind, and this is not read there.
    target_kind: enum { detect, file, directory } = .detect,
};

pub const SetTimesError = sys.SetTimesError;

/// Sets the times of what `sub_path` names relative to `dir`, a file or a directory, and of a
/// link itself, never what it names. On every platform, where `std.Io.Dir.setTimestamps` panics
/// on Windows. A time the system cannot be given is the nearest it can (on Windows the years 1601
/// to 30828), and a file system may keep less. Not synced: a batch or `syncDir` makes it durable.
pub fn setTimes(io: Io, dir: Io.Dir, sub_path: []const u8, options: Io.File.SetTimestampsOptions) SetTimesError!void {
    return sys.setTimes(io, dir.handle, sub_path, options);
}

pub const SymLinkError = sys.SymLinkError || Io.Dir.RenameError || sys.OpenDirError || platform.DirSyncError || error{
    /// The link is in place; the directory sync after the rename failed or
    /// was canceled.
    PublishedNotDurable,
};

/// `SymLinkError`, and a filesystem that cannot keep the level.
pub const SymLinkOrRefuseError = SymLinkError || error{
    /// The filesystem refused the directory sync that orders the new link
    /// before its name, so the level cannot be kept. Nothing was renamed.
    LevelUnavailable,
};

/// Points `sub_path`, relative to `dir`, at `target`, replacing whatever
/// is there in one step: a temp link next to it, renamed over it. Readers
/// see the old name or the new link, never neither. At `ordered` the temp
/// link is made durable before the rename, so a crash cannot leave the name
/// pointing at a link that never reached the disk; at `data` the directory
/// is synced again after the rename. The usual "current -> release-N"
/// swap. A filesystem that refuses the directory sync leaves the link
/// `.written` at best. On Windows the link needs the right to create
/// symbolic links (`error.PermissionDenied` without it), and is a file or
/// directory link as `options.target_kind` says.
pub fn symLink(io: Io, dir: Io.Dir, target: []const u8, sub_path: []const u8, options: SymLinkOptions) SymLinkError!Reached {
    return linkAs(.report, io, dir, target, sub_path, options);
}

/// `symLink`, but a filesystem that refuses the directory sync ordering
/// the link before its name is `error.LevelUnavailable`, and nothing is
/// renamed.
pub fn symLinkOrRefuse(io: Io, dir: Io.Dir, target: []const u8, sub_path: []const u8, options: SymLinkOptions) SymLinkOrRefuseError!Reached {
    return linkAs(.refuse, io, dir, target, sub_path, options);
}

/// What `hardLink` fails with: a rename's failures, a name already there,
/// and a filesystem with no hard links, each by name.
pub const HardLinkError = sys.RenameError || error{
    /// `new` names something already; it is left as it is.
    PathAlreadyExists,
    /// The filesystem has no hard links (FAT, exFAT, some SMB shares), or
    /// refuses this one.
    HardLinksUnsupported,
};

/// Gives the file `old` names in `old_dir` a second name, `new` in
/// `new_dir`, never replacing one; a symbolic link at `old` is linked
/// itself, not followed. POSIX `linkat`; Windows `FileLinkInformation`
/// (NTFS and ReFS keep hard links). Nothing is synced: the new name is as
/// durable as its directory's next sync makes it.
pub fn hardLink(io: Io, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8) HardLinkError!void {
    sys.link(io, old_dir.handle, old, new_dir.handle, new) catch |err| return switch (err) {
        error.AlreadyExists => error.PathAlreadyExists,
        error.Refused => error.HardLinksUnsupported,
        else => |e| e,
    };
}

fn LinkError(comptime fallback: Fallback) type {
    return if (fallback == .refuse) SymLinkOrRefuseError else SymLinkError;
}

fn linkAs(comptime fallback: Fallback, io: Io, dir: Io.Dir, target: []const u8, sub_path: []const u8, options: SymLinkOptions) LinkError(fallback)!Reached {
    const base_start = paths.baseStart(sub_path);
    const base = sub_path[base_start..];
    if (!paths.isName(base)) return error.BadPathName;
    if (options.temp_prefix.len > Staged.max_prefix or paths.baseStart(options.temp_prefix) != 0) return error.BadPathName;
    var parent = try Parent.open(io, dir, sub_path);
    defer parent.close(io);
    const kind = try linkKind(io, parent.dir(), target, options);
    var draws: u32 = 0;
    const drawn = while (true) {
        const candidate = Staged.drawName(io, options.temp_prefix);
        sys.symLink(io, target, parent.dir().handle, candidate.constItems(), kind) catch |err| switch (err) {
            error.PathAlreadyExists => {
                draws += 1;
                if (draws < 4) continue;
                return err;
            },
            else => |e| {
                // On Windows std makes the name a file or a directory, then
                // that a link: one refused in between is still there.
                if (is_windows) sys.unlinkUnmadeLinkWindows(io, parent.dir().handle, candidate.constItems()) catch |left| noteLeft(options.diagnostics, left);
                return e;
            },
        };
        break candidate;
    };
    const temp = drawn.constItems();
    const level = options.sync.level;
    var reached: Reached = .none;
    if (level != .none) {
        // The link before its name: once renamed, a crash must not find the
        // name over a link that never reached the disk. A filesystem that
        // refuses the sync leaves no such order, so it is refused, or
        // reported, before the rename.
        reached = linkSync(fallback, io, options.sync.blocking, parent.dir()) catch |err| {
            sys.unlinkLeftover(io, parent.dir().handle, temp) catch |left| noteLeft(options.diagnostics, left);
            return err;
        };
    }
    renameUnsynced(io, parent.dir(), temp, parent.dir(), base, platform.default_busy_deadline) catch |err| {
        sys.unlinkLeftover(io, parent.dir().handle, temp) catch |left| noteLeft(options.diagnostics, left);
        return err;
    };
    if (@backingInt(level) < @backingInt(Level.data)) return reached;
    const second = syncOne(io, options.sync.blocking, parent.dir(), platform.default_busy_deadline) catch |err| return notDurable(options.diagnostics, err);
    return if (reached.atLeast(.ordered)) second else reached;
}

/// The kind of link `target` makes in `dir`, as `options.target_kind` says.
fn linkKind(io: Io, dir: Io.Dir, target: []const u8, options: SymLinkOptions) Io.Cancelable!sys.LinkKind {
    if (!is_windows) return .file;
    return switch (options.target_kind) {
        .file => .file,
        .directory => .directory,
        .detect => {
            const stat = dir.statFile(io, target, .{}) catch |err| return switch (err) {
                error.Canceled => error.Canceled,
                // Missing, unreadable or not a path: a file link, as a
                // dangling link is everywhere.
                else => .file,
            };
            return if (stat.kind == .directory) .directory else .file;
        },
    };
}

/// The sync that makes a new link durable before its rename: `.ordered`
/// when it did, what it reached when the filesystem refused it.
fn linkSync(comptime fallback: Fallback, io: Io, blocking: ?*Blocking, dir: Io.Dir) LinkError(fallback)!Reached {
    const outcome = try platform.dirSync(io, blocking, dir.handle, platform.default_busy_deadline, null);
    if (outcome.refused) {
        if (fallback == .refuse) return error.LevelUnavailable;
        return Reached.min(outcome.reached, .written);
    }
    return .ordered;
}

// ---------------------------------------------------------------------
// Leftover temps
// ---------------------------------------------------------------------

pub const PruneOptions = struct {
    /// Only temps nothing was done to for at least this long go, so the
    /// temps another process is making now stay. Counted from the later of
    /// the time a temp was last modified and the time its inode last
    /// changed: a clone, or a temp its writer gave the times of another
    /// file, reads as modified long ago while it is minutes old.
    older_than: Io.Duration = aegis.units.Duration(.second, i64).fromRaw(3600).convert(.nanosecond, i96, .exact).toIoDuration(),
};

/// A file's time and the span since it, on the real clock in nanoseconds.
const Real = aegis.units.Instant(.real, .nanosecond, i96);
const Span = aegis.units.Duration(.nanosecond, i96);

pub const PruneError = Io.Dir.Iterator.Error || sys.StatPathError || sys.UnlinkError;

/// Removes the random temps a crash or a kill left in `dir`: the names
/// `prefix` and 26 base32 characters, as `Temp.random` draws them, and
/// nothing else, untouched for at least `older_than`. Returns how many
/// went. `dir` may be opened any way: the listing is read through a handle
/// of its own on the same directory. One that cannot be asked or removed
/// (another user's, in a sticky directory) stays, and the rest go all the
/// same: the first such error is returned at the end, a cancel at once.
/// The removals are not synced: a temp that comes back after a crash goes
/// on the next prune.
pub fn pruneTemps(io: Io, dir: Io.Dir, prefix: []const u8, options: PruneOptions) PruneError!u32 {
    if (prefix.len > Staged.max_prefix or paths.baseStart(prefix) != 0) return error.BadPathName;
    const now = Real.fromTimestamp(Io.Timestamp.now(io, .real), .exact);
    const older_than = Span.fromIoDuration(options.older_than, .exact);
    var removed: u32 = 0;
    var first: ?PruneError = null;
    // A directory opened without iteration cannot be listed through its own handle on Linux
    // (`O_PATH`: the read fails EBADF) or Windows (no list right: access denied), while macOS
    // lists it: a caller would meet that only on the systems it did not develop on.
    const listing: Io.Dir = .{ .handle = try sys.openDir(io, dir.handle, ".") };
    defer sys.release(io, listing.handle);
    var it = listing.iterate();
    while (try it.next(io)) |entry| {
        switch (entry.kind) {
            // A file system that keeps no types in its directories lists
            // every entry as unknown: the stat below says what each is.
            .file, .sym_link, .unknown => {},
            else => continue,
        }
        if (!Staged.isRandomName(entry.name, prefix)) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            // Committed or pruned by someone else since the listing.
            error.FileNotFound => continue,
            error.Canceled => |e| return e,
            else => |e| {
                if (first == null) first = e;
                continue;
            },
        };
        if (stat.kind != .file and stat.kind != .sym_link) continue;
        // Any writer may set the modification time; the change time is the
        // system's own. Zero on a file system that keeps none.
        const touched = if (stat.mtime.compare(.gt, stat.ctime)) stat.mtime else stat.ctime;
        if (Real.fromTimestamp(touched, .exact).saturatingDurationTo(now).compare(older_than) == .lt) continue;
        sys.unlink(io, dir.handle, entry.name) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.Canceled => |e| return e,
            else => |e| {
                if (first == null) first = e;
                continue;
            },
        };
        removed += 1;
    }
    if (first) |err| return err;
    return removed;
}

/// One directory's sync after a name changed in it: a refusal leaves the
/// change `.ordered`.
fn syncOne(io: Io, blocking: ?*Blocking, dir: Io.Dir, busy: Io.Duration) platform.DirSyncError!Reached {
    return reachedBy(try platform.dirSync(io, blocking, dir.handle, busy, null));
}

fn reachedBy(outcome: platform.DirOutcome) Reached {
    return if (outcome.refused) .ordered else outcome.reached;
}

fn sameDirectory(io: Io, a: Io.Dir, b: Io.Dir) sys.StatIdError!bool {
    if (a.handle == b.handle) return true;
    if (!is_windows and (a.handle == sys.at_fdcwd or b.handle == sys.at_fdcwd)) return false;
    return sameId(try sys.statId(io, a.handle), try sys.statId(io, b.handle));
}
