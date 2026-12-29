//! Every crash of each operation, inside a `Sim`: airlock's calls routed
//! onto its simulated disk, a power loss at every step of the run, and
//! every state the disk could come back in after it. Each state is checked
//! for what the operation promises: a destination is old or new and never
//! torn; once the operation returned at `data`, it is new in every state;
//! a batch's fence holds whenever its renames do; a lock the run committed
//! is gone, and one a crash left is held, by a holder file that reads.
//!
//! The disk's rules are the platform's (`Sim.Fs`), checked against ext4,
//! xfs and btrfs by shakedown's crash replay; airlock's calls are the
//! platform's own, made one for one through the seam's route.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const airlock = @import("airlock.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;

const os = builtin.target.os.tag;
const is_tested_os = os == .linux or os.isDarwin() or os == .windows;

/// The operation a crash case runs.
pub const Kind = enum { replace, create_new, keep_existing, ordered, sync_file, rename, rename_preserve, remove, batch, batch_two_dirs, copy_batch, sym_link, make_path, make_path_again, copy, clone, lock, closed_locks, temp_dir, replace_owned, replace_linked, root_write, root_make_path };

/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

pub const Operation = struct {
    kind: Kind,
    plan: []const seam.Plan.Entry = &.{},
    barrier: bool = true,
    max_states: u32 = 512,
    h: ?*Seam = null,
    reached: airlock.Reached = .none,
    /// Whether the stopped run returned before its crash.
    returned: bool = false,
    /// Whether the run's own setup was done before its crash.
    ready: bool = false,

    fn dests(s: *const Operation) []const []const u8 {
        return switch (s.kind) {
            .batch, .copy_batch => &.{ "a", "b", "c" },
            .batch_two_dirs => &.{ "a", "sub/b", "sub/c" },
            .closed_locks => &.{ "a", "sub/b" },
            .rename, .rename_preserve => &.{"b"},
            else => &.{"a"},
        };
    }

    fn existedBefore(s: *const Operation) bool {
        return s.kind != .create_new and s.kind != .keep_existing and s.kind != .rename_preserve;
    }

    pub fn setUp(s: *Operation, sim: *shakedown.Sim) !void {
        const fs = sim.fs();
        try fs.mkdir("sub");
        if (s.existedBefore()) {
            for (s.dests()) |d| try fs.write(d, "old");
        }
        if (s.kind == .rename or s.kind == .rename_preserve or s.kind == .copy or s.kind == .clone or s.kind == .copy_batch) try fs.write("src", "new");
        // A source a writer is still appending to: the copy takes its first bytes.
        if (s.kind == .copy_batch) try fs.write("growing", "new, and more");
        s.h = try Seam.create(sim.allocator(), sim.io(), .{ .plan = s.plan, .trace = .off });
        s.reached = .none;
        s.returned = false;
        s.ready = s.kind != .sym_link and s.kind != .replace_linked and s.kind != .root_write and s.kind != .replace_owned;
    }

    pub fn tearDown(s: *Operation) void {
        if (s.h) |h| h.destroy();
        s.h = null;
    }

    pub fn run(s: *Operation, base: Io) !void {
        _ = base;
        const io = s.h.?.io();
        const dir = Io.Dir.cwd();
        if (s.kind == .sym_link or s.kind == .replace_linked or s.kind == .root_write) {
            // "a" is a link to "old-target"; the run points it at
            // "new-target". Reading through it says which. Set up durably,
            // so a crash after it finds both targets whole.
            _ = try airlock.writeFile(io, dir, "old-target", "old", .{});
            _ = try airlock.writeFile(io, dir, "new-target", "new", .{});
            try dir.deleteFile(io, "a");
            _ = try airlock.symLink(io, dir, "old-target", "a", .{});
            s.ready = true;
        }
        if (s.kind == .replace_owned) {
            // "a" is another user's, durably, before the run replaces it.
            const file = try dir.openFile(io, "a", .{ .mode = .read_write });
            defer file.close(io);
            try file.setOwner(io, 7, 8);
            _ = try airlock.syncFile(io, file, .{ .level = .full });
            s.ready = true;
        }
        const commit: airlock.Pending.CommitOptions = .{ .barrier = s.barrier };
        switch (s.kind) {
            .replace, .ordered, .create_new, .keep_existing => {
                var options = commit;
                options.publish = switch (s.kind) {
                    .create_new => .create_new,
                    .keep_existing => .keep_existing,
                    else => .replace,
                };
                options.level = if (s.kind == .ordered) .ordered else .data;
                const done = try airlock.writeFile(io, dir, "a", "new", .{ .commit = options });
                s.reached = done.reached;
            },
            .replace_linked => {
                var buffer: [64]u8 = undefined;
                s.reached = (try airlock.writeFile(io, dir, "a", "new", .{ .create = .{ .links = .{ .follow = &buffer } }, .commit = commit })).reached;
            },
            .root_write => {
                const root: airlock.Root = .of(dir);
                s.reached = (try root.writeFile(io, .init("a"), "new", .{ .create = .{ .links = .{ .follow = &.{} } }, .commit = commit })).reached;
            },
            .root_make_path => {
                const root: airlock.Root = .of(dir);
                s.reached = (try root.makePath(io, .init("sub/x/y"), .{ .sync = .{ .barrier = s.barrier } })).reached;
            },
            .replace_owned => {
                const done = try airlock.writeFile(io, dir, "a", "new", .{ .create = .{ .owner = .keep }, .commit = .{ .level = .full, .barrier = s.barrier } });
                s.reached = done.reached;
            },
            .sync_file => {
                const file = try dir.openFile(io, "a", .{ .mode = .read_write });
                defer file.close(io);
                try file.writePositionalAll(io, "new", 0);
                s.reached = try airlock.syncFile(io, file, .{ .barrier = s.barrier });
            },
            .rename => s.reached = try airlock.rename(io, dir, "src", dir, "b", .{}),
            .rename_preserve => s.reached = try airlock.renamePreserve(io, dir, "src", dir, "b", .{}),
            .remove => s.reached = try airlock.remove(io, dir, "a", .{}),
            .sym_link => s.reached = try airlock.symLink(io, dir, "new-target", "a", .{}),
            .make_path => s.reached = (try airlock.makePath(io, dir, "sub/x/y", .{})).reached,
            .make_path_again => {
                // A process that stopped at the sync the plan fails: the
                // directories it made are there, the last one's name in
                // memory only.
                try testing.expectError(error.PublishedNotDurable, airlock.makePath(io, dir, "x/y/z", .{}));
                s.h.?.setPlan(&.{});
                s.reached = (try airlock.makePath(io, dir, "x/y/z", .{ .sync_existing = true })).reached;
                try testing.expect(s.reached.atLeast(.data));
            },
            .batch, .batch_two_dirs, .copy_batch => try s.runBatch(io),
            // A clone where the disk makes one, else the copy it falls to.
            .copy, .clone => {
                const how: airlock.Clone = if (s.kind == .copy) .never else .auto;
                s.reached = (try airlock.copyFile(io, dir, "src", dir, "a", .{ .clone = how, .commit = commit })).committed.reached;
            },
            .lock => {
                var lock = try airlock.lock(io, dir, "a", .{ .holder = .pid_file });
                defer lock.release(io);
                try lock.file().writePositionalAll(io, "new", 0);
                s.reached = (try lock.commit(io, commit)).reached;
            },
            .closed_locks => {
                var locks: [2]airlock.Lock = undefined;
                var count: usize = 0;
                defer for (locks[0..count]) |*lock| lock.release(io);
                for (s.dests()) |d| {
                    locks[count] = try airlock.lock(io, dir, d, .{});
                    count += 1;
                    const lock = &locks[count - 1];
                    try lock.file().writePositionalAll(io, "new", 0);
                    _ = try lock.close(io, .{ .level = .ordered, .barrier = s.barrier });
                }
                var reached: airlock.Reached = .full;
                for (&locks) |*lock| reached = .min(reached, (try lock.commit(io, commit)).reached);
                s.reached = reached;
            },
            // Nothing is promised of the folder: only that no crash of it
            // touches what is beside it.
            .temp_dir => {
                var t = try airlock.tempDir(io, dir, .{ .prefix = "scratch-" });
                defer t.deinit(io);
                try t.dir().createDir(io, "x", .default_dir);
                try t.dir().writeFile(io, .{ .sub_path = "x/f", .data = "new" });
                try t.remove(io);
            },
        }
        s.returned = true;
    }

    fn runBatch(s: *Operation, io: Io) !void {
        var pendings: [3]airlock.Pending = undefined;
        var count: usize = 0;
        defer for (pendings[0..count]) |*p| p.discard(io);
        const dir = Io.Dir.cwd();
        for (s.dests(), 0..) |d, i| {
            pendings[count] = try airlock.create(io, dir, d, .{});
            count += 1;
            const p = &pendings[count - 1];
            if (s.kind != .copy_batch) {
                try p.file().writePositionalAll(io, "new", 0);
                continue;
            }
            // A clone where the disk makes one, the bytes, a prefix.
            const from = try dir.openFile(io, if (i == 2) "growing" else "src", .{});
            defer from.close(io);
            const options: airlock.CopyFromOptions = switch (i) {
                0 => .{},
                1 => .{ .clone = .never },
                else => .{ .limit = 3 },
            };
            _ = try p.copyFrom(io, from, options);
        }
        var slots: [8]airlock.Batch.Slot = undefined;
        var batch: airlock.Batch = .init(&slots);
        defer batch.reset(io);
        batch.addPending(io, &pendings[0], .replace);
        batch.addPending(io, &pendings[1], .replace);
        batch.fence();
        batch.addPending(io, &pendings[2], .replace);
        batch.addDir(dir);
        s.reached = try batch.commit(io, .{ .parallel = 1, .barrier = s.barrier });
    }

    /// What a program does after the crash: removes the temps it left,
    /// through a seam over the recovery's own simulation.
    pub fn recover(s: *Operation, io: Io, gpa: std.mem.Allocator) !void {
        _ = s;
        const h = try Seam.create(gpa, io, .{ .trace = .off });
        defer h.destroy();
        for ([_][]const u8{ ".", "sub" }) |path| {
            var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            // A temp just made too, where the system set its clock back since.
            _ = try airlock.pruneTemps(h.io(), dir, ".", .{ .older_than = .fromSeconds(-60) });
        }
    }

    /// What the disk came back with, against what the run promised.
    pub fn check(s: *Operation, io: Io, gpa: std.mem.Allocator) !void {
        try expectNoTemps(io);
        if (!s.ready) return;
        const durable = s.returned and s.reached.atLeast(.data);
        const cwd = Io.Dir.cwd();
        if (s.kind == .lock or s.kind == .closed_locks) for (s.dests()) |d| try checkLock(io, gpa, d, durable);
        if (s.kind == .rename_preserve) try expectOneName(io);
        if (s.kind == .replace_owned and s.returned and s.reached.atLeast(.full)) try expectOwner(io, gpa, "a", 7, 8);
        switch (s.kind) {
            .sync_file => if (durable) try expectContents(io, "a", "new"),
            .temp_dir => try expectContents(io, "a", "old"),
            .remove => if (durable) try testing.expectError(error.FileNotFound, cwd.statFile(io, "a", .{})),
            .make_path, .root_make_path => if (durable) (try cwd.openDir(io, "sub/x/y", .{})).close(io),
            .make_path_again => if (durable) (try cwd.openDir(io, "x/y/z", .{})).close(io),
            else => {
                var news: [3]bool = @splat(false);
                for (s.dests(), 0..) |d, i| {
                    var buffer: [16]u8 = undefined;
                    const got = cwd.readFile(io, d, &buffer) catch |err| switch (err) {
                        error.FileNotFound => {
                            // A destination that existed before the run
                            // never goes missing.
                            if (s.existedBefore()) return error.LostDestination;
                            if (durable and s.kind != .keep_existing) return error.MissingDestination;
                            continue;
                        },
                        else => |e| return e,
                    };
                    news[i] = std.mem.eql(u8, got, "new");
                    if (!news[i] and !std.mem.eql(u8, got, "old")) return error.TornDestination;
                    if (durable and !news[i] and s.kind != .keep_existing) return error.NotDurable;
                }
                // The fence: the rename after it is never seen without
                // both before it.
                if ((s.kind == .batch or s.kind == .batch_two_dirs or s.kind == .copy_batch) and news[2] and !(news[0] and news[1])) return error.FenceBroken;
            },
        }
    }
};

