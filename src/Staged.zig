//! The state behind a `Pending`: a temp file in its destination's
//! directory, and every step from its create to its publish. `Pending` is
//! the public face of it; `Batch` drives the same steps for many at once,
//! and `Lock` lets one go between its sync and its rename. airlock's root
//! does not export this type, so the steps those take one by one (a sync
//! recorded, a parent swapped, a rename alone) are not a caller's to take.
const Blocking = @import("Blocking.zig");
const std = @import("std");
const aegis = @import("aegis");
const assert = aegis.assert;
const builtin = @import("builtin");
const Io = std.Io;
const sys = @import("sys.zig");
const paths = @import("paths.zig");
const held = @import("held.zig");
const diagnostics_mod = @import("diagnostics.zig");
const platform = @import("platform.zig");
const level_mod = @import("level.zig");
const Level = level_mod.Level;
const Reached = level_mod.Reached;
const Fallback = level_mod.Fallback;
const SyncOptions = level_mod.SyncOptions;

const Staged = @This();

const native_os = builtin.target.os.tag;
const is_windows = native_os == .windows;
const is_darwin = native_os.isDarwin();

/// The temp file while it is open: its sync closes it on POSIX, and the
/// end of its part everywhere.
file: ?held.File,
/// The error behind `error.PublishedNotDurable` or a poisoned state.
cause: ?anyerror = null,
/// The directory the destination is in, held from create to the end: one
/// airlock opened, or `root`, lent. A batch lets an opened one go, and
/// lends its own at the rename.
parent: held.Parent,
/// The directory the caller named the destination relative to, lent: the caller closes it.
root: aegis.own.Unowned(Io.Dir),
/// The destination as the caller named it, borrowed.
dest: []const u8,
/// Where the base name starts in `dest`.
base_start: usize,
/// A random temp name, or the destination's name and a suffix, inline;
/// empty for an exact name.
temp: TempName = .init,
/// How long the prefix of a random temp name is; null for a name that was
/// not drawn (a suffixed one is in `temp` too).
drawn_prefix: ?usize = null,
/// An exact temp name, borrowed.
exact: []const u8,
/// `Temp.in_place`: the file is under its own name, and nothing renames it.
in_place: bool = false,
/// Where the temp is (see `State`).
state: State = .open,
/// What the temp's sync reached, for a retried commit too.
file_reached: Reached = .none,
/// What the temp is known again by, once `close` let go of its descriptor and
/// its directory: `reopen` and `findToRemove` ask its name for it.
closed: ?sys.Mark = null,
/// The owner and group the temp was given, for a clone that takes its place.
given: ?Given = null,
/// `CreateOptions.writeback_bytes`, for the writer.
writeback_bytes: u32 = 0,
/// The writer `writer` hands out, once it has: from then on the staged
/// file does not move, since the writer points into it.
writer_state: ?Writer = null,
/// `CreateOptions.diagnostics`, borrowed: where a name left behind is told.
diagnostics: ?*diagnostics_mod.Diagnostics = null,

pub const State = enum {
    /// Created, written to, not yet synced.
    open,
    /// Synced, not yet renamed: a commit that failed at the rename may be
    /// retried.
    synced,
    /// The name is visible.
    published,
    /// `keep_existing` found the name taken and left it alone.
    kept,
    /// A sync or a write failed: the contents are unknown, the temp is
    /// removed (a removal that failed is `Diagnostics.left`), and only
    /// `discard` is valid.
    poisoned,
    /// Nothing is left: discarded, or a create that found the name taken.
    discarded,

    /// Whether a staged file may go from `from` to `to`. A pending never goes
    /// back, only a synced temp is renamed, and `discard` follows any state.
    fn moves(from: State, to: State) bool {
        return switch (to) {
            .open => false,
            .synced => from == .open,
            .published, .kept => from == .synced,
            .poisoned => from == .open or from == .synced,
            .discarded => true,
        };
    }
};

/// Moves the staged file to `to`. A move `State.moves` does not allow is a
/// bug in airlock, not in a caller, so it stops in every build.
fn moveTo(p: *Staged, to: State) void {
    assert.invariant(p.state.moves(to), "Staged: illegal state move");
    p.state = to;
}

/// The name of the temp file in the destination's directory.
pub const Temp = union(enum) {
    /// A prefix (at most 32 bytes, no separator) followed by 26 lowercase
    /// base32 characters (128 bits from `io.random`). Lowercase base32 is
    /// safe on case-insensitive filesystems. A leading `.` hides it.
    /// `pruneTemps` removes old ones a crash left behind.
    random: []const u8,
    /// This exact base name in the destination's directory, such as a git
    /// lock file ("main.lock" for "refs/heads/main"). Taken means
    /// `error.PathAlreadyExists`. Borrowed until commit or discard.
    exact: []const u8,
    /// The destination's base name followed by this suffix (no separator),
    /// such as ".lock" for git's lock of "refs/heads/main", "main.lock".
    /// Taken means `error.PathAlreadyExists`; a name longer than a name
    /// may be is `error.NameTooLong`.
    suffix: []const u8,
    /// No temp: the file is created under the destination's own name,
    /// exclusively (`O_EXCL`, so a link there is never followed, and a
    /// taken name is `error.PathAlreadyExists`), and the commit renames
    /// nothing. The name holds a partial file while it is written, and
    /// after a crash. For `level = .none` only, where the caller asked for
    /// no crash guarantee and pays no temp, no rename: a commit or batch
    /// at another level is a bug, and stops. `discard` removes the file.
    in_place,
};

pub const Mode = union(enum) {
    /// The destination's current permissions, or the platform default for
    /// a new file (umask applies) if it does not exist. A replace never
    /// widens who can read the file: the temp is created with them.
    inherit,
    /// The platform default for a new file; umask applies.
    default,
    /// The temp is created with these, and they are set on the open handle
    /// right after; umask does not apply.
    exact: Io.File.Permissions,
};

/// What a destination that is a symbolic link stands for.
pub const Links = union(enum) {
    /// The name: the link is replaced by the file. The permissions and the owner
    /// a create takes over are still those of the file the link led to.
    replace,
    /// What it leads to, through every link after it: that file is replaced, in
    /// its own directory, and the links stay. One that leads nowhere has its
    /// target made. The buffer holds the target's path, so it is as long as one
    /// may be (`std.Io.Dir.max_path_bytes` always is; a longer path is
    /// `error.NameTooLong`), and it is borrowed until the pending ends. More
    /// than forty links are `error.SymLinkLoop`. A temp's exact name is then one
    /// in the target's directory. For a file written in place, whose create never
    /// follows a link, nothing is followed.
    follow: []u8,
};

