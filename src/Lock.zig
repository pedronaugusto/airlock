//! git's lock-file protocol (`lockfile.c`) on `Temp.suffix`: `<path>.lock`,
//! created exclusively and waited for with git's backoff, optionally named by
//! a holder file (`core.lockfilePid`'s `<path>~pid.lock`), and ended by a
//! commit that replaces `<path>` with what was written to the lock, or by a
//! release that leaves `<path>` as it was. Between its last write and its
//! end a lock may be closed: its bytes synced and its descriptors let go, so
//! a program holds as many as it likes. A lock this process did not take
//! is never removed: `heldBy` says what it names, and whether that holder
//! still runs is the caller's to ask (pids are reused, and a lock on a
//! network filesystem may be another host's).
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const Io = std.Io;
const Pending = @import("Pending.zig");
const Staged = @import("Staged.zig");
const sys = @import("sys.zig");
const pid = @import("pid.zig");
const diagnostics_mod = @import("diagnostics.zig");
const level = @import("level.zig");

const Lock = @This();

/// Private: the lock file, which is also the new contents of `<path>`.
pending: Pending,
/// Whether the holder file beside the lock is as `Options.holder` asked.
holder: Marked,

/// What a lock does when it is taken.
pub const Contention = union(enum) {
    /// `error.LockHeld` at once.
    fail,
    /// Try again with git's backoff (`lock_file_timeout`): the attempt
    /// number squared in milliseconds, capped at a thousand, each wait a
    /// quarter either way at random, for up to this long in all, counted in
    /// whole milliseconds as git counts it. Each wait is a cancellation
    /// point.
    wait: Io.Duration,
};

/// Whether a lock names the process holding it.
pub const Holder = enum {
    /// No holder file; one a crash left is removed.
    none,
    /// git's `core.lockfilePid`: `<path>~pid.lock` says `pid <n>` while the
    /// lock is held, byte for byte as git writes it, and goes with the lock.
    pid_file,
};

/// How a lock is taken: whether to wait for one that is held, what it says
/// of its holder, and what the new file is given.
pub const Options = struct {
    contention: Contention = .fail,
    holder: Holder = .none,
    /// The lock's permissions, and so the new file's.
    mode: Pending.Mode = .default,
    /// Open the lock for reading as well.
    read: bool = false,
    /// Filled in with `left` when the lock cannot remove a name it made:
    /// the lock file itself (which then still holds the lock) or its holder
    /// file. Borrowed until the lock ends.
    diagnostics: ?*diagnostics_mod.Diagnostics = null,
};

/// Taking a lock failed.
pub const Error = Pending.CreateError || Io.Cancelable || error{
    /// `<path>.lock` is there: another writer holds it. It is never removed
    /// here; `heldBy` says what it names.
    LockHeld,
};

/// Whether the holder file beside a lock is as `Options.holder` asked. A
/// holder file is advisory, as git's: one that cannot be written or removed
/// never gives the lock up, and is said here for the caller to report, as git
/// warns.
pub const Marked = union(enum) {
    /// `Holder.none`, and no holder file beside the lock.
    none,
    /// `Holder.pid_file`, written: `<path>~pid.lock` names this process.
    recorded,
    /// The holder file is not as asked: it could not be written, or one a
    /// crash left could not be removed, and `heldBy` may name its process.
    not_recorded: HolderError,
};

/// Why a holder file is not as asked. Never `error.Canceled`, which `take`
/// returns, giving the lock up.
pub const HolderError = Io.File.OpenError || Io.File.WritePositionalError || Io.Dir.DeleteFileError || error{
    /// `<path>~pid.lock` would be longer than a name may be.
    NameTooLong,
};

/// What `close` can fail with.
pub const CloseError = Staged.CloseError || error{
    /// An earlier write or sync failed; only `release` is valid.
    Poisoned,
};

/// What `commit` can fail with.
pub const CommitError = Pending.CommitError || Staged.ReopenError;