/// A committed lock is gone; one a crash left stays, as git leaves it
/// (airlock never removes a lock it did not take): it reads as held,
/// whatever its holder file came back as, and no second lock is taken.
fn checkLock(io: Io, gpa: std.mem.Allocator, path: []const u8, committed: bool) !void {
    const cwd = Io.Dir.cwd();
    // airlock's own calls onto the recovered disk, as `recover` makes them.
    const h = try Seam.create(gpa, io, .{ .trace = .off });
    defer h.destroy();
    const held = try airlock.lockHolder(h.io(), cwd, path) orelse return;
    if (committed) return error.LockLeft;
    if (held.pid) |pid| try testing.expect(pid != 0);
    try testing.expectError(error.LockHeld, airlock.lock(h.io(), cwd, path, .{}));
}

/// No temp survives the recovery's prune.
fn expectNoTemps(io: Io) !void {
    for ([_][]const u8{ ".", "sub" }) |path| {
        var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, ".")) return error.TempLeft;
        }
    }
}

/// The file renamed is whole under its old name or its new one, never
/// under neither and never under both.
fn expectOneName(io: Io) !void {
    var found: usize = 0;
    for ([_][]const u8{ "src", "b" }) |name| {
        var buffer: [16]u8 = undefined;
        const got = Io.Dir.cwd().readFile(io, name, &buffer) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        try testing.expectEqualStrings("new", got);
        found += 1;
    }
    try testing.expectEqual(@as(usize, 1), found);
}

