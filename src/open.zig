//! A file that several processes open, and the first of them makes: a log they
//! append to, a lock file they wait on.
const std = @import("std");
const Io = std.Io;
const sys = @import("sys.zig");

/// How `openOrCreate` opens the file, and what it is made with.
pub const Options = struct {
    /// Open the file for reading as well as for writing.
    read: bool = false,
    /// The advisory lock taken with the open.
    lock: Io.File.Lock = .none,
    /// `error.WouldBlock` where another holds the lock, instead of a wait.
    lock_nonblocking: bool = false,
    /// What a file made here is given; umask applies. One that was there
    /// keeps its own.
    permissions: Io.File.Permissions = .default_file,
};

/// What `openOrCreate` can fail with.
pub const Error = Io.File.OpenError;

/// Opens the file `sub_path` in `dir` for writing, or makes it empty. What is in
/// it stays: nothing is truncated, and the call does not say which of the two it
/// did, since another process may have made it a moment ago.
///
/// `error.FileNotFound` says that a directory of the path is not there, never
/// that another process made the same name at that moment, which macOS answers
/// alike the first time.
///
/// A file made here is as durable as any new name: `syncDir` of its directory,
/// after `syncFile`, makes it so.
pub fn openOrCreate(io: Io, dir: Io.Dir, sub_path: []const u8, options: Options) Error!Io.File {
    try sys.stdTakes(sub_path);
    const flags: Io.Dir.CreateFileOptions = .{
        .read = options.read,
        .truncate = false,
        .lock = options.lock,
        .lock_nonblocking = options.lock_nonblocking,
        .permissions = options.permissions,
    };
    return sys.stdCreate(io, dir, sub_path, flags);
}
