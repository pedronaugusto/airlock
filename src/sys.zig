//! Every raw call airlock makes, and the test seam in front of each one.
//!
//! std's `File.sync` cannot carry what a durable write needs: it has no
//! data-only or barrier forms, and `Threaded` treats `EINVAL`, `EROFS` and
//! `EBADF` from `fsync` as programming errors. So every sync, rename,
//! unlink, close and identity call goes through this file, which maps each
//! code to an error and tells a refusal (the filesystem cannot be asked)
//! apart from a failure (the bytes did not get down).
//!
//! The seam (`seam.zig`) decides each call first when the `Io` carries a
//! test's hook; production pays one function-pointer compare per call. A
//! hook with a route has the calls it lets through made through the
//! route's `Io` and its `flush` instead of the system, one for one: the
//! platform's logic around each call is the same either way, so airlock
//! runs on a simulated file system as it runs on a real one.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const windows = std.os.windows;

const native_os = builtin.target.os.tag;
const is_windows = native_os == .windows;
const is_linux = native_os == .linux;
const is_darwin = native_os.isDarwin();

/// Whether descriptors are opened and closed with Linux's own calls. Where a C
/// library is linked they go through it instead, as std's do, so that what
/// keeps a record of each descriptor there sees every open and close:
/// ThreadSanitizer forgets a descriptor only at a close it sees, and one
/// closed past it and reused by another thread reads as a race.
const raw_descriptors = is_linux and !builtin.link_libc;

const Blocking = @import("Blocking.zig");

const seam = @import("seam");
const aegis = @import("aegis");
const aegis_id = aegis.id;

pub const Call = seam.Call;
const Code = seam.Code;
const Route = seam.Route;

/// What a try at a raw call is to be.
const Decision = union(enum) {
    /// Made on the system.
    system,
    /// Not made: it returns this failure code.
    code: Code,
    /// Made through the hook's route.
    route: *const Route,
};

/// What the hook, if `io` carries one, makes of a try at `call`.
fn decide(io: Io, call: Call, path: ?[]const u8) Io.Cancelable!Decision {
    const hook = seam.hookOf(io) orelse return .system;
    if (hook.call(hook.ctx, call, path)) |result| switch (result) {
        .code => |c| if (c != success) return .{ .code = c },
        .canceled => return error.Canceled,
        .value => {},
    };
    return if (hook.route) |*route| .{ .route = route } else .system;
}

/// What a try came to: the code the system or the hook returned, or the
/// route the call is to be made through instead.
const Attempt = union(enum) { code: Code, route: *const Route };

const success: Code = .SUCCESS;
/// The code of a call interrupted before it was made.
const interrupted: Code = if (is_windows) .CANCELLED else .INTR;

/// `Io.File` and `Io.Dir` of a raw handle, for a call made through a route:
/// lent, the handle staying its holder's.
fn fileOf(handle: Handle) Io.File {
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}
fn dirOf(handle: Handle) Io.Dir {
    return .{ .handle = handle };
}

/// Closes a raw handle its holder lets go of, through a route's `io`.
fn closeThrough(io: Io, handle: Handle) void {
    const file: Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    file.close(io);
}

/// `path` as a POSIX call takes it. A NUL would end it there, naming
/// something else, so one in it is `error.BadPathName`, as std's `Io` has it.
fn posixPath(path: []const u8) Io.Dir.PathNameError![posix.PATH_MAX - 1:0]u8 {
    if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    return posix.toPosixPath(path);
}

pub const Handle = if (is_windows) windows.HANDLE else posix.fd_t;

/// The filesystem cannot be asked for this call. Internal: callers turn it
/// into a fallback or `error.LevelUnavailable`.
pub const Refused = error{Refused};

/// A sync's failures, as std names them, plus a refusal.
pub const SyncError = Io.File.SyncError || Refused;

// ---------------------------------------------------------------------
// POSIX
// ---------------------------------------------------------------------

/// The errno of a raw call's return value.
fn errnoOf(rc: anytype) posix.E {
    return if (@TypeOf(rc) == usize) linux.errno(rc) else std.c.errno(rc);
}

/// Runs `f` until it is not interrupted, honouring a cancel between tries.
/// The hook decides each try first; a try it routes is the caller's to
/// make through the route.
fn retrying(io: Io, call: Call, path: ?[]const u8, comptime f: anytype, args: anytype) Io.Cancelable!Attempt {
    while (true) {
        try io.checkCancel();
        const code: Code = switch (try decide(io, call, path)) {
            .system => settled(call, f, args),
            .code => |c| c,
            .route => |route| return .{ .route = route },
        };
        if (code != interrupted) return .{ .code = code };
    }
}

/// The code `f(args)` returns: a raw call's errno or NTSTATUS, or a route's
/// code as it is.
fn codeOf(comptime f: anytype, args: anytype) Code {
    const rc = @call(.auto, f, args);
    if (@TypeOf(rc) == Code) return rc;
    return errnoOf(rc);
}

/// How often a call that makes a name is asked while macOS answers `EINVAL`.
/// It does so where the name's directory is being removed at that moment. The
/// next answer is that the directory is not there, unless another came in its
/// place and is being removed in turn: with threads that do nothing else, a
/// link by path met that ten times running in some 50,000.
const most_asked = 32;

/// `codeOf`, asked again as `most_asked` says. An `EINVAL` left after that is
/// about the call itself: a name the file system cannot hold, or a directory
/// renamed into itself.
fn settled(call: Call, comptime f: anytype, args: anytype) Code {
    var asked: u32 = 1;
    while (true) : (asked += 1) {
        const code = codeOf(f, args);
        if (!is_darwin or code != .INVAL or asked == most_asked) return code;
        switch (call) {
            .make_dir, .symlink, .rename, .rename_noreplace, .link, .clone => {},
            else => return code,
        }
    }
}

/// Execute only the call elsewhere; never read thread-local errno on the
/// calling task after returning from an executor.
fn syncCall(io: Io, blocking: ?*Blocking, comptime f: anytype, args: anytype) Io.Cancelable!Code {
    const hook = blocking orelse return codeOf(f, args);
    const Raw = struct {
        const Self = @This();
        arguments: @TypeOf(args),
        result: Code = undefined,
        job: Blocking.Job = .{ .runFn = run },

        fn run(job: *Blocking.Job) void {
            const call: *Self = @alignCast(@fieldParentPtr("job", job));
            call.result = codeOf(f, call.arguments);
        }
    };
    var call: Raw = .{ .arguments = args };
    try hook.run(hook, io, &call.job);
    return call.result;
}

/// A route's sync, as the code the platform's call would return.
fn routeFlush(route: *const Route, handle: Handle, kind: seam.Flush) Code {
    return route.flush(route.ctx, handle, kind);
}

/// Cancellation and seam interception remain on the calling task. Each
/// actual sync attempt, including retries and fallbacks, uses the
/// executor: the system's call, or the route's sync of `handle` at `kind`.
fn retryingSync(io: Io, blocking: ?*Blocking, call: Call, path: ?[]const u8, handle: Handle, kind: seam.Flush, comptime f: anytype, args: anytype) Io.Cancelable!Code {
    while (true) {
        try io.checkCancel();
        const code = switch (try decide(io, call, path)) {
            .system => try syncCall(io, blocking, f, args),
            .code => |c| c,
            .route => |route| try syncCall(io, blocking, routeFlush, .{ route, handle, kind }),
        };
        if (code != interrupted) return code;
    }
}

fn isNotSupported(e: posix.E) bool {
    // Darwin's EOPNOTSUPP (102) is not in std's table; ENOTSUP (45) is
    // spelled OPNOTSUPP there.
    return e == .OPNOTSUPP or @backingInt(e) == 102;
}

fn syncFailure(e: posix.E) Io.File.SyncError {
    return switch (e) {
        .IO => error.InputOutput,
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        .ACCES, .PERM => error.AccessDenied,
        else => posix.unexpectedErrno(e),
    };
}

const darwin_full_fsync = if (is_darwin) std.c.F.FULLFSYNC else 0;
const darwin_barrier_fsync = if (is_darwin) std.c.F.BARRIERFSYNC else 0;

fn darwinFcntl(fd: posix.fd_t, cmd: c_int) c_int {
    return std.c.fcntl(fd, cmd, @as(c_int, 0));
}

fn cFsync(fd: posix.fd_t) c_int {
    return std.c.fsync(fd);
}

/// Darwin `F_FULLFSYNC`: the device writes its cache down.
pub fn fullFsync(io: Io, blocking: ?*Blocking, fd: posix.fd_t, call: Call, path: ?[]const u8) SyncError!void {
    const e = try retryingSync(io, blocking, call, path, fd, .full, darwinFcntl, .{ fd, darwin_full_fsync });
    return switch (e) {
        .SUCCESS => {},
        .INVAL, .NOTTY, .PERM => error.Refused,
        else => if (isNotSupported(e)) error.Refused else syncFailure(e),
    };
}

/// Darwin `F_BARRIERFSYNC`: everything handed to the device before it is
/// written before anything after it.
pub fn barrierFsync(io: Io, blocking: ?*Blocking, fd: posix.fd_t, path: ?[]const u8) SyncError!void {
    const e = try retryingSync(io, blocking, .sync_barrier, path, fd, .barrier, darwinFcntl, .{ fd, darwin_barrier_fsync });
    return switch (e) {
        .SUCCESS => {},
        .INVAL, .NOTTY, .PERM => error.Refused,
        else => if (isNotSupported(e)) error.Refused else syncFailure(e),
    };
}

/// Plain `fsync` on Darwin and the BSDs: a writeout, or the end of a chain.
/// Darwin's does not flush the device; the BSDs' is their full sync.
/// `BadHandle` is fsync's EBADF, which a path-only handle (`O_PATH`, as std
/// opens a directory it will not iterate) gets where the system has them.
pub fn plainFsync(io: Io, blocking: ?*Blocking, fd: posix.fd_t, call: Call, path: ?[]const u8) (SyncError || error{BadHandle})!void {
    const kind: seam.Flush = if (is_darwin or call == .sync_writeout) .writeout else .full;
    const e = if (is_linux)
        try retryingSync(io, blocking, call, path, fd, kind, linux.fsync, .{fd})
    else
        try retryingSync(io, blocking, call, path, fd, kind, cFsync, .{fd});
    return switch (e) {
        .SUCCESS => {},
        .INVAL, .ROFS => error.Refused,
        .BADF => error.BadHandle,
        else => if (isNotSupported(e)) error.Refused else syncFailure(e),
    };
}

/// Linux `fdatasync`.
pub fn dataFsync(io: Io, blocking: ?*Blocking, fd: posix.fd_t, path: ?[]const u8) SyncError!void {
    const e = try retryingSync(io, blocking, .sync_data, path, fd, .data, linux.fdatasync, .{fd});
    return switch (e) {
        .SUCCESS => {},
        .INVAL, .ROFS, .NOSYS => error.Refused,
        else => syncFailure(e),
    };
}

/// Linux `fsync` on a file, as the full sync.
pub fn linuxFsync(io: Io, blocking: ?*Blocking, fd: posix.fd_t, call: Call, path: ?[]const u8) (SyncError || error{BadHandle})!void {
    const e = try retryingSync(io, blocking, call, path, fd, .full, linux.fsync, .{fd});
    return switch (e) {
        .SUCCESS => {},
        .INVAL, .ROFS => error.Refused,
        .BADF => error.BadHandle,
        else => syncFailure(e),
    };
}

fn linuxGetfl(fd: posix.fd_t) usize {
    return linux.fcntl(fd, linux.F.GETFL, 0);
}

fn cGetfl(fd: posix.fd_t) c_int {
    return std.c.fcntl(fd, std.c.F.GETFL);
}

/// Whether the system has path-only handles (`O_PATH`: Linux, FreeBSD),
/// which std opens a directory as when it will not iterate it.
pub const has_path_only = !is_windows and @hasField(posix.O, "PATH");

/// Whether `fd` is an `O_PATH` handle (or `AT_FDCWD`), which a directory
/// sync must reopen. Any other answer means the handle is bad.
pub fn isPathOnly(io: Io, fd: posix.fd_t) Io.Cancelable!bool {
    if (!has_path_only) return false;
    if (fd == posix.AT.FDCWD) return true;
    if (!is_linux) return isPathOnlyC(io, fd);
    while (true) {
        try io.checkCancel();
        switch (try decide(io, .getfl, null)) {
            .system => {},
            .code => |code| {
                if (code == .INTR) continue;
                return false;
            },
            // A routed sync fails with a bad handle only for a bad handle.
            .route => return false,
        }
        const rc = linuxGetfl(fd);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const flags: linux.O = @bitCast(@as(u32, @truncate(rc))); // safe: F_GETFL returns the open flags in the low 32 bits
                return flags.PATH;
            },
            .INTR => continue,
            else => return false,
        }
    }
}

/// `isPathOnly` through libc's `fcntl` (FreeBSD).
fn isPathOnlyC(io: Io, fd: posix.fd_t) Io.Cancelable!bool {
    while (true) {
        try io.checkCancel();
        switch (try decide(io, .getfl, null)) {
            .system => {},
            .code => |code| {
                if (code == .INTR) continue;
                return false;
            },
            // A routed sync fails with a bad handle only for a bad handle.
            .route => return false,
        }
        const rc = cGetfl(fd);
        if (rc >= 0) {
            const flags: posix.O = @bitCast(@as(u32, @bitCast(rc))); // safe: F_GETFL returns the open flags
            return flags.PATH;
        }
        if (posix.errno(rc) == .INTR) continue;
        return false;
    }
}

/// Whether writeback can be started early: Linux, where a system call's
/// argument holds a 64-bit offset. The 32-bit targets each split one in their
/// own way.
pub const has_writeback = is_linux and @hasField(linux.SYS, "sync_file_range") and @sizeOf(linux.syscall_arg_t) == @sizeOf(u64);

/// Linux `sync_file_range(SYNC_FILE_RANGE_WRITE)`: start writeback early,
/// where the system can.
pub fn writeback(io: Io, fd: posix.fd_t, offset: u64, len: u64) Io.File.SyncError!void {
    if (!has_writeback) return;
    const e = switch (try retrying(io, .writeback, null, syncFileRange, .{ fd, offset, len })) {
        .code => |c| c,
        // Starting writeback promises nothing a crash keeps, so a simulated
        // disk is told nothing: the final sync does it all.
        .route => return,
    };
    return switch (e) {
        .SUCCESS => {},
        // A filesystem without writeback control: the final sync does it all.
        .INVAL, .NOSYS, .SPIPE => {},
        else => syncFailure(e),
    };
}

fn syncFileRange(fd: posix.fd_t, offset: u64, len: u64) usize {
    const write_flag = 2; // SYNC_FILE_RANGE_WRITE
    return linux.syscall4(.sync_file_range, @bitCast(@as(isize, fd)), offset, len, write_flag); // safe: a descriptor is a non-negative int; offsets are bit-preserved
}

/// `close`, exactly once. EINTR means closed: Linux releases the descriptor
/// whatever `close` returns, so a second call could close another thread's
/// file. EIO (an NFS deferred write) is a failed sync. POSIX alone: Windows reports nothing
/// at a handle's close, and a temp's handle there is released by its owner.
pub const close = if (!is_windows) closeImpl else @compileError("close is POSIX's: a Windows handle is released by its owner");

fn closeImpl(io: Io, handle: Handle, path: ?[]const u8) Io.File.SyncError!void {
    // A cancel a plan puts here answers nothing: the handle goes all the
    // same, where `release` lets one go.
    const e: posix.E = switch (decide(io, .close, path) catch return closeRouted(io, handle)) {
        .code => |code| blk: {
            // The hook decided what close says; the descriptor still goes,
            // exactly once.
            closeRouted(io, handle);
            break :blk code;
        },
        .route => |route| {
            closeThrough(route.io, handle);
            return;
        },
        .system => if (raw_descriptors)
            linux.errno(linux.close(handle))
        else
            std.c.errno(std.c.close(handle)),
    };
    return switch (e) {
        .IO => error.InputOutput,
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        // EINTR: Linux released the descriptor anyway; it is closed.
        else => {},
    };
}

/// Close a handle whose close the hook answered, or one `release` drops:
/// through the route, if there is one, otherwise on the system.
fn closeRouted(io: Io, handle: Handle) void {
    if (seam.hookOf(io)) |hook| if (hook.route) |route| return closeThrough(route.io, handle);
    if (is_windows) {
        _ = windows.ntdll.NtClose(handle);
    } else if (raw_descriptors) {
        _ = linux.close(handle);
    } else {
        _ = std.c.close(handle);
    }
}

/// `close` where its answer changes nothing: a handle being dropped after
/// another failure, or one airlock only read through. The hook is asked as
/// `close` asks it, and the handle goes exactly once, as std's `close` lets
/// a file go: through the route, if there is one, otherwise on the system,
/// with no answer to map, since a close that reports is `close`.
pub fn release(io: Io, handle: Handle) void {
    _ = decide(io, .close, null) catch .system;
    closeRouted(io, handle);
}

/// `openat`, of a file of any size: a 32-bit Linux kernel refuses one past
/// 2 GiB, and a write that takes one past it, unless the open says
/// `O_LARGEFILE`.
fn openatRaw(dir: posix.fd_t, path: [*:0]const u8, flags: posix.O, mode: posix.mode_t) if (raw_descriptors) usize else c_int {
    var large = flags;
    if (@hasField(posix.O, "LARGEFILE")) large.LARGEFILE = true;
    if (raw_descriptors) return linux.openat(dir, path, large, mode);
    if (is_linux and posix.lfs64_abi) return std.c.openat64(dir, path, large, mode);
    return std.c.openat(dir, path, large, mode);
}

pub const OpenDirError = Io.Dir.OpenError || error{ InputOutput, NoSpaceLeft };

/// A directory opened read-only so it can be synced, named relative to and
/// listed: `openat(O_RDONLY | O_DIRECTORY | O_CLOEXEC)`, never `O_PATH`; through
/// a route, opened for iteration, as the system call's handle is.
pub fn openDir(io: Io, dir: Handle, sub_path: []const u8) OpenDirError!Handle {
    if (is_windows) return openDirWindows(io, dir, sub_path, false);
    const path = try posixPath(sub_path);
    var flags: posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
    flags.DIRECTORY = true;
    while (true) {
        try io.checkCancel();
        switch (try decide(io, .open_dir, sub_path)) {
            .system => {},
            .code => |code| {
                if (code == .INTR) continue;
                return openDirFailure(code);
            },
            .route => |route| return (try dirOf(dir).openDir(route.io, sub_path, .{ .iterate = true })).handle,
        }
        const rc = openatRaw(dir, &path, flags, 0);
        const e = errnoOf(rc);
        switch (e) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return openDirFailure(e),
        }
    }
}

fn openDirFailure(e: posix.E) OpenDirError {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .LOOP => error.SymLinkLoop,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NODEV => error.NoDevice,
        .NOMEM => error.SystemResources,
        .NAMETOOLONG => error.NameTooLong,
        .IO => error.InputOutput,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        else => posix.unexpectedErrno(e),
    };
}

pub const OpenFileError = Io.File.OpenError || error{InputOutput};

/// What a file opened by name is for: to be synced, or to be read and
/// written.
pub const Access = enum { sync, write };

/// An existing file opened. To be synced it is read-only on POSIX, for write
/// on Windows (a flush needs write access; a read-only file has its attribute
/// cleared for the open and put back).
pub fn openFile(io: Io, dir: Handle, sub_path: []const u8, access: Access) OpenFileError!Handle {
    if (is_windows) return openFileWindows(io, dir, sub_path, .sync);
    const path = try posixPath(sub_path);
    const flags: posix.O = .{ .ACCMODE = if (access == .write) .RDWR else .RDONLY, .CLOEXEC = true };
    while (true) {
        try io.checkCancel();
        switch (try decide(io, .open_file, sub_path)) {
            .system => {},
            .code => |code| {
                if (code == .INTR) continue;
                return openFileFailure(code);
            },
            .route => |route| return (try dirOf(dir).openFile(route.io, sub_path, .{ .mode = if (access == .write) .read_write else .read_only })).handle,
        }
        const rc = openatRaw(dir, &path, flags, 0);
        const e = errnoOf(rc);
        switch (e) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return openFileFailure(e),
        }
    }
}

fn openFileFailure(e: posix.E) OpenFileError {
    return switch (e) {
        .EXIST => error.PathAlreadyExists,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .LOOP => error.SymLinkLoop,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NODEV, .NXIO => error.NoDevice,
        .NOMEM => error.SystemResources,
        .NAMETOOLONG => error.NameTooLong,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        .IO => error.InputOutput,
        .ROFS => error.ReadOnlyFileSystem,
        .TXTBSY => error.FileBusy,
        .BUSY => error.DeviceBusy,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .AGAIN => error.WouldBlock,
        // A name the file system cannot hold, as std has it.
        .INVAL => error.BadPathName,
        else => posix.unexpectedErrno(e),
    };
}

pub const CreateTempError = OpenFileError || error{Busy};