/// Whose a file that replaces another is. Where there is none to replace, and
/// for one written in place, it is the process's whatever is asked.
pub const Owner = enum {
    /// The process's own, with the group the system gives a new file.
    process,
    /// The owner and the group of the file it replaces, or the create is
    /// `error.OwnerNotKept` with nothing changed: only a privileged process
    /// may give a file to another user. On Windows, where the owner is part
    /// of the file's access list, that is always the answer.
    keep,
    /// As much of them as this process may give: both, else the group alone,
    /// else neither. Permissions taken from the replaced file (`Mode.inherit`)
    /// then lose what they would give to others than they gave it to: without
    /// its group, the group and everyone else have what both had, and without
    /// its owner or its group there are no set-id bits.
    keep_if_allowed,
};

/// The owner and group a temp was given; null for one that stayed.
const Given = struct { uid: ?u32, gid: ?u32 };

pub const CreateOptions = struct {
    temp: Temp = .{ .random = "." },
    mode: Mode = .inherit,
    /// Whose the file is. Like its permissions, the owner is metadata: a
    /// commit at `Level.full` makes it durable.
    owner: Owner = .process,
    /// Whether a link at the destination is replaced, or what it leads to.
    links: Links = .replace,
    /// Open the temp for reading as well.
    read: bool = false,
    /// 64-bit Linux only: start writeback (`sync_file_range`) every this
    /// many bytes written through `writer`, so the final sync has little
    /// left to do. 0 = off.
    writeback_bytes: u32 = 0,
    /// Filled in with `left` when the pending cannot remove a name it made:
    /// its temp, after a create, a sync or a write that failed, at a publish
    /// that found the name taken or at `discard`; the temp a no-replace
    /// publish by hard link leaves as a
    /// second name for the file it published; a clone made beside the temp.
    /// Borrowed until the pending ends.
    diagnostics: ?*diagnostics_mod.Diagnostics = null,
};

pub const CreateError = sys.OpenFileError || sys.SetModeError || sys.StatPathError || error{
    /// Windows: the exact name lingers while another process holds the
    /// file it named, deleted.
    Busy,
    /// `Owner.keep`, and this process may not give the file the owner and
    /// group of the one it replaces.
    OwnerNotKept,
};

/// How many random names a create draws before it believes the filesystem
/// is lying about `O_EXCL`.
pub const max_draws = 4;

/// Creates the temp for `dest_sub_path`, relative to `dir`, as
/// `Pending.create` documents.
pub fn create(io: Io, dir: Io.Dir, dest_sub_path: []const u8, options: CreateOptions) CreateError!Staged {
    const dest = switch (options.links) {
        .replace => dest_sub_path,
        .follow => |buffer| if (options.temp == .in_place) dest_sub_path else try followLinks(io, dir, dest_sub_path, buffer),
    };
    const base_start = paths.baseStart(dest);
    const base = dest[base_start..];
    if (!paths.isName(base)) return error.BadPathName;
    var p: Staged = .{
        .file = null,
        .parent = try .open(io, dir, dest),
        .root = .of(dir),
        .dest = dest,
        .base_start = base_start,
        .exact = &.{},
        .writeback_bytes = options.writeback_bytes,
        .diagnostics = options.diagnostics,
    };
    errdefer p.parent.close(io);
    // An exclusive create in place has no file to inherit from.
    const asks = options.temp != .in_place and (options.mode == .inherit or options.owner != .process);
    const replaced: ?sys.Full = if (asks) try p.destination(io) else null;
    // Known before the create, so the temp is open to no more than the file
    // it will be at any time.
    const mode: ?Io.File.Permissions = switch (options.mode) {
        .default => null,
        .exact => |perm| perm,
        .inherit => if (replaced) |stat| stat.permissions else null,
    };
    if (is_windows or options.owner == .process or replaced == null) {
        if (is_windows and options.owner == .keep and replaced != null) return error.OwnerNotKept;
        p.file = .init(.{ .handle = try p.createTemp(io, options, mode orelse .default_file), .flags = .{ .nonblocking = false } });
        errdefer p.removeTemp(io);
        // The create applied the umask; this does not.
        if (mode) |perm| try sys.setMode(io, p.tempFile().handle, perm);
    } else {
        // Its owner's alone until it has the group its permissions are for.
        const first: Io.File.Permissions = if (mode) |perm| .fromMode(perm.toMode() & 0o700) else .default_file;
        p.file = .init(.{ .handle = try p.createTemp(io, options, first), .flags = .{ .nonblocking = false } });
        errdefer p.removeTemp(io);
        const given = try p.giveOwner(io, options.owner, replaced.?);
        if (mode) |perm| try sys.setMode(io, p.tempFile().handle, if (options.mode == .inherit) granted(perm, given) else perm);
    }
    // Its owners bound to `p` as the create used them.
    return p.move();
}

/// How many links a destination is followed through, as Linux follows a path.
const max_links = 40;

/// The path, relative to `dir` as `dest` is, of what `dest` leads to: `dest`
/// itself where it is no link, else one written into `buffer`. Each link's
/// target takes the link's place in the path that led to it, so the system
/// reads a `..` in it as it would following the link (on Windows as
/// `behindRealPath` says).
fn followLinks(io: Io, dir: Io.Dir, dest: []const u8, buffer: []u8) CreateError![]const u8 {
    var path = dest;
    for (0..max_links + 1) |_| {
        const start = paths.baseStart(path);
        // `create` refuses it.
        if (!paths.isName(path[start..])) return path;
        if (start >= buffer.len) return error.NameTooLong;
        const target = sys.readLink(io, dir.handle, path, buffer[start..]) catch |err| switch (err) {
            // A file, or nothing: it is what there is to replace or make.
            // Another reparse point on Windows is the file it is.
            error.NotLink, error.FileNotFound, error.UnsupportedReparsePointType => return path,
            error.FileSystem => return error.InputOutput,
            else => |e| return e,
        };
        const root = paths.rootEnd(target);
        // On Windows `\x` is a name on the link's own volume, which `dir`'s
        // path does not say.
        if (is_windows and root == 1) return error.BadPathName;
        if (root != 0) {
            @memmove(buffer[0..target.len], target);
            path = buffer[0..target.len];
        } else {
            if (path.ptr != buffer.ptr) @memcpy(buffer[0..start], path[0..start]);
            path = if (is_windows and start != 0 and goesBack(target))
                try behindRealPath(io, dir, buffer, start, target.len)
            else
                buffer[0 .. start + target.len];
        }
    }
    return error.SymLinkLoop;
}

fn goesBack(target: []const u8) bool {
    var components: paths.Components = .{ .path = target, .at = 0, .end = target.len };
    while (components.next()) |name| if (std.mem.eql(u8, name, "..")) return true;
    return false;
}

