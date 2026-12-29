//! A folder whose files are reached by paths from untrusted input: a server's
//! files, a program's plugins, an archive unpacked before. No path leads outside
//! it, by its text or by a link in the folder, and one that would is
//! `error.Escapes`.
//!
//! Every call walks its path as `resolve` does with `links` as `inside`, then
//! makes airlock's or std's own call on the last name in the directory it reached,
//! without following a link there. A link inside is followed by the calls that
//! open what it leads to (`openFile`, `createFile`, `openDir`, `makePath` and, when
//! asked, `stat` and `writeFile`); the others act on the link. What a link says is
//! not looked at when it is made: it is when it is followed.
//!
//! For a call that is not here, `resolve` gives the directory and the name to
//! make it with, and `openDir` a folder to make another root of.
//!
//! The folder is the caller's to keep open and to close. A directory moved out of
//! it while a call is in that directory is not noticed.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const aegis = @import("aegis");
const sys = @import("sys.zig");
const platform = @import("platform.zig");
const beneath = @import("beneath.zig");
const names = @import("names.zig");
const tree = @import("tree.zig");
const stat_mod = @import("stat.zig");
const Pending = @import("Pending.zig");
const level_mod = @import("level.zig");
const Reached = level_mod.Reached;

const Root = @This();

/// The folder, the caller's.
folder: aegis.own.Unowned(Io.Dir),

/// The folder `folder` as a root. It is not opened for it, and stays the caller's.
pub fn of(folder: Io.Dir) Root {
    return .{ .folder = .of(folder) };
}

/// A path relative to the folder, as it came in: `.init(text)`.
pub const Path = aegis.input.Untrusted([]const u8);

/// What a path can fail with, whatever is then done with it.
pub const ResolveError = beneath.ResolveError;

const native_os = builtin.target.os.tag;
const is_windows = native_os == .windows;
const is_bsd = native_os == .freebsd or native_os == .netbsd;
/// A directory's own name in itself.
const itself = if (is_windows) "" else ".";

fn walkOf(root: Root, options: beneath.ResolveOptions) beneath.Walk {
    var inside = options;
    inside.links = .inside;
    return .init(root.folder.get(), inside);
}

/// What `openFile` can fail with.
pub const OpenFileError = ResolveError || Io.File.OpenError || Io.File.StatError;

/// Opens the file `path` names, as std's `openFile` with the same options. With
/// `follow_symlinks` false a link there is `error.SymLinkLoop`.
pub fn openFile(root: Root, io: Io, path: Path, options: Io.Dir.OpenFileOptions) OpenFileError!Io.File {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), if (options.follow_symlinks) .followed else .name);
    if (name.len == 0) return error.IsDir;
    return openLast(io, walk.dir(), name, options);
}

/// The file `name` in `dir`, a link never followed: one that took its place
/// since the walk is `error.SymLinkLoop`.
fn openLast(io: Io, dir: Io.Dir, name: []const u8, options: Io.Dir.OpenFileOptions) OpenFileError!Io.File {
    try sys.stdTakes(name);
    if (is_windows) {
        const handle = try platform.openHere(io, dir.handle, name, .{
            .read = options.isRead(),
            .write = options.isWrite(),
            .allow_directory = options.allow_directory and !options.isWrite(),
        });
        return locked(io, .{ .handle = handle, .flags = .{ .nonblocking = false } }, options.lock, options.lock_nonblocking);
    }
    var flags = options;
    flags.follow_symlinks = false;
    return dir.openFile(io, name, flags) catch |err| switch (err) {
        // FreeBSD and NetBSD each have a code of their own for `O_NOFOLLOW`
        // meeting a link, and std names neither.
        error.Unexpected => if (!is_bsd) err else if (sys.statPath(io, dir.handle, name, false)) |full|
            (if (full.kind == .sym_link) error.SymLinkLoop else error.Unexpected)
        else |asked| switch (asked) {
            error.Canceled => error.Canceled,
            // Not known: the open failed either way.
            else => error.Unexpected,
        },
        else => |e| sys.stdNamed(e, name),
    };
}

/// `file`, opened a moment ago, once it holds the lock asked for; closed where it does not.
fn locked(io: Io, file: Io.File, lock: Io.File.Lock, nonblocking: bool) OpenFileError!Io.File {
    errdefer file.close(io);
    if (lock == .none) return file;
    if (!nonblocking) {
        try file.lock(io, lock);
    } else if (!try file.tryLock(io, lock)) return error.WouldBlock;
    return file;
}