/// Exclusive create of `name` in `dir`: `O_CREAT | O_EXCL`, so an existing
/// name is never clobbered. Windows: share read and delete only, with
/// delete access held, so a scanner can never block the rename.
pub fn createTemp(io: Io, dir: Handle, name: []const u8, mode: Io.File.Permissions, read: bool) CreateTempError!Handle {
    if (is_windows) return createTempWindows(io, dir, name, read, .shared);
    const path = try posixPath(name);
    var flags: posix.O = .{ .ACCMODE = if (read) .RDWR else .WRONLY, .CLOEXEC = true };
    flags.CREAT = true;
    flags.EXCL = true;
    var asked: u32 = 1;
    while (true) {
        try io.checkCancel();
        switch (try decide(io, .create_temp, name)) {
            .system => {},
            .code => |code| {
                if (code == .INTR) continue;
                return openFileFailure(code);
            },
            .route => |route| return createTempRouted(route, dir, name, mode, read),
        }
        const rc = openatRaw(dir, &path, flags, mode.toMode());
        const e = errnoOf(rc);
        switch (e) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            // As `settled`.
            .INVAL => if (is_darwin and asked < most_asked) {
                asked += 1;
            } else return openFileFailure(e),
            else => return openFileFailure(e),
        }
    }
}

/// `createTemp`, opened for reading too, of a file for its own user alone:
/// mode 0600, on Windows `private_security`.
pub fn createPrivate(io: Io, dir: Handle, name: []const u8) CreateTempError!Handle {
    if (is_windows) return createTempWindows(io, dir, name, true, .private);
    return createTemp(io, dir, name, .fromMode(0o600), true);
}

/// `createTemp` through a route: an exclusive create.
fn createTempRouted(route: *const Route, dir: Handle, name: []const u8, mode: Io.File.Permissions, read: bool) CreateTempError!Handle {
    const file = try dirOf(dir).createFile(route.io, name, .{ .read = read, .exclusive = true, .truncate = false, .permissions = mode });
    return file.handle;
}

/// Permissions on the open handle: `fchmod`, so umask does not apply and
/// there is no window between a stat and a chmod of the path.
pub fn setMode(io: Io, handle: Handle, mode: Io.File.Permissions) SetModeError!void {
    if (is_windows) return setReadOnlyWindows(io, handle, isReadOnly(mode));
    const fchmod = if (is_linux) linux.fchmod else std.c.fchmod;
    const e = switch (try retrying(io, .set_mode, null, fchmod, .{ handle, mode.toMode() })) {
        .code => |c| c,
        .route => |route| return fileOf(handle).setPermissions(route.io, mode),
    };
    return switch (e) {
        .SUCCESS => {},
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .IO => error.InputOutput,
        .LOOP => error.SymLinkLoop,
        .NOENT => error.FileNotFound,
        .NOMEM => error.SystemResources,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        else => posix.unexpectedErrno(e),
    };
}

/// `SetModeError`, or `Refused`: this process may not give the file that owner
/// or group, or the file system keeps none.
pub const SetOwnerError = SetModeError || Refused;

fn fchownRaw(fd: posix.fd_t, uid: u32, gid: u32) if (is_linux) usize else c_int {
    if (is_linux) return linux.fchown(fd, uid, gid);
    return std.c.fchown(fd, uid, gid);
}

/// Owner and group on the open handle, null for one that stays: `fchown`,
/// which clears the set-id bits. Refused on Windows, whose owner is part of
/// a file's access list.
pub fn setOwner(io: Io, handle: Handle, uid: ?u32, gid: ?u32) SetOwnerError!void {
    if (is_windows) return error.Refused;
    const unchanged = std.math.maxInt(u32); // -1
    const e = switch (try retrying(io, .set_owner, null, fchownRaw, .{ handle, uid orelse unchanged, gid orelse unchanged })) {
        .code => |c| c,
        .route => |route| return fileOf(handle).setOwner(route.io, uid, gid) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => error.Refused,
            else => |other| other,
        },
    };
    return switch (e) {
        .SUCCESS => {},
        // An id a user namespace has no number for is `INVAL`.
        .PERM, .ACCES, .INVAL, .NOSYS, .OPNOTSUPP => error.Refused,
        .IO => error.InputOutput,
        .NOMEM => error.SystemResources,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        else => posix.unexpectedErrno(e),
    };
}

fn isReadOnly(mode: Io.File.Permissions) bool {
    if (is_windows) return @backingInt(mode) & 1 != 0; // FILE_ATTRIBUTE_READONLY
    return mode.readOnly();
}

pub const RenameError = Io.Dir.RenameError;

fn renameatRaw(old_dir: posix.fd_t, old: [*:0]const u8, new_dir: posix.fd_t, new: [*:0]const u8) if (is_linux) usize else c_int {
    if (is_linux) return linux.renameat(old_dir, old, new_dir, new);
    return std.c.renameat(old_dir, old, new_dir, new);
}

/// `renameat`: replaces `new` if it exists.
pub fn rename(io: Io, old_dir: Handle, old: []const u8, new_dir: Handle, new: []const u8) RenameError!void {
    const old_z = try posixPath(old);
    const new_z = try posixPath(new);
    const e = switch (try retrying(io, .rename, new, renameatRaw, .{ old_dir, &old_z, new_dir, &new_z })) {
        .code => |c| c,
        .route => |route| return dirOf(old_dir).rename(old, dirOf(new_dir), new, route.io),
    };
    if (e != .SUCCESS) return renameFailure(e);
}

fn renameFailure(e: posix.E) RenameError {
    return switch (e) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .BUSY, .TXTBSY => error.FileBusy,
        .DQUOT => error.DiskQuota,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .MLINK => error.LinkQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .EXIST, .NOTEMPTY => error.DirNotEmpty,
        .ROFS => error.ReadOnlyFileSystem,
        .XDEV => error.CrossDevice,
        .IO => error.HardwareFailure,
        else => posix.unexpectedErrno(e),
    };
}

fn renameNoReplaceRaw(old_dir: posix.fd_t, old: [*:0]const u8, new_dir: posix.fd_t, new: [*:0]const u8) if (is_linux) usize else c_int {
    if (is_linux) return linux.renameat2(old_dir, old, new_dir, new, .{ .NOREPLACE = true });
    if (is_darwin) return std.c.renameatx_np(old_dir, old, new_dir, new, .{ .EXCL = true });
    // No atomic no-replace rename here: the link fallback does it.
    return -1;
}

/// A rename that fails with `error.AlreadyExists` rather than replace.
/// `error.Refused` where the filesystem has no such rename.
pub fn renameNoReplace(io: Io, old_dir: Handle, old: []const u8, new_dir: Handle, new: []const u8) (RenameError || Refused || error{AlreadyExists})!void {
    if (!is_linux and !is_darwin) return error.Refused;
    const old_z = try posixPath(old);
    const new_z = try posixPath(new);
    const e = switch (try retrying(io, .rename_noreplace, new, renameNoReplaceRaw, .{ old_dir, &old_z, new_dir, &new_z })) {
        .code => |c| c,
        .route => |route| return renamePreserveRouted(route, old_dir, old, new_dir, new),
    };
    return switch (e) {
        .SUCCESS => {},
        .EXIST => error.AlreadyExists,
        .INVAL, .NOSYS => error.Refused,
        else => if (isNotSupported(e)) error.Refused else renameFailure(e),
    };
}

/// `renameNoReplace` through a route: std's rename that never replaces.
fn renamePreserveRouted(route: *const Route, old_dir: Handle, old: []const u8, new_dir: Handle, new: []const u8) (RenameError || Refused || error{AlreadyExists})!void {
    return dirOf(old_dir).renamePreserve(old, dirOf(new_dir), new, route.io) catch |err| switch (err) {
        error.PathAlreadyExists => error.AlreadyExists,
        error.OperationUnsupported => error.Refused,
        else => |e| e,
    };
}

fn linkatRaw(old_dir: posix.fd_t, old: [*:0]const u8, new_dir: posix.fd_t, new: [*:0]const u8) if (is_linux) usize else c_int {
    if (is_linux) return linux.linkat(old_dir, old, new_dir, new, 0);
    return std.c.linkat(old_dir, old, new_dir, new, 0);
}

/// What `link` fails with.
pub const LinkError = RenameError || Refused || error{AlreadyExists};

/// `linkat`, the fallback for a rename that must not replace. Refused on
/// filesystems without hard links (exFAT, FAT, some SMB). Windows:
/// `FileLinkInformation` on the file itself, a link not followed.
pub fn link(io: Io, old_dir: Handle, old: []const u8, new_dir: Handle, new: []const u8) LinkError!void {
    if (is_windows) return linkWindows(io, old_dir, old, new_dir, new);
    const old_z = try posixPath(old);
    const new_z = try posixPath(new);
    const e = switch (try retrying(io, .link, new, linkatRaw, .{ old_dir, &old_z, new_dir, &new_z })) {
        .code => |c| c,
        .route => |route| return linkRouted(route, old_dir, old, new_dir, new),
    };
    return switch (e) {
        .SUCCESS => {},
        .EXIST => error.AlreadyExists,
        .PERM => error.Refused,
        else => if (isNotSupported(e)) error.Refused else renameFailure(e),
    };
}

/// `link` through a route: std's hard link.
fn linkRouted(route: *const Route, old_dir: Handle, old: []const u8, new_dir: Handle, new: []const u8) LinkError!void {
    return dirOf(old_dir).hardLink(old, dirOf(new_dir), new, route.io, .{}) catch |err| switch (err) {
        error.PathAlreadyExists => error.AlreadyExists,
        error.OperationUnsupported => error.Refused,
        else => |e| e,
    };
}

pub const UnlinkError = Io.Dir.DeleteFileError || error{NoSpaceLeft};

/// What a cleanup removal can fail with: `UnlinkError` but a cancel, which
/// it holds off (`unlinkLeftover`, `leftover`).
pub const LeftoverError = error{
    FileNotFound,
    AccessDenied,
    PermissionDenied,
    FileBusy,
    FileSystem,
    IsDir,
    SymLinkLoop,
    NotDir,
    SystemResources,
    ReadOnlyFileSystem,
    NetworkNotFound,
    NoSpaceLeft,
} || Io.Dir.PathNameError || Io.UnexpectedError;

/// Removes a name airlock made, as cleanup: the name goes whatever the task
/// is told, since a cancel that landed in the removal would be lost to the
/// task and leave the name behind. A cancel waits for the task's next
/// cancelation point; what this fails with is only told to the caller.
pub fn unlinkLeftover(io: Io, dir: Handle, name: []const u8) LeftoverError!void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    return unlink(io, dir, name) catch |err| leftover(err);
}

/// `err` of a removal made with cancel protection blocked, which no
/// cancelation point can end with a cancel.
pub fn leftover(err: UnlinkError) LeftoverError {
    return switch (err) {
        error.Canceled => unreachable, // safe: cancel protection is blocked, so no cancelation point delivers one
        else => |e| e,
    };
}

/// What a removal fails with where the file to remove could not be looked at
/// or opened.
pub fn removalFailure(err: StatPathError) UnlinkError {
    return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.FileBusy => error.FileBusy,
        error.IsDir => error.IsDir,
        error.NotDir => error.NotDir,
        error.SymLinkLoop => error.SymLinkLoop,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.NetworkNotFound => error.NetworkNotFound,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.InputOutput => error.FileSystem,
        error.Canceled => error.Canceled,
        error.SystemResources => error.SystemResources,
        else => error.Unexpected,
    };
}

fn unlinkatRaw(dir: posix.fd_t, path: [*:0]const u8) if (is_linux) usize else c_int {
    if (is_linux) return linux.unlinkat(dir, path, 0);
    return std.c.unlinkat(dir, path, 0);
}

/// `unlinkat` of a file or a link; a directory stays.
pub fn unlink(io: Io, dir: Handle, name: []const u8) UnlinkError!void {
    if (is_windows) return unlinkWindows(io, dir, name, .file);
    const path = try posixPath(name);
    const e = switch (try retrying(io, .unlink, name, unlinkatRaw, .{ dir, &path })) {
        .code => |c| c,
        .route => |route| return dirOf(dir).deleteFile(route.io, name),
    };
    return if (e == .SUCCESS) {} else unlinkFailure(e);
}

fn unlinkFailure(e: posix.E) UnlinkError {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .BUSY => error.FileBusy,
        .IO => error.FileSystem,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .NOTDIR => error.NotDir,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        else => posix.unexpectedErrno(e),
    };
}

pub const RemoveDirError = UnlinkError || error{DirNotEmpty};

fn rmdiratRaw(dir: posix.fd_t, path: [*:0]const u8) if (is_linux) usize else c_int {
    if (is_linux) return linux.unlinkat(dir, path, linux.AT.REMOVEDIR);
    return std.c.unlinkat(dir, path, std.c.AT.REMOVEDIR);
}

/// `unlinkat(AT_REMOVEDIR)` of an empty directory: a file or a link of the
/// name, one to a directory too, is `error.NotDir` and stays.
pub fn removeDir(io: Io, dir: Handle, name: []const u8) RemoveDirError!void {
    if (is_windows) return removeDirWindows(io, dir, name);
    const path = try posixPath(name);
    const e = switch (try retrying(io, .remove_dir, name, rmdiratRaw, .{ dir, &path })) {
        .code => |c| c,
        .route => |route| return dirOf(dir).deleteDir(route.io, name),
    };
    return switch (e) {
        .SUCCESS => {},
        .NOTEMPTY, .EXIST => error.DirNotEmpty,
        // A name that ends in `.`.
        .INVAL => error.BadPathName,
        else => unlinkFailure(e),
    };
}

pub const OpenDirNoFollowError = OpenDirError || error{
    /// The name is a symbolic link, or on Windows a junction: refused,
    /// never entered.
    IsLink,
};

/// `openDir` of one name in `dir`, but a link there is refused, never
/// entered: `O_NOFOLLOW` on POSIX (`ELOOP`, `EMLINK` on FreeBSD, `EFTYPE` on
/// NetBSD), and on Windows the reparse point itself opened and its tag read. Any other
/// reparse point (a cloud placeholder) is the directory it is.
pub fn openDirNoFollow(io: Io, dir: Handle, name: []const u8) OpenDirNoFollowError!Handle {
    const opened = if (is_windows) openDirNoFollowWindows(io, dir, name) else openDirNoFollowPosix(io, dir, name);
    return opened catch |err| switch (err) {
        // `ENOTDIR` for a link too where the directory is checked first
        // (macOS, and a simulated disk on every system): the name itself, not
        // followed, says which. Asked after, it changes only which refusal is
        // reported.
        error.NotDir => if (statPath(io, dir, name, false)) |full|
            (if (full.kind == .sym_link) error.IsLink else error.NotDir)
        else |asked| switch (asked) {
            error.Canceled => error.Canceled,
            // Not known: it is not a directory either way.
            else => error.NotDir,
        },
        else => |e| e,
    };
}

fn openDirNoFollowPosix(io: Io, dir: Handle, name: []const u8) OpenDirNoFollowError!Handle {
    const path = try posixPath(name);
    var flags: posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
    flags.DIRECTORY = true;
    flags.NOFOLLOW = true;
    while (true) {
        try io.checkCancel();
        switch (try decide(io, .open_dir, name)) {
            .system => {},
            .code => |code| {
                if (code == .INTR) continue;
                return noFollowFailure(code);
            },
            .route => |route| return (dirOf(dir).openDir(route.io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| return switch (err) {
                error.SymLinkLoop => error.IsLink,
                else => |e| e,
            }).handle,
        }
        const rc = openatRaw(dir, &path, flags, 0);
        const e = errnoOf(rc);
        switch (e) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return noFollowFailure(e),
        }
    }
}

fn noFollowFailure(e: posix.E) OpenDirNoFollowError {
    // NetBSD's word for `O_NOFOLLOW` meeting a link.
    if (native_os == .netbsd) if (e == .FTYPE) return error.IsLink;
    return switch (e) {
        .LOOP => error.IsLink,
        // FreeBSD's word for `O_NOFOLLOW` meeting a link.
        .MLINK => if (builtin.target.os.tag == .freebsd) error.IsLink else openDirFailure(e),
        else => openDirFailure(e),
    };
}

/// Linux's `struct open_how`.
const OpenHow = extern struct { flags: u64, mode: u64, resolve: u64 };

const resolve_no_magiclinks: u64 = 0x02; // RESOLVE_NO_MAGICLINKS
const resolve_beneath: u64 = 0x08; // RESOLVE_BENEATH

fn openBeneathRaw(dir: posix.fd_t, path: [*:0]const u8, how: *const OpenHow, out: *posix.fd_t) posix.E {
    const word: usize = @bitCast(@as(isize, dir)); // safe: a descriptor passes to the kernel as a word, its sign extended
    const path_address = @intFromPtr(path); // safe: the kernel reads the path through its address
    const how_address = @intFromPtr(how); // safe: the kernel reads the struct through its address
    const rc = linux.syscall4(.openat2, word, path_address, how_address, @sizeOf(OpenHow));
    const e = linux.errno(rc);
    if (e == .SUCCESS) out.* = @intCast(rc); // safe: a call that succeeded returns a descriptor
    return e;
}

/// Linux: the directory `sub_path` names, opened as `openDir` opens it, with links
/// followed and none of them, nor a `..` in one, leading out of `dir`. Null for any
/// answer but a directory: a kernel before 5.6 does not have the call, a sandbox may
/// refuse it, a rename beside it can disturb it, and a path that leaves says no more
/// than that. The caller then walks, and says why.
pub fn openBeneath(io: Io, dir: Handle, sub_path: []const u8) Io.Cancelable!?Handle {
    if (!is_linux) return null;
    const path = posixPath(sub_path) catch return null;
    const flags: posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true };
    const bits: u32 = @bitCast(flags); // safe: the open flags are the kernel's 32 bits
    const how: OpenHow = .{ .flags = bits, .mode = 0, .resolve = resolve_beneath | resolve_no_magiclinks };
    var handle: posix.fd_t = undefined;
    return switch (try retrying(io, .open_beneath, sub_path, openBeneathRaw, .{ dir, &path, &how, &handle })) {
        .code => |c| if (c == .SUCCESS) handle else null,
        .route => null,
    };
}

pub const MakeDirError = Io.Dir.CreateDirError || error{InputOutput};

fn mkdiratRaw(dir: posix.fd_t, path: [*:0]const u8, mode: posix.mode_t) if (is_linux) usize else c_int {
    if (is_linux) return linux.mkdirat(dir, path, mode);
    return std.c.mkdirat(dir, path, mode);
}

/// Who may use what a call makes: whoever the system lets by default, or the
/// user it is made by alone.
pub const Privacy = enum { shared, private };

/// `mkdirat(name)`, with mode 0777 or, `private`, 0700: umask applies.
/// Windows creates it by name, a private one with `private_security`.
pub fn makeDir(io: Io, dir: Handle, name: []const u8, privacy: Privacy) MakeDirError!void {
    if (is_windows) return makeDirWindows(io, dir, name, privacy);
    const path = try posixPath(name);
    const mode: posix.mode_t = switch (privacy) {
        .shared => 0o777,
        .private => 0o700,
    };
    const e = switch (try retrying(io, .make_dir, name, mkdiratRaw, .{ dir, &path, mode })) {
        .code => |c| c,
        .route => |route| return dirOf(dir).createDir(route.io, name, .fromMode(mode)),
    };
    return switch (e) {
        .SUCCESS => {},
        .EXIST => error.PathAlreadyExists,
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .DQUOT => error.DiskQuota,
        .LOOP => error.SymLinkLoop,
        .MLINK => error.LinkQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .NOTDIR => error.NotDir,
        .ROFS => error.ReadOnlyFileSystem,
        .IO => error.InputOutput,
        // A name the file system cannot hold, as std has it.
        .INVAL => error.BadPathName,
        else => posix.unexpectedErrno(e),
    };
}

pub const SymLinkError = Io.Dir.SymLinkError;

/// What a Windows link points at, which its reparse point records: a
/// directory link is entered, a file link opened. POSIX links have no kind.
pub const LinkKind = enum { file, directory };

fn symlinkatRaw(target: [*:0]const u8, dir: posix.fd_t, path: [*:0]const u8) if (is_linux) usize else c_int {
    if (is_linux) return linux.symlinkat(target, dir, path);
    return std.c.symlinkat(target, dir, path);
}

/// `symlinkat(target, dir, name)`. Windows: a symbolic link reparse point
/// of `kind` (std's `Dir.symLink`), which needs the right to create
/// symbolic links (`SeCreateSymbolicLinkPrivilege`): without it,
/// `error.PermissionDenied`.
pub fn symLink(io: Io, target: []const u8, dir: Handle, name: []const u8, kind: LinkKind) SymLinkError!void {
    if (is_windows) return symLinkWindows(io, target, dir, name, kind);
    const target_z = try posixPath(target);
    const path = try posixPath(name);
    const e = switch (try retrying(io, .symlink, name, symlinkatRaw, .{ &target_z, dir, &path })) {
        .code => |c| c,
        .route => |route| return dirOf(dir).symLink(route.io, target, name, .{}),
    };
    return switch (e) {
        .SUCCESS => {},
        .EXIST => error.PathAlreadyExists,
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .DQUOT => error.DiskQuota,
        .IO => error.FileSystem,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .NOTDIR => error.NotDir,
        .ROFS => error.ReadOnlyFileSystem,
        else => posix.unexpectedErrno(e),
    };
}

pub const ReadLinkError = Io.Dir.ReadLinkError;

fn readlinkatRaw(dir: posix.fd_t, path: [*:0]const u8, buffer: []u8, len: *usize) posix.E {
    const rc = if (is_linux) linux.readlinkat(dir, path, buffer.ptr, buffer.len) else std.c.readlinkat(dir, path, buffer.ptr, buffer.len);
    const e = errnoOf(rc);
    if (e == .SUCCESS) len.* = @intCast(rc); // safe: a call that succeeded returns the bytes it wrote
    return e;
}