/// Windows: the link's target, the `len` bytes past `start` in `buffer`, put
/// behind the real path of the directory the link is in, which the bytes before
/// `start` name. A `..` in a path is taken away with the name before it there, by
/// the text alone, and where that name is a link the directory above is another.
fn behindRealPath(io: Io, dir: Io.Dir, buffer: []u8, start: usize, len: usize) CreateError![]const u8 {
    const kept = buffer.len - len;
    @memmove(buffer[kept..], buffer[start..][0..len]);
    const holder: Io.Dir = .{ .handle = try sys.openDir(io, dir.handle, paths.parentPath(buffer[0..start], start)) };
    defer sys.release(io, holder.handle);
    var end = holder.realPath(io, buffer[0..kept]) catch |err| return switch (err) {
        // A volume with no letter and no folder it is mounted on has no path.
        error.OperationUnsupported, error.UnrecognizedVolume => error.NoDevice,
        error.FileSystem => error.InputOutput,
        else => |e| e,
    };
    if (end == 0 or !paths.isSeparator(buffer[end - 1])) {
        if (end == kept) return error.NameTooLong;
        buffer[end] = '\\';
        end += 1;
    }
    @memmove(buffer[end..][0..len], buffer[kept..]);
    return buffer[0 .. end + len];
}

/// Gives the open temp the owner and group of the file it replaces, or what
/// `owner` lets it do without.
fn giveOwner(p: *Staged, io: Io, owner: Owner, replaced: sys.Full) CreateError!Given {
    const handle = p.tempFile().handle;
    var given: Given = .{ .uid = replaced.uid, .gid = replaced.gid };
    sys.setOwner(io, handle, given.uid, given.gid) catch |err| switch (err) {
        error.Refused => {
            if (owner == .keep) return error.OwnerNotKept;
            given.uid = null;
            sys.setOwner(io, handle, null, given.gid) catch |again| switch (again) {
                error.Refused => given.gid = null,
                else => |e| return e,
            };
        },
        else => |e| return e,
    };
    p.given = given;
    return given;
}

/// `inherited`, cut to what it gave to the same user and group.
fn granted(inherited: Io.File.Permissions, given: Given) Io.File.Permissions {
    var bits = inherited.toMode();
    if (given.uid == null or given.gid == null) bits &= ~@as(@TypeOf(bits), 0o6000);
    if (given.gid == null) bits = withoutGroup(bits);
    return .fromMode(bits);
}

/// `bits` for a file whose group is another now: who was in the old one is among
/// the others, and some of the others are in the new one, so both have what both had.
fn withoutGroup(bits: std.posix.mode_t) std.posix.mode_t {
    const both = (bits >> 3) & bits & 0o007;
    return (bits & ~@as(std.posix.mode_t, 0o077)) | (both << 3) | both;
}

/// The staged file at its new address. Its owners bind where they are
/// first used, so one used and then returned by value (a create, a lock
/// that wrote its holder file) goes through here. Once a writer is handed
/// out it does not move at all: the writer points into it.
pub fn move(p: *Staged) Staged {
    assert.invariant(p.writer_state == null, "Staged.move: a writer points into it");
    return .{
        .file = if (p.file) |*f| f.move() else null,
        .cause = p.cause,
        .parent = p.parent.move(),
        .root = p.root,
        .dest = p.dest,
        .base_start = p.base_start,
        .temp = p.temp,
        .drawn_prefix = p.drawn_prefix,
        .exact = p.exact,
        .in_place = p.in_place,
        .state = p.state,
        .file_reached = p.file_reached,
        .closed = p.closed,
        .given = p.given,
        .writeback_bytes = p.writeback_bytes,
        .writer_state = null,
        .diagnostics = p.diagnostics,
    };
}

/// The temp, lent, while it is open.
pub fn tempFile(p: *Staged) Io.File {
    if (p.file) |*f| return f.borrow().*;
    assert.never("Staged: the temp is closed");
}

/// Closes the temp if it is open.
fn closeFile(p: *Staged, io: Io) void {
    if (p.file) |*f| f.deinit(io);
    p.file = null;
}

fn createTemp(p: *Staged, io: Io, options: CreateOptions, mode: Io.File.Permissions) CreateError!sys.Handle {
    switch (options.temp) {
        .in_place => {
            // The temp's name is the destination's: a discard removes it.
            p.exact = p.baseName();
            p.in_place = true;
            return sys.createTemp(io, p.parent.dir().handle, p.exact, mode, options.read);
        },
        .exact => |name| {
            if (name.len == 0 or paths.baseStart(name) != 0) return error.BadPathName;
            p.exact = name;
            return sys.createTemp(io, p.parent.dir().handle, name, mode, options.read);
        },
        .suffix => |suffix| {
            if (suffix.len == 0 or paths.baseStart(suffix) != 0) return error.BadPathName;
            const base = p.baseName();
            p.temp = .init;
            p.temp.appendSlice(base) catch return error.NameTooLong;
            p.temp.appendSlice(suffix) catch return error.NameTooLong;
            return sys.createTemp(io, p.parent.dir().handle, p.tempName(), mode, options.read);
        },
        .random => |prefix| {
            if (prefix.len > max_prefix or paths.baseStart(prefix) != 0) return error.BadPathName;
            p.drawn_prefix = prefix.len;
            var draws: u32 = 0;
            while (true) {
                const drawn = drawName(io, prefix);
                p.temp = .init;
                p.temp.appendSlice(drawn.constItems()) catch assert.never("a drawn name is at most 64 bytes, and max_temp_name is at least 64");
                return sys.createTemp(io, p.parent.dir().handle, p.tempName(), mode, options.read) catch |err| switch (err) {
                    error.PathAlreadyExists, error.Busy => {
                        draws += 1;
                        if (draws < max_draws) continue;
                        return err;
                    },
                    else => |e| return e,
                };
            }
        },
    }
}

/// The longest prefix a random temp name takes.
pub const max_prefix = 32;
/// The longest temp name held inline: a name as long as the platform
/// allows, for a suffixed one.
pub const max_temp_name = @max(64, std.Io.Dir.max_name_bytes);
/// How many base32 characters follow the prefix.
pub const random_len = 26;

/// A temp name held inline.
pub const TempName = @import("aegis").bounded.Array(u8, max_temp_name);
/// A random temp name: a prefix of at most `max_prefix` bytes and
/// `random_len` characters.
pub const DrawnName = @import("aegis").bounded.Array(u8, 64);

/// The prefix, then 26 lowercase base32 characters of 128 random bits.
pub fn drawName(io: Io, prefix: []const u8) DrawnName {
    var random: [16]u8 = undefined;
    io.random(&random);
    return nameOf(prefix, &random);
}

/// `drawName` with bits from outside the process, for a name in a directory
/// others write to, where one they foresee is one they can take first.
pub fn drawSecureName(io: Io, prefix: []const u8) Io.RandomSecureError!DrawnName {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    return nameOf(prefix, &random);
}