/// Takes `<path>.lock` in `dir`. `path` and `dir` are borrowed until the lock
/// ends.
pub fn take(io: Io, dir: Io.Dir, path: []const u8, options: Options) Error!Lock {
    var lock: Lock = .{ .pending = try create(io, dir, path, options), .holder = .none };
    // The holder file too: a cancel may land once it is made.
    errdefer lock.release(io);
    lock.holder = try lock.mark(io, options.holder);
    // The holder file was written through the parent, which bound it here.
    return lock.move();
}

/// The lock at its new address, as `Pending.move` says.
pub fn move(l: *Lock) Lock {
    return .{ .pending = l.pending.move(), .holder = l.holder };
}

/// The lock, written to while it is held, as `Pending.file` says.
pub fn file(l: *Lock) Io.File {
    return l.pending.file();
}

/// A writer over the lock, as `Pending.writer` says.
pub fn writer(l: *Lock, io: Io, buffer: []u8) *Io.Writer {
    return l.pending.writer(io, buffer);
}

/// Ends the writing and keeps the lock: what `writer` holds is written, the
/// lock file synced at `options.level` and closed, and its directory with it.
/// git's `close_lock_file_gently`, with the sync git makes before it. The lock
/// is held on by its file alone, with no descriptor, until `commit` or
/// `release`. Returns what the sync reached, which the commit does not make
/// again: for a commit at `data`, `ordered` is enough here, as `commit` itself
/// orders the file and leaves the device's flush to the directory.
///
/// A write, sync or close that fails gives the lock up at once, its file
/// removed, and only `release` is valid after it. Any other failure, a
/// cancel among them, leaves the lock open as it was. Once, while the lock is
/// open: a call after that stops the program in every build.
pub fn close(l: *Lock, io: Io, options: level.SyncOptions) CloseError!level.Reached {
    if (l.pending.state() == .poisoned) return error.Poisoned;
    // The failed sync removed the lock. Its holder file goes after it, for
    // until the sync failed the lock was held: at worst it is that of a
    // process that took the lock in between, whose holder is then not named.
    errdefer if (l.pending.state() == .poisoned) l.unmark(io);
    return l.pending.staged.close(io, options);
}

/// Replaces `<path>` with what was written to the lock, at `options.level`,
/// as `Pending.commit` does: git's `commit_lock_file`. The lock ends.
///
/// A closed lock is looked for by its name first, in its directory, opened
/// again: `error.LockLost` when the file there is not the one `take` made,
/// which is left alone. A closed lock whose commit fails before the rename is
/// closed again, to commit once more or release. A lock never closed is not
/// asked about: its commit makes the calls `Pending.commit` makes and no
/// other.
pub fn commit(l: *Lock, io: Io, options: Pending.CommitOptions) CommitError!Pending.Committed {
    const staged = &l.pending.staged;
    try staged.reopen(io, options.busy_deadline);
    errdefer staged.letGo(io);
    // While the lock still holds the directory open: the commit closes it.
    if (l.isHeld()) l.unmark(io);
    return l.pending.commit(io, options);
}

/// Gives the lock up, `<path>` as it was: git's `rollback_lock_file`. Safe
/// after `commit`, so `defer lock.release(io)` is the shape. A closed lock is
/// removed only where its name still holds the file `take` made: another
/// writer's stays. One that cannot be asked about stays too, and
/// `Options.diagnostics` says why.
pub fn release(l: *Lock, io: Io) void {
    // As the removals themselves: a cancel that landed between them would
    // leave the lock behind.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    l.pending.staged.findToRemove(io);
    if (l.isHeld()) l.unmark(io);
    l.pending.discard(io);
}

/// Whether the lock file is still this lock's: neither ended nor given up by
/// a failed sync, after which what is at the holder file's name may be
/// another's.
fn isHeld(l: *const Lock) bool {
    return switch (l.pending.state()) {
        .open, .synced => true,
        .poisoned, .published, .kept, .discarded => false,
    };
}