/// What the link `name` says it leads to, as it is written there, into
/// `buffer`: `readlinkat`; on Windows std's reading of a symbolic link or a
/// junction. A system cuts a target to the buffer and does not say so, so one
/// that fills it is `error.NameTooLong`. Asserts that `buffer` is not empty.
pub fn readLink(io: Io, dir: Handle, name: []const u8, buffer: []u8) ReadLinkError![]u8 {
    aegis.assert.invariant(buffer.len != 0, "readLink: the buffer is empty");
    const len = if (is_windows) try readLinkWindows(io, dir, name, buffer) else try readLinkPosix(io, dir, name, buffer);
    if (len == buffer.len) return error.NameTooLong;
    return buffer[0..len];
}

fn readLinkPosix(io: Io, dir: Handle, name: []const u8, buffer: []u8) ReadLinkError!usize {
    const path = try posixPath(name);
    var len: usize = 0;
    const e = switch (try retrying(io, .read_link, name, readlinkatRaw, .{ dir, &path, buffer, &len })) {
        .code => |c| c,
        .route => |route| return dirOf(dir).readLink(route.io, name, buffer),
    };
    return switch (e) {
        .SUCCESS => len,
        .INVAL => error.NotLink,
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .IO => error.FileSystem,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .NOMEM => error.SystemResources,
        .NOTDIR => error.NotDir,
        else => posix.unexpectedErrno(e),
    };
}

/// The number the OS gives a volume: the device on POSIX, the serial number on
/// Windows. Not interchangeable with `DeviceId`, which is a hash of a name.
pub const VolumeId = aegis_id.Id(VolumeTag, u64);
const VolumeTag = struct {};

/// Windows: a 64-bit hash of a volume's NT device name; 0 where there is no
/// name to hash. A volume is told apart by both ids, never by one standing for
/// the other.
pub const DeviceId = aegis_id.Id(DeviceTag, u64);
const DeviceTag = struct {};

/// A file's identity as the filesystem numbers it. The file number is 128 bits
/// wide, so it cannot stand for a volume id even by mistake.
pub const Id = struct { volume: VolumeId, file: u128 };

pub const StatIdError = Io.File.StatError || error{InputOutput};
pub const StatPathError = Io.Dir.StatFileError || OpenFileError;

/// What `setMode` fails with: std's, and a full disk (a metadata write can need room).
pub const SetModeError = Io.File.SetPermissionsError || error{NoSpaceLeft};

/// The bits of a `dev_t` or `ino_t`, whichever sign and width the platform
/// gives it: Darwin's device number is an `i32`.
fn unsigned(x: anytype) u64 {
    const bits_type = @Int(.unsigned, @bitSizeOf(@TypeOf(x)));
    return @as(bits_type, @bitCast(x)); // safe: reinterprets the same bits as unsigned
}

/// A Linux device as one number: the major and the minor both, since two
/// volumes can share either.
pub fn linuxVolume(major: u32, minor: u32) VolumeId {
    return .fromRaw((@as(u64, major) << 32) | minor);
}

fn statxRaw(dir: posix.fd_t, path: [*:0]const u8, flags: u32, buf: *linux.Statx) usize {
    return linux.statx(dir, path, flags, .{ .INO = true }, buf);
}

fn fstatRaw(fd: posix.fd_t, buf: *posix.Stat) c_int {
    return std.c.fstat(fd, buf);
}

fn fstatatRaw(dir: posix.fd_t, path: [*:0]const u8, buf: *posix.Stat, flags: u32) c_int {
    return std.c.fstatat(dir, path, buf, flags);
}

/// The identity of an open handle.
pub fn statId(io: Io, handle: Handle) StatIdError!Id {
    if (is_windows) return statIdWindows(io, handle);
    if (is_linux) {
        var buf = std.mem.zeroes(linux.Statx);
        const e = switch (try retrying(io, .stat_id, null, statxRaw, .{ handle, "", linux.AT.EMPTY_PATH, &buf })) {
            .code => |c| c,
            .route => |route| return routedId(try fileOf(handle).stat(route.io)),
        };
        if (e != .SUCCESS) return statFailure(e);
        if (!buf.mask.INO) return error.Unexpected;
        return .{ .volume = linuxVolume(buf.dev_major, buf.dev_minor), .file = buf.ino };
    }
    var buf = std.mem.zeroes(posix.Stat);
    const e = switch (try retrying(io, .stat_id, null, fstatRaw, .{ handle, &buf })) {
        .code => |c| c,
        .route => |route| return routedId(try fileOf(handle).stat(route.io)),
    };
    if (e != .SUCCESS) return statFailure(e);
    return .{ .volume = .fromRaw(unsigned(buf.dev)), .file = unsigned(buf.ino) };
}

/// A file's identity through a route: its inode, on the one volume the
/// route's file system is.
fn routedId(stat: Io.File.Stat) Id {
    return .{ .volume = routed_volume, .file = unsigned(stat.inode) };
}

/// The volume every file reached through a route is on.
const routed_volume: VolumeId = .fromRaw(0);

fn statFailure(e: posix.E) StatIdError {
    return switch (e) {
        .NOMEM => error.SystemResources,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .IO => error.InputOutput,
        else => posix.unexpectedErrno(e),
    };
}

/// The identity of what `sub_path` names relative to `dir`, without
/// opening it, so a socket has one too.
pub fn statIdPath(io: Io, dir: Handle, sub_path: []const u8, follow: bool) StatPathError!Id {
    if (is_windows) return statIdPathWindows(io, dir, sub_path, follow);
    const path = try posixPath(sub_path);
    if (is_linux) {
        var buf = std.mem.zeroes(linux.Statx);
        const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
        const e = switch (try retrying(io, .stat_id, sub_path, statxRaw, .{ dir, &path, flags, &buf })) {
            .code => |c| c,
            .route => |route| return routedId(try dirOf(dir).statFile(route.io, sub_path, .{ .follow_symlinks = follow })),
        };
        if (e != .SUCCESS) return statPathFailure(e);
        if (!buf.mask.INO) return error.Unexpected;
        return .{ .volume = linuxVolume(buf.dev_major, buf.dev_minor), .file = buf.ino };
    }
    var buf = std.mem.zeroes(posix.Stat);
    const flags: u32 = if (follow) 0 else std.c.AT.SYMLINK_NOFOLLOW;
    const e = switch (try retrying(io, .stat_id, sub_path, fstatatRaw, .{ dir, &path, &buf, flags })) {
        .code => |c| c,
        .route => |route| return routedId(try dirOf(dir).statFile(route.io, sub_path, .{ .follow_symlinks = follow })),
    };
    if (e != .SUCCESS) return statPathFailure(e);
    return .{ .volume = .fromRaw(unsigned(buf.dev)), .file = unsigned(buf.ino) };
}

/// What tells a file its holder closed from another one found later under its
/// name. A file system may give a file's number to the next file made once the
/// first is gone and no descriptor holds it (ext4 does at once), so the moment
/// it was made counts too, where the system keeps one. Windows numbers a file
/// with its record's sequence, and gives a new file the creation time of one
/// just removed from its name, so there the number alone tells.
pub const Mark = struct {
    id: Id,
    birth: ?Io.Timestamp,

    pub fn eql(a: Mark, b: Mark) bool {
        if (a.id.volume != b.id.volume or a.id.file != b.id.file) return false;
        const born = a.birth orelse return b.birth == null;
        return born.compare(.eq, b.birth orelse return false);
    }
};

fn statxMarkRaw(dir: posix.fd_t, path: [*:0]const u8, flags: u32, buf: *linux.Statx) usize {
    return linux.statx(dir, path, flags, .{ .INO = true, .BTIME = true }, buf);
}

fn markOfStatx(buf: *const linux.Statx) Io.UnexpectedError!Mark {
    if (!buf.mask.INO) return error.Unexpected;
    return .{
        .id = .{ .volume = linuxVolume(buf.dev_major, buf.dev_minor), .file = buf.ino },
        .birth = if (buf.mask.BTIME) timestamp(buf.btime.sec, buf.btime.nsec) else null,
    };
}

fn markOfStat(buf: posix.Stat) Mark {
    return .{
        .id = .{ .volume = .fromRaw(unsigned(buf.dev)), .file = unsigned(buf.ino) },
        .birth = birthOf(buf),
    };
}

/// The creation time a POSIX stat carries, where the platform's has one.
fn birthOf(buf: posix.Stat) ?Io.Timestamp {
    if (!@hasDecl(posix.Stat, "birthtime")) return null;
    const birth = buf.birthtime();
    return timestamp(birth.sec, birth.nsec);
}

/// The mark of an open handle, to know its file by once it is closed.
pub fn markOf(io: Io, handle: Handle) StatIdError!Mark {
    if (is_windows) return .{ .id = try statIdWindows(io, handle), .birth = null };
    if (is_linux) {
        var buf = std.mem.zeroes(linux.Statx);
        const e = switch (try retrying(io, .stat_id, null, statxMarkRaw, .{ handle, "", linux.AT.EMPTY_PATH, &buf })) {
            .code => |c| c,
            .route => |route| return .{ .id = routedId(try fileOf(handle).stat(route.io)), .birth = null },
        };
        if (e != .SUCCESS) return statFailure(e);
        return markOfStatx(&buf);
    }
    var buf = std.mem.zeroes(posix.Stat);
    const e = switch (try retrying(io, .stat_id, null, fstatRaw, .{ handle, &buf })) {
        .code => |c| c,
        .route => |route| return .{ .id = routedId(try fileOf(handle).stat(route.io)), .birth = null },
    };
    if (e != .SUCCESS) return statFailure(e);
    return markOfStat(buf);
}

/// The mark of what `sub_path` names in `dir`, a link itself and not what it
/// leads to. POSIX's: on Windows the file is opened, and `markOf` asks its
/// handle, which is then the one renamed or removed.
pub const markAt = if (!is_windows) markAtImpl else @compileError("markAt is POSIX's: on Windows the file is opened and markOf asks its handle");

fn markAtImpl(io: Io, dir: Handle, sub_path: []const u8) StatPathError!Mark {
    const path = try posixPath(sub_path);
    if (is_linux) {
        var buf = std.mem.zeroes(linux.Statx);
        const flags: u32 = linux.AT.SYMLINK_NOFOLLOW;
        const e = switch (try retrying(io, .stat_id, sub_path, statxMarkRaw, .{ dir, &path, flags, &buf })) {
            .code => |c| c,
            .route => |route| return .{ .id = routedId(try dirOf(dir).statFile(route.io, sub_path, .{ .follow_symlinks = false })), .birth = null },
        };
        if (e != .SUCCESS) return statPathFailure(e);
        return markOfStatx(&buf);
    }
    var buf = std.mem.zeroes(posix.Stat);
    const flags: u32 = std.c.AT.SYMLINK_NOFOLLOW;
    const e = switch (try retrying(io, .stat_id, sub_path, fstatatRaw, .{ dir, &path, &buf, flags })) {
        .code => |c| c,
        .route => |route| return .{ .id = routedId(try dirOf(dir).statFile(route.io, sub_path, .{ .follow_symlinks = false })), .birth = null },
    };
    if (e != .SUCCESS) return statPathFailure(e);
    return markOfStat(buf);
}

fn statPathFailure(e: posix.E) StatPathError {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOTDIR => error.NotDir,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .NOMEM => error.SystemResources,
        .IO => error.InputOutput,
        else => posix.unexpectedErrno(e),
    };
}

/// Everything one stat of a path reports, as the platform reports it.
pub const Full = struct {
    kind: Io.File.Kind,
    size: u64,
    /// The type and permission bits; on Windows none (0).
    mode: u32,
    /// The mode's permissions, or on Windows the file's attributes, as
    /// `std.Io` sets them.
    permissions: Io.File.Permissions,
    mtime: Io.Timestamp,
    /// The status change time; on Windows the attribute change time.
    ctime: Io.Timestamp,
    /// The creation time where the platform keeps one: Windows, Darwin and
    /// the BSDs, Linux where `statx` reports it.
    birth: ?Io.Timestamp,
    /// The inode; on Windows the 64-bit file index.
    inode: u64,
    /// The device, as the platform's `dev_t` holds it (Linux: `makedev`);
    /// on Windows the volume's serial number.
    device: u64,
    /// The owner and group; zero on Windows.
    uid: u32,
    gid: u32,
    /// Windows: the attributes and, for a reparse point, its tag. Zero
    /// elsewhere.
    attributes: u32,
    reparse_tag: u32,
};

fn statxFullRaw(dir: posix.fd_t, path: [*:0]const u8, flags: u32, buf: *linux.Statx) usize {
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .SIZE = true, .UID = true, .GID = true, .MTIME = true, .CTIME = true, .BTIME = true };
    return linux.statx(dir, path, flags | linux.AT.NO_AUTOMOUNT, mask, buf);
}

/// A file time the system gives as seconds and the nanoseconds past them:
/// an instant on the real clock.
pub fn timestamp(sec: i64, nsec: i64) Io.Timestamp {
    const whole = aegis.units.Instant(.real, .second, i64).fromRaw(sec).convert(.nanosecond, i96, .exact);
    return whole.saturatingAdd(.fromRaw(nsec)).toTimestamp();
}

/// A Linux device number as glibc's `makedev` packs it into a `dev_t`.
fn linuxDevice(major: u32, minor: u32) u64 {
    return ((@as(u64, major) & 0xfffff000) << 32) | ((@as(u64, major) & 0xfff) << 8) |
        ((@as(u64, minor) & 0xffffff00) << 12) | (@as(u64, minor) & 0xff);
}

/// The file type the mode bits name.
pub fn kindOfMode(mode: u32) Io.File.Kind {
    return switch (mode & 0o170000) {
        0o100000 => .file,
        0o040000 => .directory,
        0o120000 => .sym_link,
        0o060000 => .block_device,
        0o020000 => .character_device,
        0o010000 => .named_pipe,
        0o140000 => .unix_domain_socket,
        else => .unknown,
    };
}

/// The type bits of a kind, for a stat taken through a route.
pub fn modeOfKind(kind: Io.File.Kind) u32 {
    return switch (kind) {
        .file => 0o100000,
        .directory => 0o040000,
        .sym_link => 0o120000,
        .block_device => 0o060000,
        .character_device => 0o020000,
        .named_pipe => 0o010000,
        .unix_domain_socket => 0o140000,
        else => 0,
    };
}

/// The mode's permission bits, as `std.Io` holds them.
pub fn permissionsOfMode(mode: u32) Io.File.Permissions {
    return if (Io.File.Permissions.has_executable_bit) .fromMode(@intCast(mode & 0o7777)) else .default_file;
}

/// A path's stat through a route: what `std.Io` reports, with the device,
/// owner and group the route's file system keeps; for a file it does not
/// know, the routed volume and no owner.
fn routedFull(route: *const Route, stat: Io.File.Stat) Full {
    const mode: u32 = if (Io.File.Permissions.has_executable_bit) modeOfKind(stat.kind) | @as(u32, @intCast(stat.permissions.toMode() & 0o7777)) else 0;
    const owner: seam.Ownership = route.ownership(route.ctx, stat.inode) orelse .{ .device = routed_volume.raw(), .uid = 0, .gid = 0 };
    return .{
        .kind = stat.kind,
        .size = stat.size,
        .mode = mode,
        .permissions = if (Io.File.Permissions.has_executable_bit) permissionsOfMode(mode) else stat.permissions,
        .mtime = stat.mtime,
        .ctime = stat.ctime,
        .birth = null,
        .inode = unsigned(stat.inode),
        .device = owner.device,
        .uid = owner.uid,
        .gid = owner.gid,
        .attributes = 0,
        .reparse_tag = 0,
    };
}

/// The whole stat of what `sub_path` names relative to `dir`, following a
/// symbolic link or not. A path that is not there is `FileNotFound` and a
/// path through something that is not a directory `NotDir`, apart, as the
/// platform tells them apart.
pub fn statPath(io: Io, dir: Handle, sub_path: []const u8, follow: bool) StatPathError!Full {
    if (is_windows) return statPathWindows(io, dir, sub_path, follow);
    const path = try posixPath(sub_path);
    if (is_linux) {
        var buf = std.mem.zeroes(linux.Statx);
        const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
        const e = switch (try retrying(io, .stat, sub_path, statxFullRaw, .{ dir, &path, flags, &buf })) {
            .code => |c| c,
            .route => |route| return routedFull(route, try dirOf(dir).statFile(route.io, sub_path, .{ .follow_symlinks = follow })),
        };
        if (e != .SUCCESS) return statPathFailure(e);
        return .{
            .kind = kindOfMode(buf.mode),
            .size = buf.size,
            .mode = buf.mode,
            .permissions = permissionsOfMode(buf.mode),
            .mtime = timestamp(buf.mtime.sec, buf.mtime.nsec),
            .ctime = timestamp(buf.ctime.sec, buf.ctime.nsec),
            .birth = if (buf.mask.BTIME) timestamp(buf.btime.sec, buf.btime.nsec) else null,
            .inode = buf.ino,
            .device = linuxDevice(buf.dev_major, buf.dev_minor),
            .uid = buf.uid,
            .gid = buf.gid,
            .attributes = 0,
            .reparse_tag = 0,
        };
    }
    var buf = std.mem.zeroes(posix.Stat);
    const flags: u32 = if (follow) 0 else std.c.AT.SYMLINK_NOFOLLOW;
    const e = switch (try retrying(io, .stat, sub_path, fstatatRaw, .{ dir, &path, &buf, flags })) {
        .code => |c| c,
        .route => |route| return routedFull(route, try dirOf(dir).statFile(route.io, sub_path, .{ .follow_symlinks = follow })),
    };
    if (e != .SUCCESS) return statPathFailure(e);
    const mtime = buf.mtime();
    const ctime = buf.ctime();
    const mode: u32 = @intCast(buf.mode);
    return .{
        .kind = kindOfMode(mode),
        .size = @intCast(@max(buf.size, 0)),
        .mode = mode,
        .permissions = permissionsOfMode(mode),
        .mtime = timestamp(mtime.sec, mtime.nsec),
        .ctime = timestamp(ctime.sec, ctime.nsec),
        .birth = birthOf(buf),
        .inode = unsigned(buf.ino),
        .device = unsigned(buf.dev),
        .uid = @intCast(buf.uid),
        .gid = @intCast(buf.gid),
        .attributes = 0,
        .reparse_tag = 0,
    };
}

/// Darwin's `getattrlistbulk(2)`: the attributes a batch asks of every
/// entry, packed in the order of their bits, after the entry's length and
/// the set the volume returned.
pub const batch_attr = struct {
    pub const cmn_name: u32 = 0x0000_0001;
    pub const cmn_devid: u32 = 0x0000_0002;
    pub const cmn_objtype: u32 = 0x0000_0008;
    pub const cmn_crtime: u32 = 0x0000_0200;
    pub const cmn_modtime: u32 = 0x0000_0400;
    pub const cmn_chgtime: u32 = 0x0000_0800;
    pub const cmn_ownerid: u32 = 0x0000_8000;
    pub const cmn_grpid: u32 = 0x0001_0000;
    pub const cmn_accessmask: u32 = 0x0002_0000;
    pub const cmn_flags: u32 = 0x0004_0000;
    pub const cmn_fileid: u32 = 0x0200_0000;
    pub const cmn_returned_attrs: u32 = 0x8000_0000;
    pub const dir_mountstatus: u32 = 0x0000_0004;
    pub const file_datalength: u32 = 0x0000_0200;

    /// In `dir_mountstatus`: another volume is mounted on the directory.
    pub const mounted: u32 = 0x0000_0001; // DIR_MNTSTATUS_MNTPOINT
    /// In `cmn_flags`: the name leads to a directory of another volume.
    pub const firmlink: u32 = 0x0080_0000; // SF_FIRMLINK

    pub const common = cmn_returned_attrs | cmn_name | cmn_devid | cmn_objtype | cmn_crtime |
        cmn_modtime | cmn_chgtime | cmn_ownerid | cmn_grpid | cmn_accessmask | cmn_flags | cmn_fileid;

    /// The kernel's `struct attrlist`: two shorts and five bitmaps.
    const List = extern struct {
        bitmapcount: u16,
        reserved: u16,
        commonattr: u32,
        volattr: u32,
        dirattr: u32,
        fileattr: u32,
        forkattr: u32,
    };

    comptime {
        aegis.assert.invariant(@sizeOf(List) == 24, "attrlist is 24 bytes, as getattrlistbulk reads it");
    }

    const list: List = .{
        .bitmapcount = 5,
        .reserved = 0,
        .commonattr = common,
        .volattr = 0,
        .dirattr = dir_mountstatus,
        .fileattr = file_datalength,
        .forkattr = 0,
    };
};

const darwin_batch = struct {
    // libc's getattrlistbulk, declared as the system documents it, called only from this file
    extern "c" fn getattrlistbulk(dirfd: c_int, alist: *const anyopaque, attr_buf: [*]u8, attr_buf_size: usize, options: u64) c_int;
};

/// One batch call. The first of a scan puts the descriptor's offset back
/// at the start, since a batch walks it forward and the caller's handle may
/// have been scanned before.
fn batchRaw(dir: posix.fd_t, buffer: []u8, first: bool, count: *u32) c_int {
    if (first) _ = std.c.lseek(dir, 0, std.c.SEEK.SET);
    var list = batch_attr.list;
    const rc = darwin_batch.getattrlistbulk(dir, &list, buffer.ptr, buffer.len, 0);
    if (rc >= 0) count.* = @intCast(rc);
    return rc;
}