fn nameOf(prefix: []const u8, random: *const [16]u8) DrawnName {
    assert.invariant(prefix.len <= max_prefix, "drawName: the prefix is longer than max_prefix");
    var name: DrawnName = .init;
    name.appendSlice(prefix) catch assert.never("the contract above bounds the prefix, so the name is at most 58 bytes");
    name.appendSlice(&encodeBase32(random)) catch assert.never("the contract above bounds the prefix, so the name is at most 58 bytes");
    return name;
}

const base32 = "abcdefghijklmnopqrstuvwxyz234567";

fn encodeBase32(bytes: *const [16]u8) [random_len]u8 {
    var out: [random_len]u8 = @splat(0);
    var bits = std.mem.readInt(u128, bytes, .big);
    var i: usize = out.len;
    while (i > 0) {
        i -= 1;
        out[i] = base32[@as(u5, @truncate(bits))];
        bits >>= 5;
    }
    return out;
}

/// Whether `name` is `prefix` followed by exactly the characters
/// `drawName` writes: a name only a random temp can have.
pub fn isRandomName(name: []const u8, prefix: []const u8) bool {
    if (name.len != prefix.len + random_len or !std.mem.startsWith(u8, name, prefix)) return false;
    // The first character carries 3 of the 128 bits: 'a' to 'h'.
    const first = name[prefix.len];
    if (first < 'a' or first > 'h') return false;
    for (name[prefix.len + 1 ..]) |c| {
        if (std.mem.findScalar(u8, base32, c) == null) return false;
    }
    return true;
}

/// The stat of the file at the destination, or null if there is none.
fn destination(p: *Staged, io: Io) CreateError!?sys.Full {
    return sys.statPath(io, p.parent.dir().handle, p.baseName(), true) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| e,
    };
}

/// The temp's name in the destination's directory.
pub fn tempName(p: *const Staged) []const u8 {
    if (p.temp.len() == 0) return p.exact;
    return p.temp.constItems();
}

/// The destination's base name.
pub fn baseName(p: *const Staged) []const u8 {
    return p.dest[p.base_start..];
}

/// The destination's directory relative to the caller's `dir`, or null
/// for a destination directly in it.
pub fn parentSubPath(p: *const Staged) ?[]const u8 {
    if (p.base_start == 0) return null;
    return paths.parentPath(p.dest, p.base_start);
}

// ---------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------

/// The writer `writer` hands out. Its `interface` is an `Io.Writer`;
/// `commit` flushes it.
pub const Writer = struct {
    interface: Io.Writer,
    /// The staged file it writes to, which holds it.
    staged: *Staged,
    /// The `Io` the writes go through (a writer adapter keeps it).
    io: Io,
    /// `CreateOptions.writeback_bytes`.
    threshold: u32,
    /// Bytes written since the last writeback.
    since: u64 = 0,
    /// Bytes written in all.
    offset: u64 = 0,
    /// The error behind the last `error.WriteFailed`.
    err: ?anyerror = null,

    const vtable: Io.Writer.VTable = .{ .drain = drain };

    /// One vectored write of what is buffered and the slices in `data`; a
    /// pattern repeated `splat` times is copied into the buffer instead,
    /// so a long run costs a buffer's worth per write.
    fn drain(iw: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const w: *Writer = @alignCast(@fieldParentPtr("interface", iw)); // safe: this vtable is only installed on a Writer
        const pattern = data[data.len - 1];
        if (splat <= 1 or pattern.len == 0 or pattern.len > iw.buffer.len) {
            return iw.consume(try w.write(iw.buffered(), data, splat));
        }
        if (iw.end != 0 or data.len > 1) {
            // What comes before the pattern goes first.
            return iw.consume(try w.write(iw.buffered(), data[0 .. data.len - 1], 1));
        }
        const copies = @min(splat, iw.buffer.len / pattern.len);
        for (0..copies) |i| @memcpy(iw.buffer[i * pattern.len ..][0..pattern.len], pattern);
        iw.end = copies * pattern.len;
        return iw.end;
    }

    fn write(w: *Writer, header: []const u8, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const p = w.staged;
        const vector: []const []const u8 = if (data.len == 0) &.{""} else data;
        const n = p.tempFile().writeStreaming(w.io, header, vector, splat) catch |err| {
            // What reached the file is unknown: a failed write poisons the
            // commit as a failed sync does.
            w.err = err;
            p.cause = err;
            return error.WriteFailed;
        };
        w.offset += n;
        w.since += n;
        if (w.threshold == 0 or w.since < w.threshold) return n;
        sys.writeback(w.io, p.tempFile().handle, w.offset - w.since, w.since) catch |err| switch (err) {
            // The bytes are written: the task's next cancelation point tells
            // it, and the next write starts this writeback again.
            error.Canceled => {
                w.io.recancel();
                return n;
            },
            // A writeback error is a failed sync: the commit poisons.
            else => |e| {
                w.err = e;
                p.cause = e;
                return error.WriteFailed;
            },
        };
        w.since = 0;
        return n;
    }
};

/// A buffered writer onto the temp, as `Pending.writer` documents.
pub fn writer(p: *Staged, io: Io, buffer: []u8) *Io.Writer {
    assert.invariant(p.state == .open, "Pending.writer: the temp is no longer open for writing");
    if (p.writer_state) |*w| {
        // What the writer before it still holds goes first. A write that
        // fails is in `cause`, which `commit` returns; a cancel is told at
        // the task's next cancelation point as well.
        w.interface.flush() catch {
            if (w.err) |cause| if (cause == error.Canceled) w.io.recancel();
        };
        // A writer handed out again keeps its counts: the offset is the
        // file's.
        w.io = io;
        w.interface = .{ .vtable = &Writer.vtable, .buffer = buffer };
    } else p.writer_state = .{ .interface = .{ .vtable = &Writer.vtable, .buffer = buffer }, .staged = p, .io = io, .threshold = p.writeback_bytes };
    return &p.writer_state.?.interface;
}

// ---------------------------------------------------------------------
// Commit
// ---------------------------------------------------------------------

pub const Publish = enum {
    /// Replace the destination if it exists.
    replace,
    /// Fail with `error.PathAlreadyExists` if the destination exists.
    create_new,
    /// Leave an existing destination alone and report `kept`.
    keep_existing,
};

pub const CommitOptions = struct {
    level: Level = .data,
    publish: Publish = .replace,
    /// Windows: how long to retry a rename a scanner or indexer is
    /// blocking. 0 = once.
    busy_deadline: Io.Duration = platform.default_busy_deadline,
    /// As `SyncOptions.barrier`: Darwin orders the temp with a barrier and
    /// flushes the device once, at the directory.
    barrier: bool = true,
    /// Optional executor for raw syncs; null runs inline. Borrowed for this call.
    blocking: ?*Blocking = null,
};