/// The file `name` in `dir` made: `error.PathAlreadyExists` for whatever is
/// there, a link too.
fn makeLast(io: Io, dir: Io.Dir, name: []const u8, options: Io.Dir.CreateFileOptions) OpenFileError!Io.File {
    if (is_windows) {
        const handle = try platform.openHere(io, dir.handle, name, .{ .read = options.read, .write = true, .create = true });
        return locked(io, .{ .handle = handle, .flags = .{ .nonblocking = false } }, options.lock, options.lock_nonblocking);
    }
    var fresh = options;
    fresh.exclusive = true;
    return dir.createFile(io, name, fresh) catch |err| return sys.stdNamed(err, name);
}

/// What `createFile` can fail with.
pub const CreateFileError = OpenFileError || Io.File.SetLengthError;

/// How often `createFile` asks again for a name that comes and goes.
const max_turns = 8;

/// Opens the file `path` names for writing, or makes it, as std's `createFile`
/// with the same options; a link there is followed, and its target made where it
/// is not there, but with `exclusive` is `error.PathAlreadyExists`. A plain create
/// follows a link on every system, so the file is opened, or else created
/// exclusively. `writeFile` replaces a file in one step.
pub fn createFile(root: Root, io: Io, path: Path, options: Io.Dir.CreateFileOptions) CreateFileError!Io.File {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), if (options.exclusive) .name else .followed);
    if (name.len == 0) return error.IsDir;
    try sys.stdTakes(name);
    var turns: u32 = 0;
    while (true) : (turns += 1) {
        if (!options.exclusive) {
            if (openLast(io, walk.dir(), name, .{
                .mode = if (options.read) .read_write else .write_only,
                .allow_directory = false,
                .lock = options.lock,
                .lock_nonblocking = options.lock_nonblocking,
            })) |file| {
                errdefer file.close(io);
                // A device or a pipe has no length to take away.
                if (options.truncate and (try file.stat(io)).kind == .file) try file.setLength(io, 0);
                return file;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            }
        }
        return makeLast(io, walk.dir(), name, options) catch |err| switch (err) {
            // Another made it since it was asked for.
            error.PathAlreadyExists => if (!options.exclusive and turns + 1 < max_turns) continue else return err,
            else => |e| return e,
        };
    }
}

/// Opens the directory `path` names, a link to one followed. It can be listed,
/// synced and named from, and is the caller's to close. Its entries are plain
/// names: one that is a link leads where it leads, so `Root.of` it again for them.
pub fn openDir(root: Root, io: Io, path: Path) ResolveError!Io.Dir {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    _ = try walk.run(io, path.readForParse(), .directory);
    switch (walk.parent) {
        .owned => |*owned| {
            var dir: Io.Dir = undefined;
            owned.take(&dir);
            walk.parent = .closed;
            return dir;
        },
        // A link led back to the folder itself, which stays the caller's.
        .lent, .closed => return .{ .handle = try sys.openDir(io, root.folder.get().handle, itself) },
    }
}

/// Creates the missing directories of `path`, each synced into its parent, as
/// `airlock.makePath` does. Those on the way may be links to directories; what a
/// link leads to is never created.
pub fn makePath(root: Root, io: Io, path: Path, options: MakePathOptions) ResolveError!names.Made {
    var walk = root.walkOf(.{ .create = options.sync, .diagnostics = options.diagnostics });
    defer walk.close(io);
    _ = try walk.run(io, path.readForParse(), .directory);
    return walk.made;
}

/// The syncs of `makePath`.
pub const MakePathOptions = struct {
    sync: level_mod.SyncOptions = .{},
    /// Filled in when the call returns `error.PublishedNotDurable`.
    diagnostics: ?*names.Diagnostics = null,
};

/// What `stat` can fail with.
pub const StatError = ResolveError || stat_mod.Error;

/// The stat of what `path` names, a link followed only when asked.
pub fn stat(root: Root, io: Io, path: Path, options: stat_mod.Options) StatError!stat_mod.Stat {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), if (options.follow_symlinks) .followed else .name);
    return stat_mod.stat(io, walk.dir(), if (name.len == 0) itself else name, .{});
}

/// What `readLink` can fail with.
pub const ReadLinkError = ResolveError || Io.Dir.ReadLinkError;

/// What the link `path` names says it leads to, as it is written there, in
/// `buffer`; `error.NameTooLong` where it does not fit with a byte to spare.
/// It is untrusted input like the path. Asserts that `buffer` is not empty.
pub fn readLink(root: Root, io: Io, path: Path, buffer: []u8) ReadLinkError![]u8 {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), .name);
    return sys.readLink(io, walk.dir().handle, name, buffer);
}

/// What `writeFile` can fail with.
pub const WriteFileError = ResolveError || Pending.WriteFileError;