/// What one batch call came to.
pub const BatchRead = union(enum) {
    /// This many entries are packed at the start of the buffer; none at the
    /// end of the directory.
    entries: u32,
    /// The volume has no batch call: nothing was read, and the directory
    /// is read the ordinary way. Only a scan's first call answers this.
    unsupported,
    /// A route's file system has no batch call: read it through the `Io`.
    routed,
};

pub const BatchError = Io.Dir.Reader.Error || error{InputOutput};

/// Darwin: the next batch of `dir`'s entries with their attributes, into
/// `buffer`.
pub fn readBatch(io: Io, dir: Handle, buffer: []u8, first: bool) BatchError!BatchRead {
    if (!is_darwin) return .unsupported;
    var count: u32 = 0;
    const e = switch (try retrying(io, .scan, null, batchRaw, .{ dir, buffer, first, &count })) {
        .code => |c| c,
        .route => return if (first) .routed else error.Unexpected,
    };
    switch (e) {
        .SUCCESS => {},
        // A volume that does not support the call, or not every attribute
        // asked of it, refuses before it gives anything out.
        .OPNOTSUPP, .INVAL => return if (first) .unsupported else posix.unexpectedErrno(e),
        .ACCES => return error.AccessDenied,
        .PERM => return error.PermissionDenied,
        .NOMEM => return error.SystemResources,
        .IO => return error.InputOutput,
        else => return posix.unexpectedErrno(e),
    }
    return .{ .entries = count };
}

/// What a volume is, as the platform describes it.
pub const VolumeInfo = struct {
    remote: bool,
    /// The file system's type name, as many bytes of it as fit.
    name: [32]u8 = @splat(0),
    name_len: u8 = 0,

    fn setName(v: *VolumeInfo, text: []const u8) void {
        const n = @min(text.len, v.name.len);
        @memcpy(v.name[0..n], text[0..n]);
        v.name_len = @intCast(n);
    }
};

pub const VolumeError = Io.File.StatError || error{InputOutput};

/// Darwin's `struct statfs` with 64-bit inodes, the one `fstatfs` fills
/// on arm64 and `fstatfs$INODE64` on x86_64.
const DarwinStatfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};

const darwin_statfs = struct {
    // libc's fstatfs, declared as the system documents it, called only from this file
    extern "c" fn fstatfs(fd: posix.fd_t, buf: *DarwinStatfs) c_int;
    // libc's fstatfs$INODE64, declared as the system documents it, called only from this file
    extern "c" fn @"fstatfs$INODE64"(fd: posix.fd_t, buf: *DarwinStatfs) c_int;
};

fn darwinFstatfs(fd: posix.fd_t, buf: *DarwinStatfs) c_int {
    return if (builtin.target.cpu.arch == .x86_64) darwin_statfs.@"fstatfs$INODE64"(fd, buf) else darwin_statfs.fstatfs(fd, buf);
}

/// Darwin's `MNT_LOCAL`: the volume is stored on this machine.
const darwin_mnt_local = 0x1000;

/// FreeBSD's `struct statfs` (FreeBSD 12 on, 64-bit inodes), the one its
/// libc's `fstatfs` fills.
const FreebsdStatfs = extern struct {
    version: u32,
    type: u32,
    flags: u64,
    bsize: u64,
    iosize: u64,
    blocks: u64,
    bfree: u64,
    bavail: i64,
    files: u64,
    ffree: i64,
    syncwrites: u64,
    asyncwrites: u64,
    syncreads: u64,
    asyncreads: u64,
    nvnodelistsize: u32,
    spare0: u32,
    spare: [9]u64,
    namemax: u32,
    owner: u32,
    fsid: [2]i32,
    charspare: [80]u8,
    fstypename: [16]u8,
    mntfromname: [1024]u8,
    mntonname: [1024]u8,
};

comptime {
    if (native_os == .freebsd) aegis.assert.invariant(@sizeOf(FreebsdStatfs) == 2344, "@sizeOf(FreebsdStatfs) == 2344");
}

const freebsd_statfs = struct {
    // libc's fstatfs, declared as the system documents it, called only from this file
    extern "c" fn fstatfs(fd: posix.fd_t, buf: *FreebsdStatfs) c_int;
};

fn freebsdFstatfs(fd: posix.fd_t, buf: *FreebsdStatfs) c_int {
    return freebsd_statfs.fstatfs(fd, buf);
}

/// FreeBSD's `MNT_LOCAL`: the volume is stored on this machine.
const freebsd_mnt_local = 0x1000;

/// Linux's `struct statfs` as far as its type: a word on 64-bit targets
/// but s390x's, where it is 32 bits, as it is in `statfs64` on 32-bit
/// ones. The rest of the buffer is room for what the kernel writes.
const LinuxStatfs = extern struct {
    words: [16]u64 align(8),

    fn magic(buf: *const LinuxStatfs) u64 {
        const word_is_long = @sizeOf(usize) == 8 and builtin.target.cpu.arch != .s390x;
        return if (word_is_long) buf.words[0] else std.mem.bytesAsValue(u32, std.mem.asBytes(&buf.words[0])[0..4]).*;
    }
};

/// The size of the kernel's `struct statfs64` on a 32-bit `arch`, which
/// `fstatfs64` is told and refuses any other of. Two words, five 64-bit
/// counts, the id and seven words are 84 bytes, and 88 where a 64-bit
/// integer is aligned to eight, but on Arm, whose kernel packs the struct;
/// MIPS has a struct of its own.
fn linuxStatfs64Size(arch: std.Target.Cpu.Arch) usize {
    return switch (arch) {
        .x86, .arm, .armeb, .thumb, .thumbeb, .m68k, .arc, .arceb, .csky, .microblaze, .microblazeel, .or1k, .sh, .sheb => 84,
        .mips, .mipsel, .mips64, .mips64el => 96,
        else => 88,
    };
}

comptime {
    aegis.assert.invariant(linuxStatfs64Size(builtin.target.cpu.arch) <= @sizeOf(LinuxStatfs), "the kernel writes no more than LinuxStatfs holds");
}

fn linuxFstatfs(fd: posix.fd_t, buf: *LinuxStatfs) usize {
    const word: usize = @bitCast(@as(isize, fd)); // safe: a descriptor passes to the kernel as a word, its sign extended
    const address = @intFromPtr(buf); // safe: the kernel writes the buffer through its address
    // `fstatfs` on 32-bit targets has 32-bit counts, which a large volume
    // overflows (`EOVERFLOW`), and some do not have it at all. The 64-bit
    // targets that have both calls have one struct for them.
    if (@sizeOf(usize) == 4 and @hasField(linux.SYS, "fstatfs64")) return linux.syscall3(.fstatfs64, word, linuxStatfs64Size(builtin.target.cpu.arch), address);
    return linux.syscall2(.fstatfs, word, address);
}

/// The network file systems by their Linux magic numbers: NFS, SMB and
/// CIFS, AFS and Coda, and FUSE, whose server may be anywhere. git's
/// list (`compat/fsmonitor/fsm-path-utils-linux.c`), and its names for
/// them where the mount table does not say.
const linux_remote = [_]struct { magic: u64, name: []const u8 }{
    .{ .magic = 0xff534d42, .name = "cifs" },
    .{ .magic = 0x517b, .name = "smb" },
    .{ .magic = 0xfe534d42, .name = "smb2" },
    .{ .magic = 0x6969, .name = "nfs" },
    .{ .magic = 0x5346414f, .name = "afs" },
    .{ .magic = 0x73757245, .name = "coda" },
    .{ .magic = 0x65735546, .name = "fuse" },
};

fn statxMountRaw(fd: posix.fd_t, buf: *linux.Statx) usize {
    return linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .MNT_ID = true }, buf);
}

/// How a mount is found in `/proc/self/mountinfo`: by its id where `statx`
/// gives one (Linux 5.8 on), else by the device its file system is on (an
/// older kernel, or an emulator's `statx` that passes no mount id: QEMU's
/// user mode says it gave one and gives 0, which names no mount), which a
/// bind of the same file system shares and names alike.
const MountKey = union(enum) {
    id: u64,
    device: struct { major: u32, minor: u32 },

    /// The most bytes `field` writes: a u64's digits, or two u32s' and a colon.
    const max_field = @max(std.fmt.count("{d}", .{std.math.maxInt(u64)}), 2 * std.fmt.count("{d}", .{std.math.maxInt(u32)}) + 1);

    /// The key as the mount table prints it, in decimal with no leading
    /// zeros (`%i`, and `%u:%u` for a device): a line is the key's when its
    /// field is these bytes, so no field is parsed.
    fn field(key: MountKey, buffer: *[max_field]u8) []const u8 {
        switch (key) {
            .id => |id| return buffer[0..std.fmt.printInt(buffer, id, 10, .lower, .{})],
            .device => |d| {
                const major = std.fmt.printInt(buffer, d.major, 10, .lower, .{});
                buffer[major] = ':';
                const minor = std.fmt.printInt(buffer[major + 1 ..], d.minor, 10, .lower, .{});
                return buffer[0 .. major + 1 + minor];
            },
        }
    }
};

/// The type `/proc/self/mountinfo` gives the mount `key` finds, or nothing
/// when the table cannot be read or does not list it. A cancel while it is
/// opened or read is `error.Canceled`.
fn linuxMountType(io: Io, key: MountKey, out: *VolumeInfo) Io.Cancelable!void {
    const file = Io.Dir.openFileAbsolute(io, "/proc/self/mountinfo", .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer file.close(io);
    var key_buffer: [MountKey.max_field]u8 = undefined;
    const sought = key.field(&key_buffer);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    while (true) {
        // A line longer than the buffer (a mount's options can be) is
        // passed over; its mount is not the one.
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = reader.interface.discardDelimiterInclusive('\n') catch return canceled(&reader);
                continue;
            },
            else => return canceled(&reader),
        };
        // `id parent major:minor root point options [tags] - type source super`
        var fields = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, line, "\n"), ' ');
        const first = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const device = fields.next() orelse continue;
        const written = switch (key) {
            .id => first,
            .device => device,
        };
        if (!std.mem.eql(u8, written, sought)) continue;
        while (fields.next()) |field| if (std.mem.eql(u8, field, "-")) {
            out.setName(fields.next() orelse return);
            return;
        };
        return;
    }
}

/// What a mount table read that failed hands back: the cancel, where the
/// reader's failure was one; nothing otherwise, the table being unreadable.
fn canceled(reader: *const Io.File.Reader) Io.Cancelable!void {
    if (reader.err) |err| if (err == error.Canceled) return error.Canceled;
}

/// What the volume `dir` is on is: whether it is remote and its file
/// system's type name.
pub fn volumeOf(io: Io, dir: Handle) VolumeError!VolumeInfo {
    if (is_windows) return volumeWindows(io, dir);
    if (is_linux) {
        var buf: LinuxStatfs = .{ .words = @splat(0) };
        const e = switch (try retrying(io, .statfs, null, linuxFstatfs, .{ dir, &buf })) {
            .code => |c| c,
            .route => return .{ .remote = false },
        };
        if (e != .SUCCESS) return statFailure(e);
        const magic = buf.magic();
        var info: VolumeInfo = .{ .remote = false };
        for (linux_remote) |r| if (r.magic == magic) {
            info.remote = true;
            info.setName(r.name);
        };
        var mount = std.mem.zeroes(linux.Statx);
        if (linux.errno(statxMountRaw(dir, &mount)) == .SUCCESS) try linuxMountType(io, if (mount.mask.MNT_ID and mount.mnt_id != 0)
            .{ .id = mount.mnt_id }
        else
            .{ .device = .{ .major = mount.dev_major, .minor = mount.dev_minor } }, &info);
        return info;
    }
    if (native_os == .freebsd) {
        var buf: FreebsdStatfs = std.mem.zeroes(FreebsdStatfs);
        const e = switch (try retrying(io, .statfs, null, freebsdFstatfs, .{ dir, &buf })) {
            .code => |c| c,
            .route => return .{ .remote = false },
        };
        if (e != .SUCCESS) return statFailure(e);
        var info: VolumeInfo = .{ .remote = buf.flags & freebsd_mnt_local == 0 };
        info.setName(std.mem.sliceTo(&buf.fstypename, 0));
        return info;
    }
    if (!is_darwin) return error.Unexpected;
    var buf: DarwinStatfs = std.mem.zeroes(DarwinStatfs);
    const e = switch (try retrying(io, .statfs, null, darwinFstatfs, .{ dir, &buf })) {
        .code => |c| c,
        .route => return .{ .remote = false },
    };
    if (e != .SUCCESS) return statFailure(e);
    var info: VolumeInfo = .{ .remote = buf.flags & darwin_mnt_local == 0 };
    info.setName(std.mem.sliceTo(&buf.fstypename, 0));
    return info;
}

pub const Space = seam.Space;

pub const SpaceError = VolumeError || error{
    /// This system, or the simulated disk of a test, has no answer.
    SpaceUnknown,
};

/// What the volume `dir` is on holds: `fstatfs`; on Windows the volume's
/// full size query.
pub fn spaceOf(io: Io, dir: Handle) SpaceError!Space {
    if (seam.hookOf(io)) |hook| if (hook.space) |given| {
        switch (try retrying(io, .statfs, null, notMade, .{})) {
            .code => |c| if (c != success) return if (is_windows) statFailureNt(c) else statFailure(c),
            .route => {},
        }
        return given;
    };
    if (is_windows) return spaceWindows(io, dir);
    if (is_linux) {
        var buf: LinuxStatfs = .{ .words = @splat(0) };
        const e = switch (try retrying(io, .statfs, null, linuxFstatfs, .{ dir, &buf })) {
            .code => |c| c,
            .route => return error.SpaceUnknown,
        };
        if (e != .SUCCESS) return statFailure(e);
        return linuxSpace(std.mem.asBytes(&buf.words), .native);
    }
    if (!is_darwin and native_os != .freebsd) return error.SpaceUnknown;
    const Statfs = if (is_darwin) DarwinStatfs else FreebsdStatfs;
    const raw = if (is_darwin) darwinFstatfs else freebsdFstatfs;
    var buf: Statfs = std.mem.zeroes(Statfs);
    const e = switch (try retrying(io, .statfs, null, raw, .{ dir, &buf })) {
        .code => |c| c,
        .route => return error.SpaceUnknown,
    };
    if (e != .SUCCESS) return statFailure(e);
    // FreeBSD counts what root's reserve is overdrawn by as less than nothing.
    return inBlocks(buf.bsize, buf.blocks, buf.bfree, @intCast(@max(buf.bavail, 0)));
}

/// Stands in for a call whose answer a test gave.
fn notMade() Code {
    return success;
}

fn inBlocks(block: u64, total: u64, free: u64, available: u64) Space {
    return .{ .total = total *| block, .free = free *| block, .available = @min(available, free) *| block, .block = block };
}

/// Where Linux's `struct statfs` has the counts, which differs by target.
const LinuxCounts = struct {
    /// The type of the sizes of a block.
    word: type,
    bsize: usize,
    frsize: usize,
    blocks: usize,
    bfree: usize,
    bavail: usize,

    /// Every field a 64-bit word, as on the other 64-bit targets.
    const words: LinuxCounts = .{ .word = u64, .bsize = 8, .blocks = 16, .bfree = 24, .bavail = 32, .frsize = 72 };
    /// `statfs64` on 32-bit targets, and s390x's `statfs`.
    const halves: LinuxCounts = .{ .word = u32, .bsize = 4, .blocks = 8, .bfree = 16, .bavail = 24, .frsize = 60 };
    const mips64: LinuxCounts = .{ .word = u64, .bsize = 8, .frsize = 16, .blocks = 24, .bfree = 32, .bavail = 56 };
    const mips32: LinuxCounts = .{ .word = u32, .bsize = 4, .frsize = 8, .blocks = 16, .bfree = 24, .bavail = 48 };

    /// The struct `linuxFstatfs` has filled.
    const native: LinuxCounts = native: {
        const arch = builtin.target.cpu.arch;
        const is_mips = arch.isMips();
        if (@sizeOf(usize) == 4 and @hasField(linux.SYS, "fstatfs64")) break :native if (is_mips) mips32 else halves;
        if (arch == .s390x) break :native halves;
        break :native if (is_mips) mips64 else words;
    };
};

fn linuxSpace(statfs: *const [128]u8, comptime at: LinuxCounts) Space {
    const bsize = std.mem.readInt(at.word, statfs[at.bsize..][0..@sizeOf(at.word)], .native);
    // The unit of the counts, which a file system that has no other leaves out.
    const frsize = std.mem.readInt(at.word, statfs[at.frsize..][0..@sizeOf(at.word)], .native);
    return inBlocks(
        if (frsize != 0) frsize else bsize,
        std.mem.readInt(u64, statfs[at.blocks..][0..8], .native),
        std.mem.readInt(u64, statfs[at.bfree..][0..8], .native),
        std.mem.readInt(u64, statfs[at.bavail..][0..8], .native),
    );
}

test "Linux's counts are read where each target has them, in fragments, and never past a u64" {
    inline for (.{ LinuxCounts.words, LinuxCounts.halves, LinuxCounts.mips64, LinuxCounts.mips32 }) |at| {
        var statfs: [128]u8 = @splat(0);
        std.mem.writeInt(at.word, statfs[at.bsize..][0..@sizeOf(at.word)], 65536, .native);
        std.mem.writeInt(u64, statfs[at.blocks..][0..8], 100, .native);
        std.mem.writeInt(u64, statfs[at.bfree..][0..8], 30, .native);
        std.mem.writeInt(u64, statfs[at.bavail..][0..8], 20, .native);
        try std.testing.expectEqual(Space{ .total = 6553600, .free = 30 * 65536, .available = 20 * 65536, .block = 65536 }, linuxSpace(&statfs, at));
        std.mem.writeInt(at.word, statfs[at.frsize..][0..@sizeOf(at.word)], 4096, .native);
        std.mem.writeInt(u64, statfs[at.blocks..][0..8], std.math.maxInt(u64), .native);
        // A user is never told of more than there is.
        std.mem.writeInt(u64, statfs[at.bavail..][0..8], 40, .native);
        try std.testing.expectEqual(Space{ .total = std.math.maxInt(u64), .free = 30 * 4096, .available = 30 * 4096, .block = 4096 }, linuxSpace(&statfs, at));
    }
}

pub const ReserveError = Io.File.StatError || error{
    /// The volume has not that much left for this user. A Linux file system
    /// may have taken a part of it.
    NoSpaceLeft,
    /// A quota has not.
    DiskQuota,
    /// More than a file on this volume may hold.
    FileTooBig,
    /// The file is not open for writing.
    NotOpenForWriting,
    /// A sealed, immutable or append-only file.
    PermissionDenied,
    FileBusy,
    ReadOnlyFileSystem,
    InputOutput,
    /// This system, file system or kind of file reserves nothing.
    ReserveUnsupported,
};

fn fallocateRaw(fd: posix.fd_t, len: i64) usize {
    return linux.fallocate(fd, linux.FALLOC.FL_KEEP_SIZE, 0, len);
}

/// Darwin's `fstore_t`.
const DarwinStore = extern struct {
    flags: u32,
    posmode: c_int,
    offset: i64,
    length: i64,
    bytesalloc: i64,
};

fn preallocateRaw(fd: posix.fd_t, store: *DarwinStore) c_int {
    return std.c.fcntl(fd, std.c.F.PREALLOCATE, store);
}

/// Takes room for the first `len` bytes of the open file, whose length stays.
/// Through a route nothing: a simulated disk gives space out as it is written.
pub fn reserve(io: Io, handle: Handle, len: u64) ReserveError!void {
    const wanted = std.math.cast(i64, len) orelse return error.FileTooBig;
    if (wanted == 0) return;
    if (is_windows) return reserveWindows(io, handle, wanted);
    if (is_linux) {
        const e = switch (try retrying(io, .reserve, null, fallocateRaw, .{ handle, wanted })) {
            .code => |c| c,
            .route => return,
        };
        return if (e == .SUCCESS) {} else reserveFailure(e);
    }
    if (!is_darwin) return error.ReserveUnsupported;
    // Counted from the end of what the file has, all of it or none.
    var store: DarwinStore = .{ .flags = darwin_allocate_all, .posmode = darwin_from_physical_end, .offset = 0, .length = wanted, .bytesalloc = 0 };
    if (!isRouted(io)) {
        var stat = std.mem.zeroes(posix.Stat);
        const e = errnoOf(fstatRaw(handle, &stat));
        if (e != .SUCCESS) return statFailure(e);
        const has = @as(i64, stat.blocks) *| 512;
        if (has >= wanted) return;
        store.length = wanted - has;
    }
    const e = switch (try retrying(io, .reserve, null, preallocateRaw, .{ handle, &store })) {
        .code => |c| c,
        .route => return,
    };
    return if (e == .SUCCESS) {} else reserveFailure(e);
}

const darwin_allocate_all: u32 = 0x4; // F_ALLOCATEALL
const darwin_from_physical_end: c_int = 3; // F_PEOFPOSMODE