/// `kept`: the name already existed and was left alone. `reached` is then
/// `.none`, because nothing airlock did made the existing file durable; a
/// `Batch` syncs it.
pub const Committed = struct { reached: Reached, kept: bool };

/// What putting a temp's contents on the disk can fail with: the write of
/// what its writer still holds, its sync, and its close.
pub const ContentsError = Io.File.Writer.Error || Io.File.SyncError;

pub const CommitError = platform.DirSyncError || Io.Dir.RenameError || sys.UnlinkError || Io.File.Writer.Error || error{
    /// `create_new`, and the name is taken. The temp is removed.
    PathAlreadyExists,
    /// The new name is visible; its directory sync failed or was
    /// canceled. The cause is in `cause`.
    PublishedNotDurable,
    /// An earlier sync or write failed; only `discard` is valid.
    Poisoned,
    /// `create_new` on a filesystem with no atomic no-replace rename and no
    /// hard links.
    OperationUnsupported,
};

/// `CommitError`, and a filesystem that cannot keep the level.
pub const CommitOrRefuseError = CommitError || error{
    /// The filesystem refused a call the level needs. Darwin and Windows
    /// know before the rename, and nothing is published; the pending stays
    /// as it was, to commit at a lower level or discard. Linux learns of a
    /// refused directory sync only after it: that is `PublishedNotDurable`
    /// with `cause` `LevelUnavailable`.
    LevelUnavailable,
};

/// What `commit` can fail with, as `fallback` decides.
fn CommitErrorOf(comptime fallback: Fallback) type {
    return if (fallback == .refuse) CommitOrRefuseError else CommitError;
}

/// Syncs the temp, publishes it and syncs its directory, as
/// `Pending.commit` and `Pending.commitOrRefuse` document.
pub fn commit(p: *Staged, comptime fallback: Fallback, io: Io, options: CommitOptions) CommitErrorOf(fallback)!Committed {
    assert.invariant(p.state != .published and p.state != .kept and p.state != .discarded, "Pending.commit: the pending already ended");
    assert.invariant(!p.in_place or options.level == .none, "Pending.commit: an in-place file commits at level .none only");
    switch (p.state) {
        .poisoned => return error.Poisoned,
        .published, .kept, .discarded => unreachable, // unreachable: the contract above stops a pending that ended
        .synced => {
            // The temp was synced once; on POSIX it is closed, so nothing
            // can make it stronger now: what it reached is what it has.
            if (fallback == .refuse and !fileMeets(p.file_reached, options)) return error.LevelUnavailable;
            return p.publishSynced(fallback, io, options);
        },
        .open => {},
    }
    try p.flushWriter(io);
    try p.syncTemp(fallback, io, options);
    return p.publishSynced(fallback, io, options);
}

/// Flushes a writer in use. Any failure, a write's or a writeback's, is a
/// failed sync, but a cancel: a canceled write wrote nothing, and the
/// writer still holds its bytes.
pub fn flushWriter(p: *Staged, io: Io) ContentsError!void {
    if (p.cause) |cause| return p.poison(io, cause);
    const w = if (p.writer_state) |*active| active else return;
    w.interface.flush() catch {
        const cause = w.err orelse error.InputOutput;
        if (cause == error.Canceled) {
            p.cause = null;
            return error.Canceled;
        }
        return p.poison(io, cause);
    };
}

/// The level the temp is synced at: Darwin orders it with a barrier and
/// leaves the device flush to the directory sync.
fn fileLevel(options: CommitOptions) Level {
    if (is_darwin and options.barrier and @backingInt(options.level) >= @backingInt(Level.ordered)) return .ordered;
    return options.level;
}

/// Whether what the temp's sync reached lets the commit keep its promise:
/// on Darwin a barrier proves the directory's full flush is available.
fn fileMeets(reached: Reached, options: CommitOptions) bool {
    if (reached.atLeast(options.level)) return true;
    return is_darwin and reached == .ordered and options.barrier;
}

fn syncTemp(p: *Staged, comptime fallback: Fallback, io: Io, options: CommitOptions) CommitErrorOf(fallback)!void {
    const reached = try p.syncContents(io, .{ .level = fileLevel(options), .barrier = options.barrier, .blocking = options.blocking });
    if (fallback == .refuse and !fileMeets(reached, options)) return error.LevelUnavailable;
    try p.markSynced(io, reached);
}

/// The sync of the open temp. One that fails poisons it.
fn syncContents(p: *Staged, io: Io, options: SyncOptions) ContentsError!Reached {
    return platform.syncChain(io, options.blocking, p.tempFile().handle, options.level, options.barrier, p.tempName()) catch |err| switch (err) {
        // EINTR and a cancel are not a failed sync: the kernel kept its state.
        error.Canceled => error.Canceled,
        else => |e| p.poison(io, e),
    };
}

/// Records what the temp's sync reached. POSIX closes the temp, checking
/// `close` once: an NFS deferred write fails there.
pub fn markSynced(p: *Staged, io: Io, reached: Reached) ContentsError!void {
    p.file_reached = reached;
    p.moveTo(.synced);
    if (!is_windows) {
        // Taken out of its owner, for a close whose failure counts: the
        // same handle, which the owner no longer releases.
        var file = p.tempFile();
        p.file.?.take(&file);
        p.file = null;
        sys.close(io, file.handle, p.tempName()) catch |err| return p.poison(io, err);
    }
}

/// Marks the temp poisoned, removes it, and returns `cause`.
fn poison(p: *Staged, io: Io, cause: anyerror) ContentsError {
    p.markFailed(io, cause);
    return @errorCast(cause);
}

/// A failed sync or write: the temp is removed and only `discard` is valid.
pub fn markFailed(p: *Staged, io: Io, cause: anyerror) void {
    p.cause = cause;
    p.removeTemp(io);
    p.releaseParent(io);
    p.moveTo(.poisoned);
}

/// Closes the temp if it is open and removes its name. On Windows by
/// handle, so the name goes even while a scanner holds the file.
fn removeTemp(p: *Staged, io: Io) void {
    // The temp goes whatever the task is told: a cancel that landed in its
    // removal would leave it behind, a lock file a stale lock. A cancel
    // waits for the task's next cancelation point.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const place = p.beside(&buffer, p.tempName());
    if (is_windows and p.file != null) {
        // By handle: the name is what a hook sees, and a route deletes by.
        const named = place orelse Place{ .dir = p.root, .path = p.tempName() };
        sys.dispose(io, p.tempFile().handle, named.dir.get().handle, named.path) catch |err| p.leave(sys.leftover(err));
        p.closeFile(io);
        return;
    }
    p.closeFile(io);
    const named = place orelse return p.leave(error.NameTooLong);
    sys.unlink(io, named.dir.get().handle, named.path) catch |err| p.leave(sys.leftover(err));
}

/// A name and the directory it is relative to.
pub const Place = struct { dir: aegis.own.Unowned(Io.Dir), path: []const u8 };