/// Replaces the file `path` names with `bytes` in one step, as
/// `airlock.writeFile` does. With `create.links` as `follow` a link there is
/// followed beneath the root, and the buffer given for it is not used. A link
/// that is replaced itself gives the file neither permissions nor an owner:
/// what it leads to may be outside.
pub fn writeFile(root: Root, io: Io, path: Path, bytes: []const u8, options: Pending.WriteFileOptions) WriteFileError!Pending.Committed {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), if (options.create.links == .follow) .followed else .name);
    if (name.len == 0) return error.IsDir;
    var inside = options;
    inside.create.links = .replace;
    if (options.create.links != .follow and try isLink(io, walk.dir(), name)) {
        if (inside.create.mode == .inherit) inside.create.mode = .default;
        inside.create.owner = .process;
    }
    return Pending.writeFile(io, walk.dir(), name, bytes, inside);
}

fn isLink(io: Io, dir: Io.Dir, name: []const u8) sys.StatPathError!bool {
    const there = sys.statPath(io, dir.handle, name, false) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return there.kind == .sym_link;
}

/// What `symLink` can fail with.
pub const SymLinkError = ResolveError || names.SymLinkError;

/// Points `path` at `target`, as `airlock.symLink` does. A target that leads
/// outside is written like any other: no call here follows it there, and another
/// program may.
pub fn symLink(root: Root, io: Io, target: []const u8, path: Path, options: names.SymLinkOptions) SymLinkError!Reached {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), .name);
    return names.symLink(io, walk.dir(), target, name, options);
}

/// What `hardLink` can fail with.
pub const HardLinkError = ResolveError || names.HardLinkError;

/// A second name `new` for the file `old`, as `airlock.hardLink` makes one.
pub fn hardLink(root: Root, io: Io, old: Path, new: Path) HardLinkError!void {
    var from = root.walkOf(.{});
    defer from.close(io);
    const old_name = try from.run(io, old.readForParse(), .name);
    var to = root.walkOf(.{});
    defer to.close(io);
    const new_name = try to.run(io, new.readForParse(), .name);
    return names.hardLink(io, from.dir(), old_name, to.dir(), new_name);
}

/// What `rename` can fail with.
pub const RenameError = ResolveError || names.RenameError;

/// Renames `old` to `new`, replacing what is there, and syncs the directories
/// involved, as `airlock.rename` does.
pub fn rename(root: Root, io: Io, old: Path, new: Path, options: names.RenameOptions) RenameError!Reached {
    var from = root.walkOf(.{});
    defer from.close(io);
    const old_name = try from.run(io, old.readForParse(), .name);
    var to = root.walkOf(.{});
    defer to.close(io);
    const new_name = try to.run(io, new.readForParse(), .name);
    return names.rename(io, from.dir(), old_name, to.dir(), new_name, options);
}

/// What `renamePreserve` can fail with.
pub const RenamePreserveError = ResolveError || names.RenamePreserveError;

/// `rename`, only where nothing is at `new`: something there is
/// `error.PathAlreadyExists`.
pub fn renamePreserve(root: Root, io: Io, old: Path, new: Path, options: names.RenameOptions) RenamePreserveError!Reached {
    var from = root.walkOf(.{});
    defer from.close(io);
    const old_name = try from.run(io, old.readForParse(), .name);
    var to = root.walkOf(.{});
    defer to.close(io);
    const new_name = try to.run(io, new.readForParse(), .name);
    return names.renamePreserve(io, from.dir(), old_name, to.dir(), new_name, options);
}

/// What `remove` can fail with.
pub const RemoveError = ResolveError || names.RemoveError;

/// Removes the file or the link `path` names, and syncs the directory that held
/// it, as `airlock.remove` does.
pub fn remove(root: Root, io: Io, path: Path, options: names.RenameOptions) RemoveError!Reached {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), .name);
    return names.remove(io, walk.dir(), name, options);
}

/// What `removeTree` can fail with.
pub const RemoveTreeError = ResolveError || tree.Error;

/// Removes what `path` names with all that is in it, a link in it as a link. The
/// first error is returned once all that can be removed is, and nothing is
/// synced: a power cut may bring some of it back.
pub fn removeTree(root: Root, io: Io, path: Path) RemoveTreeError!void {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), .name);
    return tree.remove(io, walk.dir(), name);
}

/// What `removeDir` can fail with.
pub const RemoveDirError = ResolveError || sys.RemoveDirError;

/// Removes the empty directory `path` names; one that is not empty is
/// `error.DirNotEmpty`. Nothing is synced.
pub fn removeDir(root: Root, io: Io, path: Path) RemoveDirError!void {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), .name);
    return sys.removeDir(io, walk.dir().handle, name);
}

/// What `setTimes` can fail with.
pub const SetTimesError = ResolveError || names.SetTimesError;

/// Sets the times of what `path` names, a link's own for a link, as
/// `airlock.setTimes` does.
pub fn setTimes(root: Root, io: Io, path: Path, options: Io.File.SetTimestampsOptions) SetTimesError!void {
    var walk = root.walkOf(.{});
    defer walk.close(io);
    const name = try walk.run(io, path.readForParse(), .name);
    return names.setTimes(io, walk.dir(), name, options);
}