fn reserveFailure(e: posix.E) ReserveError {
    return switch (e) {
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .BADF => error.NotOpenForWriting,
        .PERM => error.PermissionDenied,
        .ACCES => error.AccessDenied,
        .TXTBSY => error.FileBusy,
        .ROFS => error.ReadOnlyFileSystem,
        .IO => error.InputOutput,
        .NOMEM => error.SystemResources,
        .OPNOTSUPP, .NOSYS, .NOTTY, .INVAL, .NODEV, .SPIPE => error.ReserveUnsupported,
        else => posix.unexpectedErrno(e),
    };
}

/// Whether a name exists in `dir`, by `fstatat` without following links.
pub fn exists(io: Io, dir: Handle, name: []const u8) StatPathError!bool {
    _ = statIdPath(io, dir, name, false) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// Whether two names differ in case alone, as Windows compares names.
pub fn isRespelled(a: []const u8, b: []const u8) bool {
    return windows.eqlIgnoreCaseWtf8(a, b);
}

pub const at_fdcwd: Handle = if (is_windows) undefined else posix.AT.FDCWD;

// ---------------------------------------------------------------------
// Windows
// ---------------------------------------------------------------------

const flush_data_sync_only: u32 = 0x4; // FLUSH_FLAGS_FILE_DATA_SYNC_ONLY
const flush_no_sync: u32 = 0x2; // FLUSH_FLAGS_NO_SYNC

/// The flags of `NtFlushBuffersFileEx` airlock uses.
pub const FlushEx = enum(u32) {
    /// Contents and what it takes to read them, and the device cache.
    data_sync_only = flush_data_sync_only,
    /// Written out to the device without flushing its cache.
    no_sync = flush_no_sync,
};

// ntdll's NtFlushBuffersFileEx, declared as the system documents it, called only from this file
extern "ntdll" fn NtFlushBuffersFileEx(
    FileHandle: windows.HANDLE,
    Flags: windows.ULONG,
    Parameters: ?*anyopaque,
    ParametersSize: windows.ULONG,
    IoStatusBlock: *windows.IO_STATUS_BLOCK,
) callconv(.winapi) windows.NTSTATUS;

/// Runs `f` until it is not cancelled by an APC, honouring a cancel
/// between tries. The hook decides each try first; a try it routes is the
/// caller's to make through the route.
const retryingNt = retrying;

/// The status of a Windows call that has no route of its own: a routed try
/// is `routed`.
fn statusOf(attempt: Attempt, routed: windows.NTSTATUS) windows.NTSTATUS {
    return switch (attempt) {
        .code => |c| c,
        .route => routed,
    };
}

fn ntSyncFailure(status: windows.NTSTATUS) Io.File.SyncError {
    return switch (status) {
        .ACCESS_DENIED => error.AccessDenied,
        .DISK_FULL => error.NoSpaceLeft,
        .QUOTA_EXCEEDED => error.DiskQuota,
        .UNEXPECTED_NETWORK_ERROR, .DEVICE_DATA_ERROR, .DATA_ERROR, .IO_DEVICE_ERROR, .FILE_CORRUPT_ERROR => error.InputOutput,
        else => windows.unexpectedStatus(status),
    };
}

/// The statuses that say the device failed: `EIO`.
fn isDeviceFailureNt(status: windows.NTSTATUS) bool {
    return switch (status) {
        .UNEXPECTED_NETWORK_ERROR, .DEVICE_DATA_ERROR, .DATA_ERROR, .IO_DEVICE_ERROR, .FILE_CORRUPT_ERROR => true,
        else => false,
    };
}

fn isRefusalNt(status: windows.NTSTATUS) bool {
    return status == .INVALID_PARAMETER or status == .NOT_SUPPORTED or status == .INVALID_DEVICE_REQUEST;
}

fn ntFlush(handle: windows.HANDLE) windows.NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    return windows.ntdll.NtFlushBuffersFile(handle, &iosb);
}

fn ntFlushEx(handle: windows.HANDLE, flags: u32) windows.NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    return NtFlushBuffersFileEx(handle, flags, null, 0, &iosb);
}

/// `NtFlushBuffersFile`: contents, metadata and the device cache.
pub fn flushWindows(io: Io, blocking: ?*Blocking, handle: windows.HANDLE, call: Call, path: ?[]const u8) SyncError!void {
    const status = try retryingSync(io, blocking, call, path, handle, .full, ntFlush, .{handle});
    if (status == .SUCCESS) return;
    if (status == .NOT_SUPPORTED or status == .INVALID_DEVICE_REQUEST) return error.Refused;
    return ntSyncFailure(status);
}

/// `NtFlushBuffersFileEx` with one flag. Refused outside NTFS (and for
/// `no_sync`, FAT and exFAT): ReFS, redirectors.
pub fn flushExWindows(io: Io, blocking: ?*Blocking, handle: windows.HANDLE, flag: FlushEx, path: ?[]const u8) SyncError!void {
    const call: Call, const kind: seam.Flush = switch (flag) {
        .data_sync_only => .{ .sync_data, .data },
        .no_sync => .{ .sync_writeout, .writeout },
    };
    const status = try retryingSync(io, blocking, call, path, handle, kind, ntFlushEx, .{ handle, @backingInt(flag) });
    if (status == .SUCCESS) return;
    if (isRefusalNt(status)) return error.Refused;
    return ntSyncFailure(status);
}

/// `name` as NT wants it relative to `root`, in `space`: WTF-16, slashes turned
/// round. The one buffer is the caller's, 64 KiB, and nothing here copies it,
/// so the conversion fits the stack of a small task. A relative name is
/// normalized where it lies, and a drive's absolute one is given to the system,
/// whose rules for `.`, `..` and the ends of names are then the only ones. The
/// other forms, and an absolute name of more than half the buffer, are std's.
/// It is made only where a call is made on the system: a call a route answers
/// needs no name in NT's form.
pub fn ntName(space: *Io.Threaded.WindowsPathSpace, root: windows.HANDLE, name: []const u8) Io.Dir.PathNameError!void {
    try stdTakes(name);
    switch (Io.Dir.path.getWin32PathType(u8, name)) {
        .relative => {
            const units = std.unicode.wtf8ToWtf16Le(&space.data, name) catch return error.BadPathName;
            // More `..` than names before them: resolved against the path of `root`.
            space.len = windows.normalizePath(u16, space.data[0..units]) catch return ntNameByStd(space, root, name);
            space.data[space.len] = 0;
        },
        .drive_absolute => {
            // The name goes to the buffer's end and the system's answer to its front.
            if (name.len > space.data.len / 2) return ntNameByStd(space, root, name);
            const start = space.data.len - name.len;
            const units = std.unicode.wtf8ToWtf16Le(space.data[start..], name) catch return error.BadPathName;
            space.data[start + units] = 0;
            const prefix = [_]u16{ '\\', '?', '?', '\\' };
            const room: windows.ULONG = @intCast((start - prefix.len) * @sizeOf(u16));
            const answered = windows.ntdll.RtlGetFullPathName_U(space.data[start .. start + units :0].ptr, room, space.data[prefix.len..].ptr, null);
            if (answered == 0) return error.BadPathName;
            if (answered >= room) return ntNameByStd(space, root, name);
            space.data[0..prefix.len].* = prefix;
            space.len = prefix.len + answered / @sizeOf(u16);
            space.data[space.len] = 0;
        },
        .unc_absolute, .drive_relative, .rooted, .local_device, .root_local_device => return ntNameByStd(space, root, name),
    }
}

/// `ntName` by std's conversion, which takes every form. Its copies of the
/// buffer are 1.3 MiB of stack in a Debug build, so it has a frame of its own
/// that only the names it is for pay. A name longer than any path is refused
/// first, as std asks of its caller.
pub noinline fn ntNameByStd(space: *Io.Threaded.WindowsPathSpace, root: windows.HANDLE, name: []const u8) Io.Dir.PathNameError!void {
    try stdTakes(name);
    space.* = Io.Threaded.sliceToPrefixedFileW(root, name, .{}) catch |err| return switch (err) {
        error.NameTooLong => error.NameTooLong,
        else => error.BadPathName,
    };
}

/// Refuses a path longer than any Windows has, 32,767 units: what std's `Io` and its conversion ask of their caller.
pub fn stdTakes(path: []const u8) Io.Dir.PathNameError!void {
    // A path takes no more units than it has bytes.
    if (!is_windows or path.len <= windows.PATH_MAX_WIDE) return;
    const units = std.unicode.calcWtf16LeLen(path) catch return error.BadPathName;
    if (units > windows.PATH_MAX_WIDE) return error.NameTooLong;
}

/// The status a name that does not convert stands for.
fn ntNameStatus(err: Io.Dir.PathNameError) windows.NTSTATUS {
    return switch (err) {
        error.NameTooLong => .NAME_TOO_LONG,
        else => .OBJECT_NAME_INVALID,
    };
}

/// What NT said to `path`. It answers a component past the longest a name may be as it answers one with a character no
/// name has, `OBJECT_NAME_INVALID`: the first is `NAME_TOO_LONG` here, as its callers tell it.
fn ntNamed(status: windows.NTSTATUS, path: []const u16) windows.NTSTATUS {
    if (status != .OBJECT_NAME_INVALID) return status;
    var components = std.mem.splitScalar(u16, path, '\\');
    while (components.next()) |component| if (component.len > windows.NAME_MAX) return .NAME_TOO_LONG;
    return status;
}

/// std's `createFile`. On macOS one of two processes that make the same name at
/// once through a directory's handle can be told `error.FileNotFound`, and one
/// that makes a name in a directory another is removing `error.BadPathName`.
/// The first is asked for once more, the second as `most_asked` says, and what
/// stands is that a directory of the path is not there, or that the name is
/// not one.
pub fn stdCreate(io: Io, dir: Io.Dir, sub_path: []const u8, flags: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    var missed = false;
    var asked: u32 = 1;
    while (true) return dir.createFile(io, sub_path, flags) catch |err| {
        switch (err) {
            error.FileNotFound => if (!missed) {
                missed = true;
                continue;
            },
            error.BadPathName => if (is_darwin and asked < most_asked) {
                asked += 1;
                continue;
            },
            else => {},
        }
        return stdNamed(err, sub_path);
    };
}

/// `err`, which std's `Io` gave for `path`, as airlock's own calls tell it: Windows answers a component past the longest a
/// name may be as it answers one with a character no name has, and std passes both on as `BadPathName`. The first is
/// `NameTooLong` here. A name with a NUL stays the bad one it is.
pub fn stdNamed(err: anytype, path: []const u8) @TypeOf(err) {
    if (err != error.BadPathName or std.mem.findScalar(u8, path, 0) != null) return err;
    var components = std.mem.splitAny(u8, path, "/\\");
    while (components.next()) |component| {
        const units = std.unicode.calcWtf16LeLen(component) catch return err;
        if (units > windows.NAME_MAX) return error.NameTooLong;
    }
    return err;
}

test "std's bad path name is a name too long where a component is past 255 units of UTF-16, and only there" {
    const Error = error{ BadPathName, NameTooLong, FileNotFound };
    const long: [255]u8 = @splat('n');
    const wide: [510]u8 = @bitCast(@as([255][2]u8, @splat("\u{e9}".*)));
    for ([_][]const u8{ &long, "a/" ++ &long, &wide, "a?b", "", &long ++ "n\x00", "\xff" ++ &long }) |path| {
        try std.testing.expectEqual(@as(Error, error.BadPathName), stdNamed(@as(Error, error.BadPathName), path));
    }
    for ([_][]const u8{ &long ++ "n", "a/" ++ &long ++ "n/b", "a\\" ++ &long ++ "n", &wide ++ "n" }) |path| {
        try std.testing.expectEqual(@as(Error, error.NameTooLong), stdNamed(@as(Error, error.BadPathName), path));
        try std.testing.expectEqual(@as(Error, error.FileNotFound), stdNamed(@as(Error, error.FileNotFound), path));
    }
}

/// `ntCreateAs` with the access list the directory gives.
fn ntCreate(
    handle: *windows.HANDLE,
    access: windows.ACCESS_MASK,
    root: windows.HANDLE,
    name: []const u8,
    attributes: windows.FILE.ATTRIBUTE,
    share: windows.FILE.SHARE,
    disposition: windows.FILE.CREATE_DISPOSITION,
    options: windows.FILE.MODE,
) windows.NTSTATUS {
    return ntCreateAs(handle, access, root, name, attributes, share, disposition, options, .shared, .{});
}

/// `NtCreateFile` on `name` relative to `root` (`root` itself when `name`
/// is empty), looked up as `lookup` says. What it creates is `private` through
/// its first access list: one set afterwards would leave a moment to open it in.
fn ntCreateAs(
    handle: *windows.HANDLE,
    access: windows.ACCESS_MASK,
    root: windows.HANDLE,
    name: []const u8,
    attributes: windows.FILE.ATTRIBUTE,
    share: windows.FILE.SHARE,
    disposition: windows.FILE.CREATE_DISPOSITION,
    options: windows.FILE.MODE,
    privacy: Privacy,
    lookup: windows.OBJECT.ATTRIBUTES.Flags,
) windows.NTSTATUS {
    var nt: windows.UNICODE_STRING = .init(&.{});
    var absolute = false;
    var space: Io.Threaded.WindowsPathSpace = undefined;
    if (name.len != 0) {
        ntName(&space, root, name) catch |err| return ntNameStatus(err);
        nt = space.string();
        absolute = Io.Dir.path.isAbsoluteWindowsWtf16(space.span());
    }
    const attr: windows.OBJECT.ATTRIBUTES = .{
        .RootDirectory = if (absolute) null else root,
        .ObjectName = &nt,
        .Attributes = lookup,
        // safe: the kernel copies the descriptor and never writes through the pointer
        .SecurityDescriptor = if (privacy == .private) @constCast(&private_security) else null,
    };
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    const status = windows.ntdll.NtCreateFile(handle, access, &attr, &iosb, null, attributes, share, disposition, options, null, 0);
    return if (name.len == 0) status else ntNamed(status, space.span());
}

/// The security descriptor of what is private to its user, as the kernel
/// takes one in a single piece: `D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;OW)`.
/// Full access for the system, its administrators and the owner, inherited by
/// all that is made inside, and nothing inherited from the directory it is in.
/// `OW` is whoever owns the object, so no user's id has to be asked for.
const private_security: [92]u8 align(4) = blk: {
    // Revision 1; self-relative, its list present and protected; no owner,
    // group or audit list given; the list right after these 20 bytes.
    const head = [_]u8{ 1, 0, 0x04, 0x90 } ++ @as([12]u8, @splat(0)) ++ [_]u8{ 20, 0, 0, 0 };
    // Revision 2, 72 bytes, 3 entries.
    const list = [_]u8{ 2, 0, 72, 0, 3, 0, 0, 0 };
    break :blk head ++ list ++ allowAll(5, &.{18}) ++ allowAll(5, &.{ 32, 544 }) ++ allowAll(3, &.{4});
};

/// An entry of an access list that allows the holder of `S-1-authority-parts`
/// everything, here and in all that inherits it.
fn allowAll(comptime authority: u8, comptime parts: []const u32) [16 + (4 * parts.len)]u8 {
    var out: [16 + (4 * parts.len)]u8 = @splat(0);
    // Allowed, inherited by files and by directories.
    out[0] = 0;
    out[1] = 0x1 | 0x2;
    std.mem.writeInt(u16, out[2..4], out.len, .little);
    std.mem.writeInt(u32, out[4..8], 0x1f01ff, .little); // FILE_ALL_ACCESS
    out[8] = 1;
    out[9] = parts.len;
    out[15] = authority;
    for (parts, 0..) |part, i| std.mem.writeInt(u32, out[16 + (4 * i) ..][0..4], part, .little);
    return out;
}

test "the private descriptor is one list of three entries that fill it" {
    const d = &private_security;
    const at = std.mem.readInt(u32, d[16..20], .little);
    try std.testing.expectEqual(d.len, at + std.mem.readInt(u16, d[at + 2 ..][0..2], .little));
    const count = std.mem.readInt(u16, d[at + 4 ..][0..2], .little);
    try std.testing.expectEqual(3, count);
    var entry: usize = at + 8;
    for (0..count) |_| {
        const len = std.mem.readInt(u16, d[entry + 2 ..][0..2], .little);
        // The head, the mask, and a SID of as many parts as it says.
        try std.testing.expectEqual(16 + (4 * @as(usize, d[entry + 9])), len);
        entry += len;
    }
    try std.testing.expectEqual(d.len, entry);
}

/// A directory opened relative to `root` (`sub_path` empty: `root` itself
/// again): with the right to add a file, which a flush needs, for
/// `flush_only`, else with the rights to read it alone, which are enough to
/// name things relative to it. An open is refused whole for one right the
/// user does not have, and a directory only read is no less a parent.
pub fn openDirWindows(io: Io, root: windows.HANDLE, sub_path: []const u8, flush_only: bool) OpenDirError!windows.HANDLE {
    return openDirContended(io, root, sub_path, flush_only) catch |err| switch (err) {
        error.Contended => error.AccessDenied,
        else => |e| e,
    };
}

/// `openDirWindows`, with what another process holds for now told from what
/// this one may not open: a sharing violation and a name whose file awaits
/// deletion are `Contended`.
pub fn openDirContended(io: Io, root: windows.HANDLE, sub_path: []const u8, flush_only: bool) (OpenDirError || error{Contended})!windows.HANDLE {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE_DIRECTORY = .{
            .LIST = !flush_only,
            .ADD_FILE = flush_only,
            .TRAVERSE = !flush_only,
            .READ_ATTRIBUTES = true,
        } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .open_dir, sub_path, ntCreate, .{
        &handle,                                  access,
        root,                                     sub_path,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        windows.FILE.CREATE_DISPOSITION.OPEN,     windows.FILE.MODE{ .DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
    })) {
        .code => |c| c,
        .route => |route| return (try dirOf(root).openDir(route.io, if (sub_path.len == 0) "." else sub_path, .{ .iterate = !flush_only })).handle,
    };
    return switch (status) {
        .SUCCESS => handle,
        .SHARING_VIOLATION, .DELETE_PENDING, .FILE_DELETED => error.Contended,
        else => openDirFailureNt(status),
    };
}

fn openDirFailureNt(status: windows.NTSTATUS) OpenDirError {
    return switch (status) {
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
        .NOT_A_DIRECTORY => error.NotDir,
        .ACCESS_DENIED, .SHARING_VIOLATION => error.AccessDenied,
        .OBJECT_NAME_INVALID => error.BadPathName,
        .NAME_TOO_LONG => error.NameTooLong,
        .BAD_NETWORK_PATH, .BAD_NETWORK_NAME => error.NetworkNotFound,
        .NOT_SUPPORTED, .INVALID_DEVICE_REQUEST => error.NoDevice,
        .DISK_FULL => error.NoSpaceLeft,
        // Win32 reports a name whose file awaits deletion as access denied.
        .DELETE_PENDING, .FILE_DELETED => error.AccessDenied,
        else => if (isDeviceFailureNt(status)) error.InputOutput else windows.unexpectedStatus(status),
    };
}

/// `openDirWindows` of one name, the reparse point itself opened: a
/// symbolic link's or a junction's tag is `IsLink`, the handle closed.
fn openDirNoFollowWindows(io: Io, root: windows.HANDLE, name: []const u8) OpenDirNoFollowError!windows.HANDLE {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .TRAVERSE = true, .READ_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .open_dir, name, ntCreate, .{
        &handle,                                  access,
        root,                                     name,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        windows.FILE.CREATE_DISPOSITION.OPEN,     windows.FILE.MODE{ .DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
    })) {
        .code => |c| c,
        .route => |route| return (dirOf(root).openDir(route.io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| return switch (err) {
            error.SymLinkLoop => error.IsLink,
            else => |e| e,
        }).handle,
    };
    if (status != .SUCCESS) return openDirFailureNt(status);
    errdefer release(io, handle);
    var tag: windows.FILE.ATTRIBUTE_TAG_INFO = std.mem.zeroes(windows.FILE.ATTRIBUTE_TAG_INFO);
    switch (ntQueryInfo(handle, std.mem.asBytes(&tag), .AttributeTag)) {
        .SUCCESS => {},
        else => |s| return if (isDeviceFailureNt(s)) error.InputOutput else windows.unexpectedStatus(s),
    }
    const reparse_point: windows.DWORD = 0x400; // FILE_ATTRIBUTE_REPARSE_POINT
    if (tag.FileAttributes & reparse_point != 0 and isLinkTag(@bitCast(tag.ReparseTag))) return error.IsLink;
    return handle;
}

/// The most UTF-16 units a link's target has on Windows: a reparse point holds 16 KiB, of which the target takes twice its
/// length, once to be followed and once to be shown, after a head of 20 bytes.
const link_target_max = (windows.MAXIMUM_REPARSE_DATA_BUFFER_SIZE - 20) / (2 * @sizeOf(u16));

/// Refuses a target longer than a Windows link holds, which std's `Dir.symLink` asks of its caller.
fn linkTakes(target: []const u8) error{ NameTooLong, BadPathName }!void {
    // An absolute one is written as NT names it: at most `\??\UNC\` for `\\`.
    const room: usize = if (Io.Dir.path.isAbsoluteWindows(target)) link_target_max - 6 else link_target_max;
    if (target.len <= room) return;
    const units = std.unicode.calcWtf16LeLen(target) catch return error.BadPathName;
    if (units > room) return error.NameTooLong;
}