/// Where `name`, in the destination's directory, is reached from: that
/// directory while it is held, else the one the caller named the destination
/// relative to, with the path to it written into `buffer`; null where the
/// two together are longer than a path may be.
pub fn beside(p: *Staged, buffer: *[Io.Dir.max_path_bytes]u8, name: []const u8) ?Place {
    if (p.parent.get()) |dir| return .{ .dir = .of(dir), .path = name };
    const path = std.mem.print(buffer, "{s}{s}", .{ p.dest[0..p.base_start], name }) catch return null;
    return .{ .dir = p.root, .path = path };
}

/// Tells the caller's diagnostics, where it gave them, that a name the
/// pending made is still there, and why.
pub fn leave(p: *const Staged, err: diagnostics_mod.LeftError) void {
    diagnostics_mod.noteLeft(p.diagnostics, err);
}

/// Whether `cloneFrom` can make this temp a clone: never one written in
/// place, and on Darwin, whose clone makes its own file under a new name,
/// only a random temp.
pub fn canClone(p: *const Staged) bool {
    return !p.in_place and (!is_darwin or p.drawn_prefix != null);
}

/// Makes the open temp, still empty, a copy-on-write clone of `src` where
/// the filesystem can, keeping the temp's permissions. Linux and Windows clone
/// into the temp's own handle. Darwin clones under a new random name beside
/// it (`fclonefileat` makes its own file, with the source's permissions),
/// renames the clone over the empty temp, which keeps its name, and gives
/// it the temp's owner and permissions. A source that others than its owner
/// may read or write where they may not the temp is refused there, since the
/// clone has its permissions until then. A refusal changes nothing; a failure
/// leaves the temp a temp, for `discard` to remove.
pub fn cloneFrom(p: *Staged, io: Io, src: sys.Handle) (sys.CloneError || sys.RenameError || sys.SetModeError || Io.File.StatError)!sys.Cloned {
    assert.invariant(p.state == .open and p.writer_state == null and p.canClone(), "Staged.cloneFrom: the temp is open, unwritten and can be a clone");
    if (!is_darwin) return sys.cloneInto(io, p.tempFile().handle, src);
    const mode = (try p.tempFile().stat(io)).permissions;
    const from: Io.File = .{ .handle = src, .flags = .{ .nonblocking = false } };
    const others = 0o066; // the group's and everyone's read and write bits
    const source_mode = (try from.stat(io)).permissions;
    // The clone has the process's group until it is given the temp's.
    const open_to = if (p.given == null) mode.toMode() else withoutGroup(mode.toMode());
    if (source_mode.toMode() & others & ~open_to != 0) return .refused;
    const prefix = p.tempName()[0 .. p.drawn_prefix orelse assert.never("canClone: a clone on Darwin is of a random temp")];
    var draws: u32 = 0;
    const drawn = while (true) {
        const candidate = drawName(io, prefix);
        const cloned = sys.cloneAt(io, src, p.parent.dir().handle, candidate.constItems()) catch |err| switch (err) {
            error.PathAlreadyExists => {
                draws += 1;
                if (draws < max_draws) continue;
                return err;
            },
            else => |e| return e,
        };
        switch (cloned) {
            .refused => return .refused,
            .cloned => break candidate,
        }
    };
    const name = drawn.constItems();
    sys.rename(io, p.parent.dir().handle, name, p.parent.dir().handle, p.tempName()) catch |err| {
        sys.unlinkLeftover(io, p.parent.dir().handle, name) catch |left| p.leave(left);
        return err;
    };
    // The temp's name is the clone's from here; its old handle, the empty
    // file's, goes once the clone's is open.
    const clone = try p.openClone(io, source_mode);
    p.dressClone(io, clone, mode) catch |err| {
        sys.release(io, clone);
        return err;
    };
    p.closeFile(io);
    p.file = .init(.{ .handle = clone, .flags = .{ .nonblocking = false } });
    return .cloned;
}

/// The clone under the temp's name, to be written like any temp. It has its
/// source's permissions still, and one its owner may not write is let be
/// written first.
fn openClone(p: *Staged, io: Io, source_mode: Io.File.Permissions) (sys.OpenFileError || sys.SetModeError)!sys.Handle {
    const owner_write = 0o200;
    const dir = p.parent.dir().handle;
    if (source_mode.toMode() & owner_write == 0) {
        const reading = try sys.openFile(io, dir, p.tempName(), .sync);
        defer sys.release(io, reading);
        try sys.setMode(io, reading, .fromMode(source_mode.toMode() | owner_write));
    }
    return sys.openFile(io, dir, p.tempName(), .write);
}

/// Gives the clone the owner and permissions of the temp it takes the place of.
fn dressClone(p: *Staged, io: Io, clone: sys.Handle, mode: Io.File.Permissions) sys.SetModeError!void {
    if (p.given) |given| if (given.uid != null or given.gid != null) {
        sys.setOwner(io, clone, given.uid, given.gid) catch |err| return switch (err) {
            // The temp was given them a moment ago.
            error.Refused => error.PermissionDenied,
            else => |e| e,
        };
    };
    return sys.setMode(io, clone, mode);
}

fn releaseParent(p: *Staged, io: Io) void {
    p.parent.close(io);
}

/// Steps 4 to 8 of a commit, from a synced temp.
fn publishSynced(p: *Staged, comptime fallback: Fallback, io: Io, options: CommitOptions) CommitErrorOf(fallback)!Committed {
    var flush: ?sys.Handle = null;
    defer if (flush) |h| sys.release(io, h);
    if (is_windows and @backingInt(options.level) >= @backingInt(Level.data)) {
        flush = try platform.openDirFlush(io, p.parent.dir().handle, "", options.busy_deadline, .wait);
        if (flush == null and fallback == .refuse) return error.LevelUnavailable;
    }
    try io.checkCancel();
    switch (try p.rename(io, options)) {
        .renamed => {},
        .taken => return p.taken(io, options.publish),
    }
    p.moveTo(.published);
    const reached = p.syncParent(fallback, io, options, flush) catch |err| {
        p.cause = err;
        p.finish(io);
        return error.PublishedNotDurable;
    };
    p.finish(io);
    return .{ .reached = reached, .kept = false };
}

/// After the rename: the directory sync, on Windows through the handle
/// `flush` opened before it, and what the commit reached.
fn syncParent(p: *Staged, comptime fallback: Fallback, io: Io, options: CommitOptions, flush: ?sys.Handle) anyerror!Reached {
    const cut: Reached = Reached.min(p.file_reached, .ordered);
    if (@backingInt(options.level) < @backingInt(Level.data)) return cut;
    try io.checkCancel();
    const outcome: platform.DirOutcome = if (is_windows)
        try platform.flushDir(io, options.blocking, flush, p.baseName())
    else
        try platform.dirSync(io, options.blocking, p.parent.dir().handle, options.busy_deadline, p.baseName());
    if (outcome.refused) {
        if (fallback == .refuse) return error.LevelUnavailable;
        // The data was ordered before the name; the name may be lost.
        return cut;
    }
    return combine(p.file_reached, outcome.reached);
}