const Span = aegis.units.Duration(.nanosecond, i96);

fn create(io: Io, dir: Io.Dir, path: []const u8, options: Options) Error!Pending {
    const deadline: Span = switch (options.contention) {
        .fail => .fromRaw(0),
        .wait => |d| .fromIoDuration(d, .exact),
    };
    var waited: Span = .fromRaw(0);
    var attempt: u32 = 0;
    while (true) {
        // What is told when the time runs out.
        const refused: Error = if (Pending.create(io, dir, path, .{ .temp = .{ .suffix = ".lock" }, .mode = options.mode, .read = options.read, .diagnostics = options.diagnostics })) |pending| {
            return pending;
        } else |err| switch (err) {
            // Windows keeps the name of a deleted file while another process
            // holds it open: a lock as good as held.
            error.PathAlreadyExists, error.Busy => error.LockHeld,
            // Windows reports a scanner holding the file between a write and
            // a rename as access denied: tried again, as git's own Windows
            // port does, and told as what it is when it stays, since the
            // directory may be one this user cannot write to. Elsewhere it
            // is final.
            error.AccessDenied, error.PermissionDenied => |e| if (builtin.target.os.tag == .windows) e else return e,
            else => |e| return e,
        };
        if (waited.compare(deadline) != .lt) return refused;
        var jitter: [2]u8 = undefined;
        io.random(&jitter);
        const delay = backoff(attempt, std.mem.readInt(u16, &jitter, .little));
        const step = aegis.units.Duration(.millisecond, i64).fromRaw(@intCast(delay)).convert(.nanosecond, i96, .exact); // safe: a backoff is at most 1249 ms
        try Io.Timeout.sleep(.{ .duration = .{ .raw = step.toIoDuration(), .clock = .awake } }, io);
        waited = waited.add(step) catch return refused;
        attempt +|= 1;
    }
}

/// git's backoff, from `lock_file_timeout`: the attempt number squared, in
/// milliseconds, capped at a thousand, and each wait between three quarters
/// and five quarters of that, so that two waiters do not retry in step.
/// `random` picks where.
pub fn backoff(attempt: u32, random: u16) u64 {
    // Past 32 the square is past the cap: held there, it cannot overflow.
    const n: u64 = @min(@as(u64, attempt) + 1, 32);
    const multiplier: u64 = @min(n * n, 1000);
    const spread: u64 = 750 + @as(u64, random % 500);
    return @max(1, spread * multiplier / 1000);
}

/// A holder file's name.
const HolderName = aegis.bounded.Array(u8, Staged.max_temp_name);

/// The holder file's name, `<base>~pid.lock`; null when it does not fit,
/// and no holder file can bear it.
fn holderName(base: []const u8) ?HolderName {
    var out: HolderName = .init;
    out.appendSlice(base) catch return null;
    out.appendSlice("~pid.lock") catch return null;
    return out;
}

/// A holder file's line, `pid <n>\n`, sized for the longest process id.
const holder_prefix = "pid ";
const HolderLine = [holder_prefix.len + std.fmt.count("{d}", .{std.math.maxInt(u32)}) + 1]u8;

/// The holder file's line for `id`, written into `text`, as git writes it.
fn holderLine(text: *HolderLine, id: u32) []const u8 {
    @memcpy(text[0..holder_prefix.len], holder_prefix);
    const digits = std.fmt.printInt(text[holder_prefix.len..], id, 10, .lower, .{});
    text[holder_prefix.len + digits] = '\n';
    return text[0 .. holder_prefix.len + digits + 1];
}

/// Writes the holder file, or removes one a crash left: while this lock is
/// held, any holder file beside it is this lock's to keep or drop. Only a
/// cancel is an error: anything else leaves the lock held, and is said.
fn mark(l: *Lock, io: Io, holder: Holder) Io.Cancelable!Marked {
    return l.markAs(io, holder) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        else => |e| .{ .not_recorded = e },
    };
}