test "a link's target is as long as a reparse point holds, counted in units of UTF-16" {
    const long: [4091]u8 = @splat('n');
    try linkTakes(&long);
    try std.testing.expectError(error.NameTooLong, linkTakes(&long ++ "n"));
    // Two bytes a unit.
    const wide: [2 * 4091]u8 = @bitCast(@as([4091][2]u8, @splat("\u{e9}".*)));
    try linkTakes(&wide);
    try std.testing.expectError(error.NameTooLong, linkTakes(&wide ++ "n"));
    try linkTakes("C:\\" ++ long[0..4082]);
    try std.testing.expectError(error.NameTooLong, linkTakes("C:\\" ++ long[0..4083]));
    try std.testing.expectError(error.BadPathName, linkTakes("\xff" ++ &long));
}

fn symLinkWindows(io: Io, target: []const u8, root: windows.HANDLE, name: []const u8, kind: LinkKind) SymLinkError!void {
    // The target is written into the link as it is: nothing else would
    // refuse a NUL in it.
    if (std.mem.findScalar(u8, target, 0) != null) return error.BadPathName;
    try linkTakes(target);
    try stdTakes(name);
    const flags: Io.Dir.SymLinkFlags = .{ .is_directory = kind == .directory };
    while (true) {
        try io.checkCancel();
        const status: Code = switch (try decide(io, .symlink, name)) {
            .system => return dirOf(root).symLink(io, target, name, flags),
            .route => |route| return dirOf(root).symLink(route.io, target, name, flags),
            .code => |c| c,
        };
        return switch (status) {
            .CANCELLED => continue,
            .OBJECT_NAME_COLLISION => error.PathAlreadyExists,
            .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
            .PRIVILEGE_NOT_HELD => error.PermissionDenied,
            .ACCESS_DENIED => error.AccessDenied,
            .DISK_FULL => error.NoSpaceLeft,
            .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
            .INVALID_DEVICE_REQUEST => error.FileSystem,
            else => if (isDeviceFailureNt(status)) error.FileSystem else windows.unexpectedStatus(status),
        };
    }
}

fn readLinkWindows(io: Io, root: windows.HANDLE, name: []const u8, buffer: []u8) ReadLinkError!usize {
    try stdTakes(name);
    while (true) {
        try io.checkCancel();
        const status: Code = switch (try decide(io, .read_link, name)) {
            .system => return dirOf(root).readLink(io, name, buffer) catch |err| stdNamed(err, name),
            .route => |route| return dirOf(root).readLink(route.io, name, buffer),
            .code => |c| c,
        };
        return switch (status) {
            .CANCELLED => continue,
            .NOT_A_REPARSE_POINT => error.NotLink,
            .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
            .ACCESS_DENIED => error.AccessDenied,
            else => if (isDeviceFailureNt(status)) error.FileSystem else windows.unexpectedStatus(status),
        };
    }
}

fn makeDirWindows(io: Io, root: windows.HANDLE, name: []const u8, privacy: Privacy) MakeDirError!void {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true, .READ_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .make_dir, name, ntCreateAs, .{
        &handle,                                  access,
        root,                                     name,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        // As in `createTempWindows`: a link at the name collides, and what it leads to is not made.
        windows.FILE.CREATE_DISPOSITION.CREATE,   windows.FILE.MODE{ .DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
        privacy,                                  windows.OBJECT.ATTRIBUTES.Flags{},
    })) {
        .code => |c| c,
        .route => |route| return dirOf(root).createDir(route.io, name, .default_dir),
    };
    switch (status) {
        .SUCCESS => release(io, handle),
        .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .NOT_A_DIRECTORY => return error.NotDir,
        .ACCESS_DENIED => return error.AccessDenied,
        .OBJECT_NAME_INVALID => return error.BadPathName,
        .NAME_TOO_LONG => return error.NameTooLong,
        .DISK_FULL => return error.NoSpaceLeft,
        .MEDIA_WRITE_PROTECTED => return error.ReadOnlyFileSystem,
        .BAD_NETWORK_PATH, .BAD_NETWORK_NAME => return error.NetworkNotFound,
        .DELETE_PENDING, .FILE_DELETED => return error.AccessDenied,
        else => return if (isDeviceFailureNt(status)) error.InputOutput else windows.unexpectedStatus(status),
    }
}

/// What a Windows file open by name is for.
pub const OpenFor = enum { sync, delete, rename };

/// A file opened by name relative to `root`: for a flush (write access),
/// or for a delete or a rename by handle (delete access). A read-only file
/// opened for a flush is opened as `openReadOnlyForSync` says.
pub fn openFileWindows(io: Io, root: windows.HANDLE, sub_path: []const u8, purpose: OpenFor) OpenFileError!windows.HANDLE {
    return openByName(io, root, sub_path, purpose) catch |err| switch (err) {
        error.AccessDenied => if (purpose == .sync) openReadOnlyForSync(io, root, sub_path) else err,
        else => err,
    };
}

/// A read-only file opened for a flush, which needs write access (git's
/// and relic's loose objects are read-only): the attribute is cleared, the
/// file opened, and the attribute put back at once. Access is checked when
/// a handle is opened, so the handle keeps its write access. A file that
/// is not read-only was denied for a real reason, and stays denied. Another
/// sync of the file does the same meanwhile: one that comes between this
/// one's steps is `error.FileBusy`, to try again.
fn openReadOnlyForSync(io: Io, root: windows.HANDLE, sub_path: []const u8) OpenFileError!windows.HANDLE {
    const attributes = try openAttributes(io, root, sub_path);
    defer release(io, attributes);
    const info = basicInformation(attributes) orelse return error.AccessDenied;
    // Clear, though the open was denied: another sync cleared it since, or it
    // was denied for something else, which a second open tells.
    if (!info.FileAttributes.READONLY) return openByName(io, root, sub_path, .sync) catch |err| switch (err) {
        error.AccessDenied => if (changedSince(attributes, info)) error.FileBusy else err,
        else => err,
    };
    var writable = info.FileAttributes;
    writable.READONLY = false;
    if (try setAttributes(io, attributes, writable) != .SUCCESS) return error.AccessDenied;
    const cleared = basicInformation(attributes);
    const opened = openByName(io, root, sub_path, .sync);
    // Another sync put the attribute back before this one's open.
    const overtaken = if (opened) |_| false else |err| err == error.AccessDenied and changedSince(attributes, cleared);
    // Putting the attribute back is cleanup: a cancel must not leave the file
    // writable, so it waits for the caller's next cancelation point.
    const restored = restored: {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        break :restored setAttributes(io, attributes, info.FileAttributes) catch .CANCELLED;
    };
    if (overtaken) return error.FileBusy;
    const handle = try opened;
    if (restored != .SUCCESS) {
        release(io, handle);
        return error.AccessDenied;
    }
    return handle;
}

/// Clears the read-only attribute of `name` in `root`, and gives the
/// attributes it had, for `restoreAttributes`; null when it was not set, or
/// stays. A cancel is returned, never read as "not read-only".
fn clearReadOnly(io: Io, root: windows.HANDLE, name: []const u8) Io.Cancelable!?windows.FILE.ATTRIBUTE {
    const attributes = openAttributes(io, root, name) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    defer release(io, attributes);
    const info = basicInformation(attributes) orelse return null;
    if (!info.FileAttributes.READONLY) return null;
    var writable = info.FileAttributes;
    writable.READONLY = false;
    const status = try setAttributes(io, attributes, writable);
    return if (status == .SUCCESS) info.FileAttributes else null;
}

/// Gives `name` in `root` back the attributes `clearReadOnly` found, as
/// cleanup: a cancel must not leave the file writable, so it waits for the
/// caller's next cancelation point. False where the file is there without them.
fn restoreAttributes(io: Io, root: windows.HANDLE, name: []const u8, had: windows.FILE.ATTRIBUTE) bool {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const attributes = openAttributes(io, root, name) catch |err| return switch (err) {
        // The name is gone, or going: an open for attributes alone shares with
        // every other, so only a deletion makes it busy.
        error.FileNotFound, error.FileBusy => true,
        else => false,
    };
    defer release(io, attributes);
    const status = setAttributes(io, attributes, had) catch .CANCELLED;
    return status == .SUCCESS;
}

/// A handle on `name` in `root` for its attributes alone, the link itself
/// if it is one.
fn openAttributes(io: Io, root: windows.HANDLE, name: []const u8) OpenFileError!windows.HANDLE {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true, .WRITE_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .open_file, name, ntCreate, .{
        &handle,                                  access,
        root,                                     name,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        windows.FILE.CREATE_DISPOSITION.OPEN,     windows.FILE.MODE{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
    })) {
        .code => |c| c,
        .route => |route| return (try dirOf(root).openFile(route.io, name, .{ .path_only = true, .follow_symlinks = false })).handle,
    };
    if (status != .SUCCESS) return openFailureNt(status);
    return handle;
}

/// Whether another sync changed the attributes of the file `handle` is open
/// on since `before`, read with the read-only one clear: it is set now, or
/// the change time says it was set and cleared again meanwhile.
fn changedSince(handle: windows.HANDLE, before: ?windows.FILE.BASIC_INFORMATION) bool {
    const then = before orelse return false;
    const info = basicInformation(handle) orelse return false;
    return info.FileAttributes.READONLY or info.ChangeTime != then.ChangeTime;
}

fn basicInformation(handle: windows.HANDLE) ?windows.FILE.BASIC_INFORMATION {
    var info: windows.FILE.BASIC_INFORMATION = std.mem.zeroes(windows.FILE.BASIC_INFORMATION);
    if (ntQueryInfo(handle, std.mem.asBytes(&info), .Basic) != .SUCCESS) return null;
    return info;
}

/// Sets `attributes` on `handle`; the times stay as they are.
fn setAttributes(io: Io, handle: windows.HANDLE, attributes: windows.FILE.ATTRIBUTE) Io.Cancelable!windows.NTSTATUS {
    var info: windows.FILE.BASIC_INFORMATION = .{
        .CreationTime = 0,
        .LastAccessTime = 0,
        .LastWriteTime = 0,
        .ChangeTime = 0,
        .FileAttributes = attributes,
    };
    // No attributes at all is spelled NORMAL.
    if (@as(u32, @bitCast(attributes)) == 0) info.FileAttributes = .{ .NORMAL = true };
    return switch (try retryingNt(io, .set_mode, null, ntSetInfo, .{ handle, std.mem.asBytes(&info), .Basic })) {
        .code => |c| c,
        .route => |route| {
            fileOf(handle).setPermissions(route.io, windowsPermissions(attributes.READONLY)) catch return .ACCESS_DENIED;
            return .SUCCESS;
        },
    };
}

fn openByName(io: Io, root: windows.HANDLE, sub_path: []const u8, purpose: OpenFor) OpenFileError!windows.HANDLE {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true, .RIGHTS = .{ .DELETE = purpose != .sync } },
        .GENERIC = .{ .WRITE = purpose == .sync },
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .open_file, sub_path, ntCreate, .{
        &handle,                                  access,
        root,                                     sub_path,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        windows.FILE.CREATE_DISPOSITION.OPEN,     windows.FILE.MODE{ .NON_DIRECTORY_FILE = purpose == .sync, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = purpose != .sync },
    })) {
        .code => |c| c,
        // A routed sync needs no write access, and a routed rename or
        // delete goes by name: a handle on the file is all either needs.
        .route => |route| return (try dirOf(root).openFile(route.io, sub_path, .{
            .allow_directory = purpose != .sync,
            .path_only = purpose != .sync,
            .follow_symlinks = purpose == .sync,
        })).handle,
    };
    return switch (status) {
        .SUCCESS => handle,
        else => openFailureNt(status),
    };
}

/// A name whose file another is deleting is told in two ways: `DELETE_PENDING`
/// while the deleted file is still held open, and `FILE_DELETED` where the
/// delete ends as the call looks the name up. Either way the name is about to
/// be free.
fn openFailureNt(status: windows.NTSTATUS) OpenFileError {
    return switch (status) {
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
        .OBJECT_NAME_COLLISION => error.PathAlreadyExists,
        .OBJECT_NAME_INVALID => error.BadPathName,
        .NAME_TOO_LONG => error.NameTooLong,
        .ACCESS_DENIED => error.AccessDenied,
        .SHARING_VIOLATION => error.FileBusy,
        .FILE_IS_A_DIRECTORY => error.IsDir,
        .NOT_A_DIRECTORY => error.NotDir,
        .DISK_FULL => error.NoSpaceLeft,
        .BAD_NETWORK_PATH, .BAD_NETWORK_NAME => error.NetworkNotFound,
        .NO_MEDIA_IN_DEVICE => error.NoDevice,
        .VIRUS_INFECTED, .VIRUS_DELETED => error.AntivirusInterference,
        .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
        .DELETE_PENDING, .FILE_DELETED => error.FileBusy,
        else => if (isDeviceFailureNt(status)) error.InputOutput else windows.unexpectedStatus(status),
    };
}

fn createTempWindows(io: Io, root: windows.HANDLE, name: []const u8, read: bool, privacy: Privacy) CreateTempError!windows.HANDLE {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true, .RIGHTS = .{ .DELETE = true } },
        .GENERIC = .{ .WRITE = true, .READ = read },
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true, .WRITE_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .create_temp, name, ntCreateAs, .{
        &handle,                                  access,
        root,                                     name,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE{ .READ = true, .DELETE = true },
        // The name's own reparse point collides: without this a create at a link makes the
        // link's target, where `O_EXCL` never follows one.
        windows.FILE.CREATE_DISPOSITION.CREATE,   windows.FILE.MODE{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
        privacy,                                  windows.OBJECT.ATTRIBUTES.Flags{},
    })) {
        .code => |c| c,
        .route => |route| return createTempRouted(route, root, name, .default_file, read),
    };
    return switch (status) {
        .SUCCESS => handle,
        // The name lingers while another process holds the deleted file.
        .DELETE_PENDING, .FILE_DELETED => error.Busy,
        else => openFailureNt(status),
    };
}

/// What `openHereWindows` opens a file for, and whether it makes it.
pub const OpenHere = struct { read: bool, write: bool, allow_directory: bool = false, create: bool = false };

/// The status of an open that may meet no link and met one,
/// `STATUS_REPARSE_POINT_ENCOUNTERED`, which std does not name.
const reparse_point_encountered: u32 = 0xC000050B;

/// One name in `dir` opened, or with `create` made where nothing is there,
/// with std's access and sharing and a link never followed: opened, a link is
/// `error.SymLinkLoop`, and made, `error.PathAlreadyExists`. std follows a link
/// where it creates, and opens a file behind any other reparse point (a cloud
/// placeholder, a deduplicated file) as the reparse point when it is told not
/// to follow links, which is not its contents.
pub fn openHereWindows(io: Io, dir: windows.HANDLE, name: []const u8, how: OpenHere) OpenFileError!windows.HANDLE {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .GENERIC = .{ .WRITE = how.write, .READ = how.read },
        // A stat asks for it, and the right to write alone does not hold it.
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
    };
    const disposition: windows.FILE.CREATE_DISPOSITION = if (how.create) .CREATE else .OPEN;
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, if (how.create) .create_temp else .open_file, name, ntCreateAs, .{
        &handle,                                  access,
        dir,                                      name,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        disposition,                              windows.FILE.MODE{ .NON_DIRECTORY_FILE = !how.allow_directory, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = how.create },
        Privacy.shared,                           windows.OBJECT.ATTRIBUTES.Flags{ .DONT_REPARSE = !how.create },
    })) {
        .code => |c| c,
        .route => |route| return if (how.create)
            createTempRouted(route, dir, name, .default_file, how.read) catch |err| switch (err) {
                error.Busy => error.FileBusy,
                else => |e| e,
            }
        else
            (try dirOf(dir).openFile(route.io, name, .{
                .mode = if (!how.write) .read_only else if (how.read) .read_write else .write_only,
                .allow_directory = how.allow_directory,
                .follow_symlinks = false,
            })).handle,
    };
    if (status == .SUCCESS) return handle;
    if (@backingInt(status) == reparse_point_encountered) return error.SymLinkLoop;
    return openFailureNt(status);
}

pub const SetTimesError = OpenFileError || Io.Dir.SetTimestampsError;

/// The first and the last time the system's call can be given: on Windows a
/// FILETIME's, from its first tick, since zero leaves a time as it is, to the
/// last an i64 counts; elsewhere a `timespec`'s.
const settable: struct { first: Io.Timestamp, last: Io.Timestamp } = if (is_windows) .{
    .first = windows.fromSysTime(1),
    .last = windows.fromSysTime(std.math.maxInt(i64)),
} else .{
    .first = timestamp(std.math.minInt(@FieldType(posix.timespec, "sec")), 0),
    // The last nanosecond of the last second.
    .last = timestamp(std.math.maxInt(@FieldType(posix.timespec, "sec")), 999_999_999),
};

/// `time`, or the nearest one the system's call can be given.
fn withinSettable(time: Io.File.SetTimestamp) Io.File.SetTimestamp {
    return switch (time) {
        .unchanged, .now => time,
        .new => |t| .{ .new = if (t.compare(.lt, settable.first)) settable.first else if (t.compare(.gt, settable.last)) settable.last else t },
    };
}

/// The times of what `sub_path` names relative to `dir`, a link's own and never its target's; one
/// the system's call cannot be given is the nearest it can.
pub fn setTimes(io: Io, dir: Handle, sub_path: []const u8, asked: Io.File.SetTimestampsOptions) SetTimesError!void {
    const options: Io.File.SetTimestampsOptions = .{
        .access_timestamp = withinSettable(asked.access_timestamp),
        .modify_timestamp = withinSettable(asked.modify_timestamp),
    };
    if (is_windows) return setTimesWindows(io, dir, sub_path, options);
    const path = try posixPath(sub_path);
    const times = [2]posix.timespec{ Io.Threaded.setTimestampToPosix(options.access_timestamp), Io.Threaded.setTimestampToPosix(options.modify_timestamp) };
    // Raw, as std's call reports a missing name as `Unexpected`.
    const code = switch (try retrying(io, .set_mode, sub_path, posix.system.utimensat, .{ dir, &path, &times, posix.AT.SYMLINK_NOFOLLOW })) {
        .code => |c| c,
        .route => |route| return dirOf(dir).setTimestamps(route.io, sub_path, noFollow(options)),
    };
    return if (code == .SUCCESS) {} else openFileFailure(code);
}

fn noFollow(options: Io.File.SetTimestampsOptions) Io.Dir.SetTimestampsOptions {
    return .{ .follow_symlinks = false, .access_timestamp = options.access_timestamp, .modify_timestamp = options.modify_timestamp };
}