/// What a file sync followed by a successful directory sync reached. On
/// Darwin the directory's `F_FULLFSYNC` persists everything handed to the
/// device before it, so it upgrades a file a barrier ordered before its new
/// name. One only handed over stays `written`: a power cut between the rename
/// and that flush could have shown the new name over contents not yet there.
fn combine(file: Reached, dir: Reached) Reached {
    if (is_darwin and dir == .full and file.atLeast(.ordered)) return .full;
    return Reached.min(file, dir);
}

const Renamed = enum { renamed, taken };

/// Step 6: the rename, as `options.publish` asks.
fn rename(p: *Staged, io: Io, options: CommitOptions) CommitError!Renamed {
    // Already under its name, created exclusively.
    if (p.in_place) return .renamed;
    if (is_windows) return p.renameWindows(io, options);
    const parent = p.parent.dir().handle;
    if (options.publish == .replace) {
        try sys.rename(io, parent, p.tempName(), parent, p.baseName());
        return .renamed;
    }
    sys.renameNoReplace(io, parent, p.tempName(), parent, p.baseName()) catch |err| switch (err) {
        error.AlreadyExists => return .taken,
        error.Refused => return p.linkFallback(io, options.publish),
        else => |e| return e,
    };
    return .renamed;
}

/// A no-replace publish where the filesystem has no such rename: a hard
/// link, then the temp's name removed. A crash between them leaves the temp
/// as a second name for the same file, which `pruneTemps` removes. Without
/// hard links, `keep_existing` checks then renames (safe, since equal names
/// hold equal contents) and `create_new` cannot be done.
fn linkFallback(p: *Staged, io: Io, publish: Publish) CommitError!Renamed {
    const parent = p.parent.dir().handle;
    sys.link(io, parent, p.tempName(), parent, p.baseName()) catch |err| switch (err) {
        error.AlreadyExists => return .taken,
        error.Refused => {
            if (publish == .create_new) return error.OperationUnsupported;
            const present = sys.exists(io, parent, p.baseName()) catch |stat_err| switch (stat_err) {
                error.FileLocksUnsupported, error.Streaming => return error.Unexpected,
                else => |e| return e,
            };
            if (present) return .taken;
            try sys.rename(io, parent, p.tempName(), parent, p.baseName());
            return .renamed;
        },
        else => |e| return e,
    };
    // The new name holds the file, published: a temp name this cannot
    // remove is a second name for it, told to the caller and, when random,
    // `pruneTemps`'s to remove.
    sys.unlinkLeftover(io, parent, p.tempName()) catch |err| p.leave(err);
    return .renamed;
}

fn renameWindows(p: *Staged, io: Io, options: CommitOptions) CommitError!Renamed {
    var backoff: platform.Backoff = .start(io, options.busy_deadline);
    while (true) {
        const outcome = try sys.renameByHandle(io, p.tempFile().handle, p.parent.dir().handle, p.tempName(), p.parent.dir().handle, p.baseName(), options.publish == .replace);
        switch (outcome) {
            .renamed => return .renamed,
            .collision => return .taken,
            .denied, .sharing => {
                if (try backoff.wait(io)) continue;
                return if (outcome == .denied) error.AccessDenied else error.FileBusy;
            },
        }
    }
}

/// The name was taken: remove the temp, then report as `publish` says. A
/// temp that cannot be removed is told to the diagnostics, as `discard`'s is.
fn taken(p: *Staged, io: Io, publish: Publish) CommitError!Committed {
    p.removeTemp(io);
    p.finish(io);
    if (publish == .create_new) {
        p.moveTo(.discarded);
        return error.PathAlreadyExists;
    }
    p.moveTo(.kept);
    return .{ .reached = .none, .kept = true };
}

/// Closes what is still open once the temp's part has ended: the temp
/// itself, and a parent airlock opened.
pub fn finish(p: *Staged, io: Io) void {
    p.closeFile(io);
    p.releaseParent(io);
}

/// Idempotent, as `Pending.discard` documents.
pub fn discard(p: *Staged, io: Io) void {
    switch (p.state) {
        .open, .synced => p.removeTemp(io),
        // A poisoned temp was removed when the sync failed.
        .poisoned, .published, .kept, .discarded => {},
    }
    p.finish(io);
    p.moveTo(.discarded);
}

// ---------------------------------------------------------------------
// A temp closed between its sync and its rename
// ---------------------------------------------------------------------

/// What `close` can fail with.
pub const CloseError = ContentsError || sys.StatIdError;

/// Syncs the open temp at `options.level`, then closes it and the directory
/// airlock opened for it, so that it holds no descriptor until `reopen` or
/// `findToRemove`. A failed write, sync or close poisons it; any other
/// failure, a cancel among them, leaves it open as it was.
pub fn close(p: *Staged, io: Io, options: SyncOptions) CloseError!Reached {
    assert.invariant(p.state == .open, "Staged.close: the temp is no longer open for writing");
    try p.flushWriter(io);
    // While the descriptor holds the file, its number is no other's.
    const mark = try sys.markOf(io, p.tempFile().handle);
    const reached = try p.syncContents(io, options);
    try p.markSynced(io, reached);
    p.closed = mark;
    p.letGo(io);
    return reached;
}

/// Closes what a closed temp's step opened, where the step left the temp in
/// its place: a commit that failed before the rename.
pub fn letGo(p: *Staged, io: Io) void {
    if (p.closed == null or p.state != .synced) return;
    p.closeFile(io);
    p.dropParent(io);
}

/// What finding a closed temp can fail with.
pub const FindError = sys.StatPathError || error{
    /// The file at the lock's name is not the one the lock made: it was
    /// removed, or another is there, which is left as it is. The lock has
    /// ended, with nothing published.
    LockLost,
};

/// What `reopen` can fail with.
pub const ReopenError = sys.OpenDirError || FindError;

/// Makes a closed temp ready for its commit: its directory open, and the
/// file there known to be the one `close` closed, or `error.LockLost`. Any
/// other failure leaves it closed as it was. Nothing for a temp that was
/// never closed.
pub fn reopen(p: *Staged, io: Io, busy: Io.Duration) ReopenError!void {
    const mark = p.closed orelse return;
    if (p.state != .synced) return;
    errdefer p.letGo(io);
    if (p.parent == .closed) p.parent = held.Parent.open(io, p.root.get(), p.dest) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => p.lose(io),
        else => |e| e,
    };
    return p.find(io, mark, .rename, busy);
}