/// The owner is metadata: durable once a commit at `full` returned.
fn expectOwner(io: Io, gpa: std.mem.Allocator, name: []const u8, uid: u32, gid: u32) !void {
    const h = try Seam.create(gpa, io, .{ .trace = .off });
    defer h.destroy();
    const stat = try airlock.stat(h.io(), Io.Dir.cwd(), name, .{});
    try testing.expectEqual(uid, stat.uid);
    try testing.expectEqual(gid, stat.gid);
}

fn expectContents(io: Io, name: []const u8, expected: []const u8) !void {
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings(expected, try Io.Dir.cwd().readFile(io, name, &buffer));
}

fn everyCrash(ctx: *Operation) !void {
    if (!is_tested_os) return error.SkipZigTest;
    const steps = (try sweep(ctx, .{})).steps;
    // The point after the return again, alone. A sweep recovers a state once,
    // where it first meets it, and there the run had promised nothing yet:
    // what is a broken promise only once the call has returned is judged here.
    _ = try sweep(ctx, .{ .index = @intCast(steps), .count = @intCast(steps + 1) });
    try testing.expect(ctx.returned);
}

fn sweep(ctx: *Operation, shard: shakedown.EveryCrashOptions.Shard) !shakedown.EveryFaultReport {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const result = shakedown.everyCrash(testing.allocator, ctx, .{
        .sim = .{ .fs = .{ .names = names }, .watchdog = null },
        .max_states = ctx.max_states,
        .diagnostics = &report,
        .shard = shard,
    });
    const done = result catch |err| {
        if (report.failure) |f| {
            std.debug.print("every crash {t}: {t} at {any}\n{s}\n", .{ ctx.kind, f.err, f.injected, f.trace });
        }
        return err;
    };
    // Every state of every point was tried.
    try testing.expectEqual(@as(u64, 0), done.bounded);
    return done;
}

