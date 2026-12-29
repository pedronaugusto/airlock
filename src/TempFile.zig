//! A temporary file: private to its user, under a name nobody can foresee or
//! under none, for bytes that are thrown away. One that will get a name is a
//! `Pending`, which is written beside that name.
//!
//! Nothing in it is synced. After a crash one may be left, whole or in part, under
//! a name `pruneTemps` removes by its prefix; an unnamed one, whose prefix is `.`,
//! only by a kill in the moment it has a name, or by a power cut that lost the
//! removal of the name and kept its making.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const aegis = @import("aegis");
const sys = @import("sys.zig");
const paths = @import("paths.zig");
const held = @import("held.zig");
const Staged = @import("Staged.zig");

const TempFile = @This();

const is_windows = builtin.target.os.tag == .windows;

/// Private: the file while it is open.
handle: ?held.File,
/// The directory it was made in, lent: the caller closes it.
parent: aegis.own.Unowned(Io.Dir),
/// Its name there.
drawn: Staged.DrawnName,

/// How `create` names the file.
pub const Options = struct {
    /// What its name starts with, before 26 random characters: at most 32
    /// bytes and no separator. A leading `.` hides it.
    prefix: []const u8 = ".",
};

/// What `create` can fail with.
pub const CreateError = sys.CreateTempError || Io.RandomSecureError;

/// What `remove` can fail with.
pub const RemoveError = sys.UnlinkError;

/// What `unnamed` can fail with.
pub const UnnamedError = CreateError || RemoveError;

/// Makes an empty file in `parent`, which is borrowed until it ends, and opens
/// it for reading and writing. Only its user may open it, from the call that
/// makes it: mode 0600, on Windows an access list of its own. Its name has 128
/// bits from `Io.randomSecure`; without entropy there is no file. End it with
/// `deinit`, `remove` or `keep`.
pub fn create(io: Io, parent: Io.Dir, options: Options) CreateError!TempFile {
    if (options.prefix.len > Staged.max_prefix or paths.baseStart(options.prefix) != 0) return error.BadPathName;
    var draws: u32 = 0;
    while (true) {
        const drawn = try Staged.drawSecureName(io, options.prefix);
        const handle = sys.createPrivate(io, parent.handle, drawn.constItems()) catch |err| switch (err) {
            error.PathAlreadyExists, error.Busy => {
                draws += 1;
                if (draws < Staged.max_draws) continue;
                return err;
            },
            else => |e| return e,
        };
        return .{ .handle = .init(fileOf(handle)), .parent = .of(parent), .drawn = drawn };
    }
}

/// A file with no name, made in `parent` and open for reading and writing: the
/// caller closes it, and its bytes are gone with it, as they are when the process
/// ends. Its name is removed before the call returns; on Windows it is marked for
/// deletion, cannot be opened, and goes with the handle.
pub fn unnamed(io: Io, parent: Io.Dir) UnnamedError!Io.File {
    var t = try create(io, parent, .{});
    t.removeName(io) catch |err| {
        t.deinit(io);
        return err;
    };
    var made: Io.File = undefined;
    if (t.handle) |*h| h.take(&made);
    return made;
}

fn fileOf(handle: sys.Handle) Io.File {
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

/// The file, lent until it ends.
pub fn file(t: *TempFile) Io.File {
    if (t.handle) |*h| return h.borrow().*;
    aegis.assert.never("TempFile.file: the file was removed or kept");
}

/// Its name in the directory it was made in.
pub fn name(t: *const TempFile) []const u8 {
    return t.drawn.constItems();
}

/// The file at its new address: what holds it binds where it is first used.
pub fn move(t: *TempFile) TempFile {
    return .{ .handle = if (t.handle) |*h| h.move() else null, .parent = t.parent, .drawn = t.drawn };
}

/// Closes the file and leaves it for the caller to use by its name. Idempotent,
/// and nothing after `remove`.
pub fn keep(t: *TempFile, io: Io) void {
    if (t.handle) |*h| h.deinit(io);
    t.handle = null;
}

/// Removes the file and closes it. Where that fails it is still there and open,
/// and `remove` may be called again. Nothing where it was removed or kept.
pub fn remove(t: *TempFile, io: Io) RemoveError!void {
    if (t.handle == null) return;
    try t.removeName(io);
    t.keep(io);
}

/// On Windows by handle, so the name goes even while a scanner holds the file.
fn removeName(t: *TempFile, io: Io) RemoveError!void {
    if (is_windows) return sys.dispose(io, t.file().handle, t.parent.get().handle, t.name());
    return sys.unlink(io, t.parent.get().handle, t.name());
}

/// `remove`, for a `defer`: idempotent, not ended by a cancel, and silent. A
/// file that cannot be removed stays; `remove` first says why.
pub fn deinit(t: *TempFile, io: Io) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // glint-ignore: Z026 -- a deinit has nobody to tell, and its doc sends who needs to know to `remove`
    t.remove(io) catch t.keep(io);
}