fn setTimesWindows(io: Io, root: windows.HANDLE, sub_path: []const u8, options: Io.File.SetTimestampsOptions) SetTimesError!void {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE = .{ .WRITE_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const opened = switch (try retryingNt(io, .open_file, sub_path, ntCreate, .{
        &handle,                                  access,
        root,                                     sub_path,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        windows.FILE.CREATE_DISPOSITION.OPEN,     windows.FILE.MODE{ .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
    })) {
        .code => |c| c,
        .route => |route| return dirOf(root).setTimestamps(route.io, sub_path, noFollow(options)),
    };
    if (opened != .SUCCESS) return openFailureNt(opened);
    defer release(io, handle);
    const now = windows.ntdll.RtlGetSystemTimePrecise();
    // Zero leaves a time and the attributes as they are.
    var info: windows.FILE.BASIC_INFORMATION = .{
        .CreationTime = 0,
        .LastAccessTime = windowsTime(options.access_timestamp, now),
        .LastWriteTime = windowsTime(options.modify_timestamp, now),
        .ChangeTime = 0,
        .FileAttributes = .{},
    };
    const status = switch (try retryingNt(io, .set_mode, null, ntSetInfo, .{ handle, std.mem.asBytes(&info), .Basic })) {
        .code => |c| c,
        .route => |route| return fileOf(handle).setTimestamps(route.io, options),
    };
    return switch (status) {
        .SUCCESS => {},
        .ACCESS_DENIED => error.AccessDenied,
        .DISK_FULL => error.NoSpaceLeft,
        .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
        else => if (isDeviceFailureNt(status)) error.InputOutput else windows.unexpectedStatus(status),
    };
}

fn windowsTime(time: Io.File.SetTimestamp, now: windows.LARGE_INTEGER) windows.LARGE_INTEGER {
    return switch (time) {
        .unchanged => 0,
        .now => now,
        .new => |t| windows.toSysTime(t),
    };
}

fn setReadOnlyWindows(io: Io, handle: windows.HANDLE, read_only: bool) SetModeError!void {
    if (!read_only) return;
    var info: windows.FILE.BASIC_INFORMATION = .{
        .CreationTime = 0,
        .LastAccessTime = 0,
        .LastWriteTime = 0,
        .ChangeTime = 0,
        .FileAttributes = .{ .READONLY = true },
    };
    const status = switch (try retryingNt(io, .set_mode, null, ntSetInfo, .{ handle, std.mem.asBytes(&info), .Basic })) {
        .code => |c| c,
        .route => |route| return fileOf(handle).setPermissions(route.io, windowsPermissions(true)),
    };
    return switch (status) {
        .SUCCESS => {},
        .ACCESS_DENIED => error.AccessDenied,
        .DISK_FULL => error.NoSpaceLeft,
        .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
        else => if (isDeviceFailureNt(status)) error.InputOutput else windows.unexpectedStatus(status),
    };
}

/// Windows permissions are attributes: read-only, or not.
fn windowsPermissions(read_only: bool) Io.File.Permissions {
    return @fromBackingInt(@as(u32, @intFromBool(read_only))); // FILE_ATTRIBUTE_READONLY
}

fn ntSetInfo(handle: windows.HANDLE, info: []u8, class: windows.FILE.INFORMATION_CLASS) windows.NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    return windows.ntdll.NtSetInformationFile(handle, &iosb, info.ptr, @intCast(info.len), class);
}

/// `info` filled where it lies: std's `init` returns it, which is two more of its
/// 64 KiB on the stack of a Debug build.
fn nameInto(info: *windows.FILE.RENAME_INFORMATION, root: ?windows.HANDLE, name: []const u16, flags: windows.FILE.RENAME_INFORMATION.FLAGS) void {
    info.Flags = flags;
    info.RootDirectory = root;
    info.FileNameLength = @intCast(@sizeOf(u16) * name.len);
    @memcpy(info.FileName[0..name.len], name);
}

/// `FileRenameInformationEx` (`posix`) or `FileRenameInformation` on `handle`
/// to `name` in `root`. The information holds the name in a buffer of its
/// own, 64 KiB: it is built here, where the call is made.
fn ntRenameByHandle(handle: windows.HANDLE, root: windows.HANDLE, name: []const u8, replace: bool, posix_semantics: bool) windows.NTSTATUS {
    var space: Io.Threaded.WindowsPathSpace = undefined;
    ntName(&space, root, name) catch |err| return ntNameStatus(err);
    const absolute = Io.Dir.path.isAbsoluteWindowsWtf16(space.span());
    var info: windows.FILE.RENAME_INFORMATION = undefined;
    nameInto(&info, if (absolute) null else root, space.span(), if (posix_semantics)
        .{ .REPLACE_IF_EXISTS = replace, .POSIX_SEMANTICS = true, .IGNORE_READONLY_ATTRIBUTE = true }
    else
        .{ .REPLACE_IF_EXISTS = replace });
    return ntNamed(ntSetInfo(handle, info.toBuffer(), if (posix_semantics) .RenameEx else .Rename), space.span());
}

/// `FileLinkInformation` on `handle`: `name` in `root` a second name for
/// the file it is open on, never replacing one. Its information is laid
/// out as the rename's (`ReplaceIfExists`, the root, the name), so it is
/// built as one.
fn ntLinkByHandle(handle: windows.HANDLE, root: windows.HANDLE, name: []const u8) windows.NTSTATUS {
    var space: Io.Threaded.WindowsPathSpace = undefined;
    ntName(&space, root, name) catch |err| return ntNameStatus(err);
    const absolute = Io.Dir.path.isAbsoluteWindowsWtf16(space.span());
    var info: windows.FILE.RENAME_INFORMATION = undefined;
    nameInto(&info, if (absolute) null else root, space.span(), .{ .REPLACE_IF_EXISTS = false });
    return ntNamed(ntSetInfo(handle, info.toBuffer(), .Link), space.span());
}

/// `link` on Windows: the file `old` names in `old_dir`, the link itself if
/// it is one, given the name `new` in `new_dir`. A filesystem with no hard
/// links (FAT, exFAT) refuses the information class: `error.Refused`.
fn linkWindows(io: Io, old_dir: windows.HANDLE, old: []const u8, new_dir: windows.HANDLE, new: []const u8) LinkError!void {
    const source = openAttributes(io, old_dir, old) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.IsDir => error.IsDir,
        error.SymLinkLoop => error.SymLinkLoop,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.NoDevice => error.NoDevice,
        error.NetworkNotFound => error.NetworkNotFound,
        error.FileBusy => error.FileBusy,
        error.PipeBusy => error.PipeBusy,
        error.AntivirusInterference => error.AntivirusInterference,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        error.InputOutput => error.HardwareFailure,
        else => error.Unexpected,
    };
    defer release(io, source);
    const status = switch (try retryingNt(io, .link, new, ntLinkByHandle, .{ source, new_dir, new })) {
        .code => |c| c,
        .route => |route| return linkRouted(route, old_dir, old, new_dir, new),
    };
    return switch (status) {
        .SUCCESS => {},
        .OBJECT_NAME_COLLISION => error.AlreadyExists,
        .NOT_SUPPORTED, .INVALID_DEVICE_REQUEST, .NOT_IMPLEMENTED => error.Refused,
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
        .OBJECT_NAME_INVALID => error.BadPathName,
        .NAME_TOO_LONG => error.NameTooLong,
        .ACCESS_DENIED => error.AccessDenied,
        .SHARING_VIOLATION, .DELETE_PENDING, .FILE_DELETED => error.FileBusy,
        .NOT_SAME_DEVICE => error.CrossDevice,
        .TOO_MANY_LINKS => error.LinkQuotaExceeded,
        .FILE_IS_A_DIRECTORY => error.IsDir,
        .NOT_A_DIRECTORY => error.NotDir,
        .DISK_FULL => error.NoSpaceLeft,
        .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
        else => if (isDeviceFailureNt(status)) error.HardwareFailure else windows.unexpectedStatus(status),
    };
}

/// How a Windows rename by handle ended.
pub const RenameOutcome = enum { renamed, collision, denied, sharing };

/// Rename the open file `handle`, named `from` in `from_dir`, to `name` in
/// `root`, by handle: `FileRenameInformationEx` with POSIX semantics,
/// falling back to `FileRenameInformation` where the filesystem or the OS
/// refuses it. `denied` and `sharing` are contention a retry may outlast:
/// NTFS reports "the target is open" as access denied. A route has no
/// rename by handle, so it renames by `from`'s name.
pub fn renameByHandle(io: Io, handle: windows.HANDLE, from_dir: windows.HANDLE, from: []const u8, root: windows.HANDLE, name: []const u8, replace: bool) RenameError!RenameOutcome {
    var status = switch (try retryingNt(io, .win_rename_ex, name, ntRenameByHandle, .{ handle, root, name, replace, true })) {
        .code => |c| c,
        .route => |route| return renameRouted(route, from_dir, from, root, name, replace),
    };
    if (status == .INVALID_PARAMETER or status == .INVALID_INFO_CLASS or status == .NOT_SUPPORTED) {
        status = statusOf(try retryingNt(io, .rename, name, ntRenameByHandle, .{ handle, root, name, replace, false }), .NOT_SUPPORTED);
        // The legacy rename will not replace a read-only target: clear the
        // attribute once and rename again. A target that stays has it back;
        // it is opened again for that, since a handle on it held meanwhile
        // would itself refuse the rename.
        if (status == .ACCESS_DENIED and replace) if (try clearReadOnly(io, root, name)) |had| {
            const again = retryingNt(io, .rename, name, ntRenameByHandle, .{ handle, root, name, replace, false });
            const replaced = if (again) |attempt| statusOf(attempt, .NOT_SUPPORTED) == .SUCCESS else |_| false;
            const kept = replaced or restoreAttributes(io, root, name, had);
            status = statusOf(try again, .NOT_SUPPORTED);
            // As for a sync: a file left writable is never passed over.
            if (!kept) return error.AccessDenied;
        };
    }
    return switch (status) {
        .SUCCESS => .renamed,
        .OBJECT_NAME_COLLISION => .collision,
        .ACCESS_DENIED => .denied,
        .SHARING_VIOLATION, .DELETE_PENDING, .FILE_DELETED => .sharing,
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
        .OBJECT_NAME_INVALID => error.BadPathName,
        .NAME_TOO_LONG => error.NameTooLong,
        .NOT_SAME_DEVICE => error.CrossDevice,
        .DIRECTORY_NOT_EMPTY => error.DirNotEmpty,
        .FILE_IS_A_DIRECTORY => error.IsDir,
        .NOT_A_DIRECTORY => error.NotDir,
        .DISK_FULL => error.NoSpaceLeft,
        .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
        else => if (isDeviceFailureNt(status)) error.HardwareFailure else windows.unexpectedStatus(status),
    };
}

/// A Windows rename by handle, made through a route by name: the outcomes
/// `renameByHandle` reports, from std's errors.
fn renameRouted(route: *const Route, from_dir: windows.HANDLE, from: []const u8, root: windows.HANDLE, name: []const u8, replace: bool) RenameError!RenameOutcome {
    const renamed = if (replace)
        dirOf(from_dir).rename(from, dirOf(root), name, route.io)
    else
        dirOf(from_dir).renamePreserve(from, dirOf(root), name, route.io) catch |err| switch (err) {
            error.PathAlreadyExists => return .collision,
            error.OperationUnsupported => return error.Unexpected,
            else => |e| e,
        };
    renamed catch |err| switch (err) {
        error.AccessDenied => return .denied,
        error.FileBusy => return .sharing,
        else => |e| return e,
    };
    return .renamed;
}

/// Delete the open file `handle`, named `name` in `dir`:
/// `FileDispositionInformationEx` with POSIX semantics, so the name goes
/// even while a scanner holds the file. The disposition a file system
/// without that one takes refuses a read-only file: its attribute is cleared
/// for it, and put back if the file stays. A route has no delete by handle,
/// so it deletes by name.
pub fn dispose(io: Io, handle: windows.HANDLE, dir: windows.HANDLE, name: []const u8) UnlinkError!void {
    var flags: windows.FILE.DISPOSITION.INFORMATION.EX = .{ .Flags = .{
        .DELETE = true,
        .POSIX_SEMANTICS = true,
        .IGNORE_READONLY_ATTRIBUTE = true,
    } };
    var status = switch (try retryingNt(io, .dispose, name, ntSetInfo, .{ handle, std.mem.asBytes(&flags), .DispositionEx })) {
        .code => |c| c,
        .route => |route| return dirOf(dir).deleteFile(route.io, name),
    };
    if (status == .INVALID_PARAMETER or status == .INVALID_INFO_CLASS or status == .NOT_SUPPORTED) {
        var legacy: windows.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
        status = statusOf(try retryingNt(io, .dispose, name, ntSetInfo, .{ handle, std.mem.asBytes(&legacy), .Disposition }), .NOT_SUPPORTED);
        if (status == .CANNOT_DELETE) if (try clearReadOnly(io, dir, name)) |had| {
            const again = retryingNt(io, .dispose, name, ntSetInfo, .{ handle, std.mem.asBytes(&legacy), .Disposition });
            const gone = if (again) |attempt| statusOf(attempt, .NOT_SUPPORTED) == .SUCCESS else |_| false;
            const kept = gone or restoreAttributes(io, dir, name, had);
            status = statusOf(try again, .NOT_SUPPORTED);
            if (!kept) return error.AccessDenied;
        };
    }
    return if (status == .SUCCESS) {} else disposeFailure(status);
}

fn disposeFailure(status: windows.NTSTATUS) UnlinkError {
    return switch (status) {
        .ACCESS_DENIED, .CANNOT_DELETE => error.AccessDenied,
        .SHARING_VIOLATION => error.FileBusy,
        // Another removal of the same file came first.
        .DELETE_PENDING, .FILE_DELETED => error.FileNotFound,
        .DIRECTORY_NOT_EMPTY, .FILE_IS_A_DIRECTORY => error.IsDir,
        .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
        .DISK_FULL => error.NoSpaceLeft,
        else => if (isDeviceFailureNt(status)) error.FileSystem else windows.unexpectedStatus(status),
    };
}

/// What a Windows removal takes: `file` a file or a link, `any` an empty
/// directory too, which a disposition by handle removes as it does a file.
const Removes = enum { file, any };

/// `unlinkLeftover` of a link that could not be made: std makes its name
/// first, an empty directory for a directory link.
pub fn unlinkUnmadeLinkWindows(io: Io, root: windows.HANDLE, name: []const u8) LeftoverError!void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    return unlinkWindows(io, root, name, .any) catch |err| leftover(err);
}

fn unlinkWindows(io: Io, root: windows.HANDLE, name: []const u8, removes: Removes) UnlinkError!void {
    const handle = openFileWindows(io, root, name, .delete) catch |err| return removalFailure(err);
    defer release(io, handle);
    // A route deletes by name, which takes no directory.
    if (removes == .file and !isRouted(io) and try isDirectoryNt(handle)) return error.IsDir;
    return dispose(io, handle, root, name);
}

/// An empty directory's name deleted by a handle on the name itself, so a
/// link to a directory is no directory here.
fn removeDirWindows(io: Io, root: windows.HANDLE, name: []const u8) RemoveDirError!void {
    if (isRouted(io)) return switch (try retryingNt(io, .remove_dir, name, routedOnly, .{})) {
        .route => |route| dirOf(root).deleteDir(route.io, name),
        // A plan's code: the disposition's own reading of it.
        .code => |status| dirDisposeFailure(disposeFailure(status)),
    };
    const handle = openFileWindows(io, root, name, .delete) catch |err| return removalFailure(err);
    defer release(io, handle);
    if (!try isDirectoryNt(handle)) return error.NotDir;
    return dispose(io, handle, root, name) catch |err| dirDisposeFailure(err);
}

/// What a disposition of a directory failed with: that it is one means that
/// it is not empty.
fn dirDisposeFailure(err: UnlinkError) RemoveDirError {
    return switch (err) {
        error.IsDir => error.DirNotEmpty,
        else => |e| e,
    };
}

/// Stands in for the system's call where a route makes it.
fn routedOnly() windows.NTSTATUS {
    return .NOT_SUPPORTED;
}

/// Whether the calls made with `io` go through a route, whose handles are
/// not the system's.
fn isRouted(io: Io) bool {
    const hook = seam.hookOf(io) orelse return false;
    return hook.route != null;
}

/// Whether `handle`, opened on the name itself, is on a directory, and not
/// on a link to one.
fn isDirectoryNt(handle: windows.HANDLE) Io.UnexpectedError!bool {
    const info = basicInformation(handle) orelse return error.Unexpected;
    if (!info.FileAttributes.DIRECTORY) return false;
    if (!info.FileAttributes.REPARSE_POINT) return true;
    var tag: windows.FILE.ATTRIBUTE_TAG_INFO = std.mem.zeroes(windows.FILE.ATTRIBUTE_TAG_INFO);
    if (ntQueryInfo(handle, std.mem.asBytes(&tag), .AttributeTag) != .SUCCESS) return error.Unexpected;
    return !isLinkTag(@bitCast(tag.ReparseTag));
}

/// Whether a reparse point's tag is a symbolic link's or a junction's, the
/// two that name another path; any other reparse point (a cloud placeholder,
/// a deduplicated file) is the file or directory its attributes say.
fn isLinkTag(tag: u32) bool {
    return tag == @as(u32, @bitCast(windows.IO_REPARSE_TAG.SYMLINK)) or tag == @as(u32, @bitCast(windows.IO_REPARSE_TAG.MOUNT_POINT));
}

/// `FILE_ID_INFORMATION`: the volume's 64-bit serial number and the file's
/// 128-bit id, the pair Windows documents as naming one file.
const FileIdInformation = extern struct {
    VolumeSerialNumber: u64,
    FileId: [16]u8,
};

fn ntQueryInfo(handle: windows.HANDLE, buf: []u8, class: windows.FILE.INFORMATION_CLASS) windows.NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    return windows.ntdll.NtQueryInformationFile(handle, &iosb, buf.ptr, @intCast(buf.len), class);
}

fn ntQueryVolume(handle: windows.HANDLE, buf: []u8) windows.NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    return windows.ntdll.NtQueryVolumeInformationFile(handle, &iosb, buf.ptr, @intCast(buf.len), .Volume);
}

fn statFailureNt(status: windows.NTSTATUS) StatIdError {
    return switch (status) {
        .ACCESS_DENIED => error.AccessDenied,
        else => if (isDeviceFailureNt(status)) error.InputOutput else windows.unexpectedStatus(status),
    };
}

fn statIdWindows(io: Io, handle: windows.HANDLE) StatIdError!Id {
    var id: FileIdInformation = std.mem.zeroes(FileIdInformation);
    const status = switch (try retryingNt(io, .stat_id, null, ntQueryInfo, .{ handle, std.mem.asBytes(&id), .Id })) {
        .code => |c| c,
        // The process's current directory is a handle of its own to a
        // simulation, which names it as a directory, not as a file.
        .route => |route| return routedId(if (handle == Io.Dir.cwd().handle) try dirOf(handle).stat(route.io) else try fileOf(handle).stat(route.io)),
    };
    switch (status) {
        .SUCCESS => return .{
            .volume = .fromRaw(id.VolumeSerialNumber),
            .file = std.mem.readInt(u128, &id.FileId, .little),
        },
        .ACCESS_DENIED => return error.AccessDenied,
        // No 128-bit ids (FAT, some redirectors): the volume's 32-bit
        // serial and the 64-bit index are what there is.
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_IMPLEMENTED, .NOT_SUPPORTED => {},
        else => return statFailureNt(status),
    }
    var volume: extern struct {
        info: windows.FILE.FS_VOLUME_INFORMATION,
        label: [64]windows.WCHAR,
    } = .{ .info = std.mem.zeroes(windows.FILE.FS_VOLUME_INFORMATION), .label = @splat(0) };
    switch (ntQueryVolume(handle, std.mem.asBytes(&volume))) {
        .SUCCESS, .BUFFER_OVERFLOW => {},
        .ACCESS_DENIED => return error.AccessDenied,
        else => |s| return statFailureNt(s),
    }
    var internal: windows.FILE.INTERNAL_INFORMATION = std.mem.zeroes(windows.FILE.INTERNAL_INFORMATION);
    switch (ntQueryInfo(handle, std.mem.asBytes(&internal), .Internal)) {
        .SUCCESS => {},
        .ACCESS_DENIED => return error.AccessDenied,
        else => |s| return statFailureNt(s),
    }
    return .{
        .volume = .fromRaw(volume.info.VolumeSerialNumber),
        .file = @as(u64, @bitCast(internal.IndexNumber)), // safe: the index is an unsigned 64-bit number stored as LARGE_INTEGER
    };
}

fn statIdPathWindows(io: Io, root: windows.HANDLE, sub_path: []const u8, follow: bool) StatPathError!Id {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .open_file, sub_path, ntCreate, .{
        &handle,                                  access,
        root,                                     sub_path,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        windows.FILE.CREATE_DISPOSITION.OPEN,     windows.FILE.MODE{ .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = !follow },
    })) {
        .code => |c| c,
        .route => |route| blk: {
            handle = (try dirOf(root).openFile(route.io, sub_path, .{ .path_only = true, .follow_symlinks = follow })).handle;
            break :blk .SUCCESS;
        },
    };
    if (status != .SUCCESS) return openFailureNt(status);
    defer release(io, handle);
    return statIdWindows(io, handle);
}

fn statPathWindows(io: Io, root: windows.HANDLE, sub_path: []const u8, follow: bool) StatPathError!Full {
    const access: windows.ACCESS_MASK = .{
        .STANDARD = .{ .SYNCHRONIZE = true },
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
    };
    var handle: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    const status = switch (try retryingNt(io, .stat, sub_path, ntCreate, .{
        &handle,                                  access,
        root,                                     sub_path,
        windows.FILE.ATTRIBUTE{ .NORMAL = true }, windows.FILE.SHARE.VALID_FLAGS,
        windows.FILE.CREATE_DISPOSITION.OPEN,     windows.FILE.MODE{ .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = !follow },
    })) {
        .code => |c| c,
        .route => |route| return routedFull(route, try dirOf(root).statFile(route.io, sub_path, .{ .follow_symlinks = follow })),
    };
    if (status != .SUCCESS) return openFailureNt(status);
    defer release(io, handle);

    var info: windows.FILE.ALL_INFORMATION = std.mem.zeroes(windows.FILE.ALL_INFORMATION);
    switch (ntQueryInfo(handle, std.mem.asBytes(&info), .All)) {
        // More than the buffer holds is the name, which this does not use.
        .SUCCESS, .BUFFER_OVERFLOW => {},
        else => |s| return statFailureNt(s),
    }
    const attributes = info.BasicInformation.FileAttributes;
    var tag: u32 = 0;
    if (attributes.REPARSE_POINT) {
        var tag_info: windows.FILE.ATTRIBUTE_TAG_INFO = std.mem.zeroes(windows.FILE.ATTRIBUTE_TAG_INFO);
        switch (ntQueryInfo(handle, std.mem.asBytes(&tag_info), .AttributeTag)) {
            .SUCCESS => {},
            else => |s| return statFailureNt(s),
        }
        tag = @bitCast(tag_info.ReparseTag);
    }
    var volume: extern struct {
        info: windows.FILE.FS_VOLUME_INFORMATION,
        label: [64]windows.WCHAR,
    } = .{ .info = std.mem.zeroes(windows.FILE.FS_VOLUME_INFORMATION), .label = @splat(0) };
    switch (ntQueryVolume(handle, std.mem.asBytes(&volume))) {
        .SUCCESS, .BUFFER_OVERFLOW => {},
        else => |s| return statFailureNt(s),
    }
    return .{
        .kind = if (isLinkTag(tag)) .sym_link else if (attributes.DIRECTORY) .directory else .file,
        .size = @bitCast(info.StandardInformation.EndOfFile),
        .mode = 0,
        .permissions = @fromBackingInt(@as(u32, @bitCast(attributes))),
        .mtime = windows.fromSysTime(info.BasicInformation.LastWriteTime),
        .ctime = windows.fromSysTime(info.BasicInformation.ChangeTime),
        .birth = windows.fromSysTime(info.BasicInformation.CreationTime),
        .inode = @bitCast(info.InternalInformation.IndexNumber),
        .device = volume.info.VolumeSerialNumber,
        .uid = 0,
        .gid = 0,
        .attributes = @bitCast(attributes),
        .reparse_tag = tag,
    };
}