fn crashes(kind: Kind) !void {
    var ctx: Operation = .{ .kind = kind };
    try everyCrash(&ctx);
}

test "every crash: replace at data" {
    try crashes(.replace);
}

test "every crash: replace at ordered" {
    try crashes(.ordered);
}

test "every crash: a replace at full that keeps the owner" {
    if (os == .windows) return error.SkipZigTest;
    try crashes(.replace_owned);
}

test "every crash: create_new" {
    try crashes(.create_new);
}

test "every crash: keep_existing" {
    try crashes(.keep_existing);
}

test "every crash: syncFile" {
    try crashes(.sync_file);
}

test "every crash: rename" {
    try crashes(.rename);
}

test "every crash: a rename that preserves" {
    try crashes(.rename_preserve);
}

test "every crash: remove" {
    try crashes(.remove);
}

test "every crash: a batch of three with a fence" {
    try crashes(.batch);
}

test "every crash: a batch over two directories" {
    try crashes(.batch_two_dirs);
}

test "every crash: a symbolic link swap" {
    if (os == .windows) return error.SkipZigTest;
    try crashes(.sym_link);
}

test "every crash: a replace of what a symbolic link leads to" {
    if (os == .windows) return error.SkipZigTest;
    try crashes(.replace_linked);
}

test "every crash: a replace and a new path beneath a root" {
    if (os == .windows) return error.SkipZigTest;
    try crashes(.root_write);
    try crashes(.root_make_path);
}