/// Readies a closed temp for `discard`, which removes by name what this
/// found there: the file `close` closed. Another file there stays, and one
/// that could not be asked about is told to the diagnostics; either way the
/// temp has then ended. It opens no directory, so a process with no
/// descriptor to spare still removes its temps. Called with cancels blocked.
pub fn findToRemove(p: *Staged, io: Io) void {
    const mark = p.closed orelse return;
    if (p.state != .synced) return;
    p.find(io, mark, .delete, platform.default_busy_deadline) catch |err| switch (err) {
        error.LockLost => {},
        else => |e| {
            p.leave(sys.leftover(sys.removalFailure(e)));
            p.finish(io);
            p.moveTo(.discarded);
        },
    };
}

/// Asks the closed temp's name for the file `mark` is of. On Windows that
/// opens the file, and the handle asked is the one then renamed or removed;
/// elsewhere both go by name, and a file put there in between is not seen.
fn find(p: *Staged, io: Io, mark: sys.Mark, purpose: sys.OpenFor, busy: Io.Duration) FindError!void {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const place = p.beside(&buffer, p.tempName()) orelse return error.NameTooLong;
    const there = p.markThere(io, place, purpose, busy) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => p.lose(io),
        else => |e| e,
    };
    if (!there.eql(mark)) return p.lose(io);
}

fn markThere(p: *Staged, io: Io, place: Place, purpose: sys.OpenFor, busy: Io.Duration) sys.StatPathError!sys.Mark {
    if (!is_windows) return sys.markAt(io, place.dir.get().handle, place.path);
    p.file = .init(.{ .handle = try platform.openFileFor(io, place.dir.get().handle, place.path, purpose, busy), .flags = .{ .nonblocking = false } });
    errdefer p.closeFile(io);
    return sys.markOf(io, p.tempFile().handle);
}

/// Ends a closed temp whose name holds another file, or none.
fn lose(p: *Staged, io: Io) error{LockLost} {
    p.finish(io);
    p.moveTo(.discarded);
    return error.LockLost;
}

// ---------------------------------------------------------------------
// The steps a batch takes
// ---------------------------------------------------------------------

/// Closes a parent airlock opened, so a batch of many holds one handle
/// each. The batch opens each distinct parent once, when it renames.
pub fn dropParent(p: *Staged, io: Io) void {
    switch (p.parent) {
        .owned => p.parent.close(io),
        .lent, .closed => {},
    }
}

/// The batch's handle on the parent from here on, lent.
pub fn adoptParent(p: *Staged, parent: Io.Dir) void {
    assert.invariant(p.parent != .owned, "Staged.adoptParent: a parent airlock opened is still held");
    p.parent = .{ .lent = .of(parent) };
}

/// Renames a synced temp as `publish` says: true if renamed, false if
/// `keep_existing` found the name taken.
pub fn renameSynced(p: *Staged, io: Io, publish: Publish, busy: Io.Duration) CommitError!bool {
    const options: CommitOptions = .{ .publish = publish, .busy_deadline = busy };
    switch (try p.rename(io, options)) {
        .renamed => {
            p.moveTo(.published);
            return true;
        },
        .taken => {
            _ = p.taken(io, publish) catch |err| switch (err) {
                error.PathAlreadyExists => return error.PathAlreadyExists,
                else => |e| return e,
            };
            return false;
        },
    }
}

test "permissions kept without their group or owner give nobody more than they gave" {
    if (is_windows) return error.SkipZigTest;
    const Case = struct { had: std.posix.mode_t, uid: ?u32, gid: ?u32, gives: std.posix.mode_t };
    for ([_]Case{
        .{ .had = 0o6755, .uid = 1, .gid = 1, .gives = 0o6755 },
        .{ .had = 0o6775, .uid = null, .gid = 1, .gives = 0o775 },
        .{ .had = 0o660, .uid = null, .gid = null, .gives = 0o600 },
        .{ .had = 0o2664, .uid = null, .gid = null, .gives = 0o644 },
        // Who was in the group and could do less than everyone is one of everyone now.
        .{ .had = 0o646, .uid = null, .gid = null, .gives = 0o644 },
        .{ .had = 0o604, .uid = 1, .gid = null, .gives = 0o600 },
        .{ .had = 0o735, .uid = null, .gid = null, .gives = 0o711 },
    }) |c| {
        const got = granted(.fromMode(c.had), .{ .uid = c.uid, .gid = c.gid });
        try std.testing.expectEqual(c.gives, got.toMode());
    }
}

test "a staged file moves forward only: a synced temp publishes or is kept, and discard follows anything" {
    const tags = std.meta.tags(State);
    for (tags) |from| {
        try std.testing.expect(!from.moves(.open));
        try std.testing.expect(from.moves(.discarded));
    }
    try std.testing.expect(State.open.moves(.synced));
    try std.testing.expect(State.open.moves(.poisoned));
    try std.testing.expect(State.synced.moves(.poisoned));
    try std.testing.expect(State.synced.moves(.published));
    try std.testing.expect(State.synced.moves(.kept));
    // Nothing is published or kept without a sync, and nothing leaves an end.
    try std.testing.expect(!State.open.moves(.published));
    try std.testing.expect(!State.open.moves(.kept));
    try std.testing.expect(!State.synced.moves(.synced));
    for ([_]State{ .published, .kept, .poisoned, .discarded }) |from| {
        for ([_]State{ .synced, .published, .kept, .poisoned }) |to| try std.testing.expect(!from.moves(to));
    }
}

test "base32 names are 26 lowercase characters" {
    try std.testing.expectEqualStrings("h7777777777777777777777777", &encodeBase32(&@splat(0xff)));
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaa", &encodeBase32(&@splat(0)));
}

test "a random name is the prefix and 26 base32 characters, nothing else" {
    try std.testing.expect(isRandomName(".h7777777777777777777777777", "."));
    try std.testing.expect(isRandomName("tmp_obj_aaaaaaaaaaaaaaaaaaaaaaaaaa", "tmp_obj_"));
    // 'i' cannot lead: the first character carries three bits.
    try std.testing.expect(!isRandomName(".i7777777777777777777777777", "."));
    try std.testing.expect(!isRandomName(".h777777777777777777777777", "."));
    try std.testing.expect(!isRandomName(".h77777777777777777777777778", "."));
    try std.testing.expect(!isRandomName(".h777777777777777777777777A", "."));
    try std.testing.expect(!isRandomName("main.lock", "."));
}

test "a destination splits into its directory and its base" {
    try std.testing.expectEqual(@as(usize, 0), paths.baseStart("HEAD"));
    try std.testing.expectEqual(@as(usize, 11), paths.baseStart("refs/heads/main"));
    try std.testing.expectEqualStrings("refs/heads", paths.parentPath("refs/heads/main", 11));
    try std.testing.expectEqualStrings("/", paths.parentPath("/x", 1));
}