/// `FILE_REMOTE_DEVICE`: the device is another machine's.
const windows_remote_device = 0x10;

fn ntQueryVolumeClass(handle: windows.HANDLE, buf: []u8, class: windows.FS_INFORMATION_CLASS) windows.NTSTATUS {
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    return windows.ntdll.NtQueryVolumeInformationFile(handle, &iosb, buf.ptr, @intCast(buf.len), class);
}

fn volumeWindows(io: Io, handle: windows.HANDLE) VolumeError!VolumeInfo {
    var device: extern struct { device_type: u32, characteristics: u32 } = .{ .device_type = 0, .characteristics = 0 };
    const status = switch (try retryingNt(io, .statfs, null, ntQueryVolumeClass, .{ handle, std.mem.asBytes(&device), .Device })) {
        .code => |c| c,
        .route => return .{ .remote = false },
    };
    if (status != .SUCCESS) return statFailureNt(status);
    var info: VolumeInfo = .{ .remote = device.characteristics & windows_remote_device != 0 };
    var attribute: extern struct { attributes: u32, max_component: i32, name_bytes: u32, name: [32]u16 } = .{ .attributes = 0, .max_component = 0, .name_bytes = 0, .name = @splat(0) };
    switch (ntQueryVolumeClass(handle, std.mem.asBytes(&attribute), .Attribute)) {
        .SUCCESS, .BUFFER_OVERFLOW => {},
        else => |s| return statFailureNt(s),
    }
    const units = @min(attribute.name_bytes / 2, attribute.name.len);
    var name: [32]u8 = undefined;
    var n: usize = 0;
    // File system names are ASCII ("NTFS", "ReFS", "FAT32"); anything else
    // is kept as a question mark.
    for (attribute.name[0..units]) |unit| {
        if (n == name.len) break;
        name[n] = if (unit < 0x80) @intCast(unit) else '?';
        n += 1;
    }
    info.setName(name[0..n]);
    return info;
}

/// `FileAllocationInformation`. One smaller than the file cuts it, so it is asked
/// only for more than the file has.
fn reserveWindows(io: Io, handle: windows.HANDLE, len: i64) ReserveError!void {
    const Info = extern struct { AllocationSize: i64 };
    var info: Info = .{ .AllocationSize = len };
    if (!isRouted(io)) {
        var has: windows.FILE.STANDARD_INFORMATION = std.mem.zeroes(windows.FILE.STANDARD_INFORMATION);
        const asked = ntQueryInfo(handle, std.mem.asBytes(&has), .Standard);
        if (asked != .SUCCESS) return statFailureNt(asked);
        if (@max(has.AllocationSize, has.EndOfFile) >= len) return;
    }
    const status = switch (try retryingNt(io, .reserve, null, ntSetInfo, .{ handle, std.mem.asBytes(&info), .Allocation })) {
        .code => |c| c,
        .route => return,
    };
    return switch (status) {
        .SUCCESS => {},
        .DISK_FULL => error.NoSpaceLeft,
        .QUOTA_EXCEEDED => error.DiskQuota,
        .ACCESS_DENIED => error.NotOpenForWriting,
        .MEDIA_WRITE_PROTECTED => error.ReadOnlyFileSystem,
        .INVALID_PARAMETER, .INVALID_DEVICE_REQUEST, .NOT_SUPPORTED, .INVALID_INFO_CLASS => error.ReserveUnsupported,
        else => if (isDeviceFailureNt(status)) error.InputOutput else windows.unexpectedStatus(status),
    };
}

/// `FILE_FS_FULL_SIZE_INFORMATION`: the first two counts are within the quota
/// of the user who asks.
const FullSizeInformation = extern struct {
    TotalAllocationUnits: i64,
    CallerAvailableAllocationUnits: i64,
    ActualAvailableAllocationUnits: i64,
    SectorsPerAllocationUnit: u32,
    BytesPerSector: u32,
};

fn spaceWindows(io: Io, handle: windows.HANDLE) SpaceError!Space {
    var info: FullSizeInformation = std.mem.zeroes(FullSizeInformation);
    const status = switch (try retryingNt(io, .statfs, null, ntQueryVolumeClass, .{ handle, std.mem.asBytes(&info), .FullSize })) {
        .code => |c| c,
        .route => return error.SpaceUnknown,
    };
    if (status != .SUCCESS) return statFailureNt(status);
    return inBlocks(
        @as(u64, info.SectorsPerAllocationUnit) * info.BytesPerSector,
        @intCast(@max(info.TotalAllocationUnits, 0)),
        @intCast(@max(info.ActualAvailableAllocationUnits, 0)),
        @intCast(@max(info.CallerAvailableAllocationUnits, 0)),
    );
}

/// Windows: a 64-bit hash of the volume's NT device name
/// (`\Device\HarddiskVolumeN`), which tells apart two volumes that share a
/// serial (cloned VHDs and VM images keep it).
pub fn volumeName(io: Io, handle: windows.HANDLE) StatIdError!DeviceId {
    if (seam.hookOf(io)) |hook| {
        if (hook.call(hook.ctx, .volume_name, null)) |r| switch (r) {
            .value => |v| return .fromRaw(v),
            .canceled => return error.Canceled,
            .code => |c| if (c != success) return statFailureNt(c),
        };
        // A route's file system is one volume, with no name to hash.
        if (hook.route != null) return .fromRaw(0);
    }
    var buf: extern struct { len: u32, name: [60]u16 } = .{ .len = 0, .name = @splat(0) };
    const status = ntQueryInfo(handle, std.mem.asBytes(&buf), .VolumeName);
    switch (status) {
        .SUCCESS, .BUFFER_OVERFLOW => {},
        .ACCESS_DENIED => return error.AccessDenied,
        // A filesystem that will not say: one name for all of them, so the
        // serial alone decides, as before the name was asked.
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_IMPLEMENTED, .NOT_SUPPORTED => return .fromRaw(0),
        else => return statFailureNt(status),
    }
    const chars = @min(buf.len / 2, buf.name.len);
    return .fromRaw(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(buf.name[0..chars])));
}

test "on Windows a directory is opened with the right to add a file only for a flush" {
    if (!is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    const root = tmp.dir.handle;
    const opened = [_]Handle{
        try openDirWindows(io, root, "sub", true),
        try openDirWindows(io, root, "sub", false),
        try openDirNoFollow(io, root, "sub"),
    };
    defer for (opened) |handle| release(io, handle);
    for (opened, [_]bool{ true, false, false }) |handle, adds| {
        var granted: windows.FILE.ACCESS_INFORMATION = .{ .AccessFlags = .{} };
        try std.testing.expectEqual(windows.NTSTATUS.SUCCESS, ntQueryInfo(handle, std.mem.asBytes(&granted), .Access));
        try std.testing.expectEqual(adds, granted.AccessFlags.SPECIFIC.FILE_DIRECTORY.ADD_FILE);
    }
}

test "blocking hook captures Darwin errno before leaving its worker" {
    if (!is_darwin) return error.SkipZigTest;
    const testing = std.testing;
    const test_seam = @import("airlock.testing");
    const Adapter = struct {
        fn work(job: *Blocking.Job) void {
            job.execute();
        }

        fn run(_: *Blocking, io: Io, job: *Blocking.Job) Io.Cancelable!void {
            try io.checkCancel();
            const worker = std.Thread.spawn(.{}, work, .{job}) catch @panic("test worker unavailable");
            worker.join();
            // Deliberately leave a different errno on the calling thread.
            std.c._errno().* = @backingInt(posix.E.NOSPC);
        }
    };
    const h = try test_seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    var adapter: Blocking = .{ .run = Adapter.run };
    const code = try retryingSync(h.io(), &adapter, .sync_full, null, -1, .full, darwinFcntl, .{ @as(posix.fd_t, -1), darwin_full_fsync });
    try testing.expectEqual(posix.E.BADF, code);
    try testing.expectEqual(1, h.syncs());
}

/// This process's id, as a lock's holder file names it.
pub fn processId() u32 {
    if (native_os == .windows) return std.os.windows.GetCurrentProcessId();
    return @bitCast(std.posix.system.getpid()); // safe: a process id is positive, so its bits are the same number unsigned
}

/// What a clone came to: made, or refused by a filesystem (or a pair of
/// them, or a kind of file) that cannot clone. A refusal changed nothing.
pub const Cloned = enum { cloned, refused };

/// A clone that failed for a reason other than a refusal.
pub const CloneError = OpenFileError || Io.Cancelable;

/// `dst`, an empty file, becomes a copy-on-write clone of `src`, whole: Linux
/// `FICLONE`, Windows' block cloning on ReFS. Elsewhere, and through a route,
/// refused.
pub fn cloneInto(io: Io, dst: Handle, src: Handle) CloneError!Cloned {
    if (is_windows) return cloneIntoWindows(io, dst, src);
    if (!is_linux) return .refused;
    const e = switch (try retrying(io, .clone, null, linux.ioctl, .{ dst, ficlone, @as(usize, @bitCast(@as(isize, src))) })) { // safe: a descriptor is a non-negative int
        .code => |c| c,
        .route => return .refused,
    };
    return cloneOutcome(e);
}

/// Windows clones only on one volume that counts references to blocks (ReFS, a
/// Dev Drive), and a file whose sectors are checked, or whose holes are kept, only
/// into one that is the same.
fn cloneIntoWindows(io: Io, dst: windows.HANDLE, src: windows.HANDLE) CloneError!Cloned {
    const status = switch (try retryingNt(io, .clone, null, ntCloneInto, .{ dst, src })) {
        .code => |c| c,
        .route => return .refused,
    };
    if (status == .SUCCESS) return .cloned;
    // Empty again, for the copy, which would keep a length it does not reach.
    const emptied = ntSetEnd(dst, 0);
    if (emptied != .SUCCESS) return if (isDeviceFailureNt(emptied)) error.InputOutput else windows.unexpectedStatus(emptied);
    if (status == .DISK_FULL) return error.NoSpaceLeft;
    return if (isDeviceFailureNt(status)) error.InputOutput else .refused;
}

/// `FILE_SUPPORTS_BLOCK_REFCOUNTING`, of a volume's attributes.
const windows_block_refcounting: u32 = 0x08000000;
const fsctl_set_sparse: windows.CTL_CODE = .{ .DeviceType = .FILE_SYSTEM, .Function = 49, .Method = .BUFFERED, .Access = .SPECIAL };
const fsctl_duplicate_extents: windows.CTL_CODE = .{ .DeviceType = .FILE_SYSTEM, .Function = 209, .Method = .BUFFERED, .Access = .{ .WRITE = true } };

/// `DUPLICATE_EXTENTS_DATA`.
const DuplicateExtents = extern struct {
    FileHandle: windows.HANDLE,
    SourceFileOffset: i64,
    TargetFileOffset: i64,
    ByteCount: i64,
};

/// Every request a clone is made of. `dst` is a handle of airlock's own, whose
/// requests end before they return; `src`, the caller's, is only asked about.
fn ntCloneInto(dst: windows.HANDLE, src: windows.HANDLE) windows.NTSTATUS {
    var volume: extern struct { attributes: u32, max_component: i32, name_bytes: u32, name: [32]u16 } = .{ .attributes = 0, .max_component = 0, .name_bytes = 0, .name = @splat(0) };
    switch (ntQueryVolumeClass(src, std.mem.asBytes(&volume), .Attribute)) {
        .SUCCESS, .BUFFER_OVERFLOW => {},
        else => |s| return s,
    }
    if (volume.attributes & windows_block_refcounting == 0) return .NOT_SUPPORTED;
    var from_id: FileIdInformation = std.mem.zeroes(FileIdInformation);
    var to_id: FileIdInformation = std.mem.zeroes(FileIdInformation);
    if (ntQueryInfo(src, std.mem.asBytes(&from_id), .Id) != .SUCCESS or ntQueryInfo(dst, std.mem.asBytes(&to_id), .Id) != .SUCCESS) return .NOT_SUPPORTED;
    if (from_id.VolumeSerialNumber != to_id.VolumeSerialNumber) return .NOT_SAME_DEVICE;
    const from = basicInformation(src) orelse return .NOT_SUPPORTED;
    const to = basicInformation(dst) orelse return .NOT_SUPPORTED;
    if (from.FileAttributes.INTEGRITY_STREAM != to.FileAttributes.INTEGRITY_STREAM) return .NOT_SUPPORTED;
    var units: FullSizeInformation = std.mem.zeroes(FullSizeInformation);
    var length: windows.FILE.STANDARD_INFORMATION = std.mem.zeroes(windows.FILE.STANDARD_INFORMATION);
    const unit_status = ntQueryVolumeClass(src, std.mem.asBytes(&units), .FullSize);
    if (unit_status != .SUCCESS) return unit_status;
    const length_status = ntQueryInfo(src, std.mem.asBytes(&length), .Standard);
    if (length_status != .SUCCESS) return length_status;
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    if (from.FileAttributes.SPARSE_FILE and !to.FileAttributes.SPARSE_FILE) {
        const sparse = windows.ntdll.NtFsControlFile(dst, null, null, null, &iosb, fsctl_set_sparse, null, 0, null, 0);
        if (sparse != .SUCCESS) return sparse;
    }
    const ended = ntSetEnd(dst, length.EndOfFile);
    if (ended != .SUCCESS) return ended;
    var pieces = ClonePieces.init(length.EndOfFile, @as(u64, units.SectorsPerAllocationUnit) * units.BytesPerSector) orelse return .NOT_SUPPORTED;
    while (pieces.next()) |piece| {
        const request: DuplicateExtents = .{ .FileHandle = src, .SourceFileOffset = piece.offset, .TargetFileOffset = piece.offset, .ByteCount = piece.len };
        const cloned = windows.ntdll.NtFsControlFile(dst, null, null, null, &iosb, fsctl_duplicate_extents, &request, @sizeOf(DuplicateExtents), null, 0);
        if (cloned != .SUCCESS) return cloned;
    }
    return .SUCCESS;
}

fn ntSetEnd(handle: windows.HANDLE, len: i64) windows.NTSTATUS {
    var info: windows.FILE.END_OF_FILE_INFORMATION = .{ .EndOfFile = len };
    return ntSetInfo(handle, std.mem.asBytes(&info), .EndOfFile);
}

/// The ranges a file is cloned in: whole clusters, less than 4 GiB each, as the
/// request takes them. The last ends with the cluster the file ends in.
const ClonePieces = struct {
    at: i64 = 0,
    end: i64,
    most: i64,

    const Piece = struct { offset: i64, len: i64 };

    /// Null for a length or a cluster no file system has.
    fn init(len: i64, cluster: u64) ?ClonePieces {
        const limit = 1 << 32;
        if (len < 0 or cluster == 0 or cluster >= limit or !std.math.isPowerOfTwo(cluster)) return null;
        const unit: i64 = @intCast(cluster); // safe: below 4 GiB
        const rounded = std.math.add(i64, len, unit - 1) catch return null;
        return .{ .end = rounded - @mod(rounded, unit), .most = limit - unit };
    }

    fn next(p: *ClonePieces) ?Piece {
        if (p.at == p.end) return null;
        const len = @min(p.most, p.end - p.at);
        defer p.at += len;
        return .{ .offset = p.at, .len = len };
    }
};

test "a clone's pieces cover the file in whole clusters, each below 4 GiB" {
    const gib = 1 << 30;
    for ([_]i64{ 0, 1, 4095, 4096, 4097, 4 * gib - 1, 4 * gib, 9 * gib + 5 }) |len| {
        for ([_]u64{ 512, 4096, 65536 }) |cluster| {
            const unit: i64 = @intCast(cluster); // safe: a literal above
            var pieces = ClonePieces.init(len, cluster).?;
            var at: i64 = 0;
            while (pieces.next()) |piece| {
                try std.testing.expectEqual(at, piece.offset);
                try std.testing.expect(piece.len > 0 and piece.len < 4 * gib);
                try std.testing.expectEqual(0, @mod(piece.len, unit));
                at += piece.len;
            }
            try std.testing.expect(at >= len and at - len < unit);
        }
    }
    for ([_]u64{ 0, 4095, 1 << 32 }) |cluster| try std.testing.expectEqual(null, ClonePieces.init(1, cluster));
    try std.testing.expectEqual(null, ClonePieces.init(-1, 4096));
    try std.testing.expectEqual(null, ClonePieces.init(std.math.maxInt(i64), 4096));
}

/// `_IOW(0x94, 9, int)`.
const ficlone: u32 = 0x40049409;

/// Darwin `fclonefileat`: `name` in `dir`, which must not exist, made a
/// copy-on-write clone of `src`, without following a link or copying its
/// owner. Elsewhere, and through a route, refused.
pub fn cloneAt(io: Io, src: Handle, dir: Handle, name: []const u8) CloneError!Cloned {
    if (!is_darwin) return .refused;
    const path = try posixPath(name);
    const e = switch (try retrying(io, .clone, name, fclonefileat, .{ src, dir, &path, clone_nofollow | clone_noownercopy })) {
        .code => |c| c,
        .route => return .refused,
    };
    return cloneOutcome(e);
}

fn msyncRaw(address: [*]const u8, len: usize) if (is_linux) usize else c_int {
    if (is_linux) return linux.msync(address, len, linux.MSF.SYNC);
    return std.c.msync(@ptrCast(@alignCast(address)), len, std.c.MSF.SYNC); // msync takes a page-aligned address, and writeMapped is handed whole pages
}

fn ntFlushVirtual(address: [*]const u8, len: usize) windows.NTSTATUS {
    var base: ?*anyopaque = @constCast(address); // NtFlushVirtualMemory takes the base as an in-out pointer and writes back only the page it rounded to; the memory is read, never written
    var size = len;
    var iosb: windows.IO_STATUS_BLOCK = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    return NtFlushVirtualMemory(windows.GetCurrentProcess(), &base, &size, &iosb);
}

// ntdll's NtFlushVirtualMemory, which kernel32's FlushViewOfFile calls, declared as ntdll exports it, called only from this file
extern "ntdll" fn NtFlushVirtualMemory(
    ProcessHandle: windows.HANDLE,
    BaseAddress: *?*anyopaque,
    RegionSize: *usize,
    IoStatusBlock: *windows.IO_STATUS_BLOCK,
) callconv(.winapi) windows.NTSTATUS;

/// Writes the mapped pages of `memory` (page-aligned, inside one mapping)
/// back to their file: `msync(MS_SYNC)`, which on Linux is the data sync of
/// the range and elsewhere puts the pages in the file; Windows
/// `NtFlushVirtualMemory`, which starts their write and waits for no
/// device. Never retried after a failure, as no sync is.
pub fn writeMapped(io: Io, blocking: ?*Blocking, memory: []const u8, path: ?[]const u8) Io.File.SyncError!void {
    if (memory.len == 0) return;
    const f = if (is_windows) ntFlushVirtual else msyncRaw;
    const code = while (true) {
        try io.checkCancel();
        const c = switch (try decide(io, .write_mapped, path)) {
            .system => try syncCall(io, blocking, f, .{ memory.ptr, memory.len }),
            .code => |c| c,
            // A simulated disk maps nothing: the file's sync carries the bytes.
            .route => return,
        };
        if (c != interrupted) break c;
    };
    if (is_windows) return switch (code) {
        // FlushViewOfFile's own reading: nothing of the range was dirty.
        .SUCCESS, .NOT_MAPPED_DATA => {},
        else => ntSyncFailure(code),
    };
    return switch (code) {
        .SUCCESS => {},
        else => syncFailure(code),
    };
}

const clone_nofollow: u32 = 0x0001;
const clone_noownercopy: u32 = 0x0002;

// libc's fclonefileat, declared as the system documents it, called only from this file
extern "c" fn fclonefileat(srcfd: c_int, dst_dirfd: c_int, dst: [*:0]const u8, flags: u32) c_int;

fn cloneOutcome(e: posix.E) CloneError!Cloned {
    if (e == .SUCCESS) return .cloned;
    // The codes that say the filesystem cannot be asked: no clones there,
    // two filesystems, a kind of file or a range it does not clone, no such
    // request.
    const refusals = [_][]const u8{ "OPNOTSUPP", "NOTSUP", "XDEV", "INVAL", "NOTTY", "NOSYS" };
    inline for (refusals) |name| {
        if (@hasField(posix.E, name) and e == @field(posix.E, name)) return .refused;
    }
    return openFileFailure(e);
}

test "fstatfs64 is told the size of the kernel's own struct" {
    const Case = struct { std.Target.Cpu.Arch, usize };
    // As the kernel's asm/statfs.h lays it out for each.
    for ([_]Case{ .{ .x86, 84 }, .{ .arm, 84 }, .{ .riscv32, 88 }, .{ .powerpc, 88 }, .{ .mipsel, 96 } }) |case| {
        try std.testing.expectEqual(case[1], linuxStatfs64Size(case[0]));
    }
}

test "a mount key is the field the mount table prints for it" {
    var buffer: [MountKey.max_field]u8 = undefined;
    try std.testing.expectEqualStrings("29", (MountKey{ .id = 29 }).field(&buffer));
    try std.testing.expectEqualStrings("18446744073709551615", (MountKey{ .id = std.math.maxInt(u64) }).field(&buffer));
    try std.testing.expectEqualStrings("8:1", (MountKey{ .device = .{ .major = 8, .minor = 1 } }).field(&buffer));
    try std.testing.expectEqualStrings("4294967295:4294967295", (MountKey{ .device = .{ .major = std.math.maxInt(u32), .minor = std.math.maxInt(u32) } }).field(&buffer));
}