fn markAs(l: *Lock, io: Io, holder: Holder) HolderError!Marked {
    const staged = &l.pending.staged;
    const holder_name = holderName(staged.baseName()) orelse switch (holder) {
        .none => return .none,
        .pid_file => return error.NameTooLong,
    };
    const name = holder_name.constItems();
    const parent = staged.parent.dir();
    // What is at the name goes, a link itself and never what it names, so
    // the file written below is one this lock made.
    parent.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    switch (holder) {
        .none => return .none,
        .pid_file => {
            const f = try parent.createFile(io, name, .{ .exclusive = true });
            defer f.close(io);
            var text: HolderLine = undefined;
            try f.writePositionalAll(io, holderLine(&text, sys.processId()), 0);
            return .recorded;
        },
    }
}

/// Removes the holder file as the lock ends, before the lock goes. One left
/// behind is harmless:
/// `heldBy` reads it only while `<path>.lock` is there, and the next lock
/// writes or removes it.
fn unmark(l: *Lock, io: Io) void {
    const staged = &l.pending.staged;
    const holder_name = holderName(staged.baseName()) orelse return;
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const place = staged.beside(&buffer, holder_name.constItems()) orelse return staged.leave(error.NameTooLong);
    // One left behind is read only beside a held lock, and the next lock
    // writes or removes it: told to the caller all the same. It goes
    // whatever the task is told: a cancel that landed here would be lost to
    // the commit or release after it, so it waits for their next
    // cancelation point.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // Longer than the lock's own path, which the system took.
    sys.stdTakes(place.path) catch return staged.leave(error.NameTooLong);
    place.dir.get().deleteFile(io, place.path) catch |err| staged.leave(sys.leftover(err));
}

/// What a held lock says of its holder.
pub const Held = struct {
    /// The process id its holder file names, read as git's `read_lock_pid`
    /// reads it; null when it has none, or one that names no process (see
    /// pid.zig: a sign other than `+`, past u32, 0, or a file past 32 bytes).
    pid: ?u32,
};

/// What `heldBy` fails with: the errors of asking what a name is.
pub const HeldByError = sys.StatPathError;

/// The holder of `<path>.lock` in `dir`, or null when the lock is not held.
/// git's `read_lock_pid`: `<path>~pid.lock`, `pid <n>`, as pid.zig reads it.
pub fn heldBy(io: Io, dir: Io.Dir, path: []const u8) HeldByError!?Held {
    var lock_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const lock_name = std.mem.print(&lock_buffer, "{s}.lock", .{path}) catch return error.NameTooLong;
    // Not `Dir.access`, which has no error for a name Windows has no file of (Zig 0.17).
    const taken = sys.exists(io, dir.handle, lock_name) catch |err| switch (err) {
        error.NotDir => return null,
        else => |e| return e,
    };
    if (!taken) return null;
    var pid_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const pid_name = std.mem.print(&pid_buffer, "{s}~pid.lock", .{path}) catch return error.NameTooLong;
    // One byte past git's longest, so a longer file is seen as one and names none.
    var contents: [pid.max_len + 1]u8 = undefined;
    // Longer than the lock's own path, which the system took: past what it takes there is no such file.
    sys.stdTakes(pid_name) catch return .{ .pid = null };
    const text = dir.readFile(io, pid_name, &contents) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // Missing or unreadable: the lock is held all the same.
        else => return .{ .pid = null },
    };
    const read = aegis.input.Untrusted([]const u8).init(text).parse({}, pid.parse) catch return .{ .pid = null };
    return .{ .pid = read.pid };
}

test "a holder line is git's, for the shortest and the longest process id" {
    var text: HolderLine = undefined;
    try std.testing.expectEqualStrings("pid 1\n", holderLine(&text, 1));
    try std.testing.expectEqualStrings("pid 4294967295\n", holderLine(&text, std.math.maxInt(u32)));
}