test "every crash: copyFile, the bytes copied" {
    try crashes(.copy);
}

test "every crash: copyFile, a clone where the disk makes one" {
    try crashes(.clone);
}

test "every crash: copies filled by copyFrom, made durable by one batch" {
    try crashes(.copy_batch);
}

test "every crash: a lock committed" {
    try crashes(.lock);
}

test "every crash: two locks closed, then committed one after the other" {
    var ctx: Operation = .{ .kind = .closed_locks, .max_states = 4096 };
    try everyCrash(&ctx);
}

test "every crash: a temporary folder, which touches nothing beside it" {
    try crashes(.temp_dir);
}

test "every crash: makePath" {
    try crashes(.make_path);
}

test "every crash: makePath over what a process that died before a sync had made" {
    const io_error: seam.Code = if (os == .windows) .IO_DEVICE_ERROR else .IO;
    for (1..4) |stopped_at| {
        const plan = [_]seam.Plan.Entry{seam.fail(.sync_dir, @intCast(stopped_at), io_error)};
        var ctx: Operation = .{ .kind = .make_path_again, .plan = &plan };
        try everyCrash(&ctx);
    }
}

test "every crash: Darwin with barrier off, a full flush on the file and the directory" {
    if (!os.isDarwin()) return error.SkipZigTest;
    var ctx: Operation = .{ .kind = .replace, .barrier = false };
    try everyCrash(&ctx);
}

test "every crash: a refused directory sync reports ordered, and keeps it" {
    // The directory's sync refused: the name may be lost, the data never torn.
    const refused: seam.Code = if (os == .windows) .NOT_SUPPORTED else if (os.isDarwin()) .NOTTY else .INVAL;
    const plan = [_]seam.Plan.Entry{seam.always(.sync_dir, refused)};
    var ctx: Operation = .{ .kind = .replace, .plan = &plan };
    try everyCrash(&ctx);
}
