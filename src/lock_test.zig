//! `lock`: git's lock-file protocol, its contention and backoff, the holder
//! file byte for byte as git writes and reads it, a lock closed and ended by
//! its name, and `Temp.suffix` under it.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const aegis = @import("aegis");
const airlock = @import("airlock.zig");
const sys = @import("sys.zig");
const seam = @import("airlock.testing");

const is_windows = builtin.target.os.tag == .windows;

fn contents(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8) ?[]const u8 {
    return dir.readFile(io, path, buffer) catch null;
}

test "a lock is committed as the new file, and leaves nothing beside it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/main", .data = "old\n" });
    var lock = try airlock.lock(io, tmp.dir, "refs/heads/main", .{ .holder = .pid_file });
    defer lock.release(io);
    var buffer: [64]u8 = undefined;
    // git's names: `<path>.lock`, and `<path>~pid.lock` beside it.
    try testing.expect(contents(io, tmp.dir, "refs/heads/main.lock", &buffer) != null);
    try testing.expect(contents(io, tmp.dir, "refs/heads/main~pid.lock", &buffer) != null);
    try lock.file().writePositionalAll(io, "new\n", 0);
    _ = try lock.commit(io, .{ .level = .data });
    try testing.expectEqualStrings("new\n", contents(io, tmp.dir, "refs/heads/main", &buffer).?);
    try testing.expect(contents(io, tmp.dir, "refs/heads/main.lock", &buffer) == null);
    try testing.expect(contents(io, tmp.dir, "refs/heads/main~pid.lock", &buffer) == null);
}

test "a released lock leaves the file as it was" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "old\n" });
    var lock = try airlock.lock(io, tmp.dir, "config", .{});
    try lock.file().writePositionalAll(io, "half", 0);
    lock.release(io);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("old\n", contents(io, tmp.dir, "config", &buffer).?);
    try testing.expect(contents(io, tmp.dir, "config.lock", &buffer) == null);
}

test "three hundred closed locks hold no descriptor, and each is committed or released by its name" {
    if (is_windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const count = 300;
    const dirs = 10;
    var names: [count][16]u8 = undefined;
    var paths: [count][]const u8 = undefined;
    var locks: [count]airlock.Lock = undefined;
    var taken: usize = 0;
    defer for (locks[0..taken]) |*lock| lock.release(io);
    const before = seam.openDescriptors();
    for (&locks, &names, &paths, 0..) |*lock, *name, *path, i| {
        path.* = std.mem.print(name, "d{d}/r{d}", .{ i % dirs, i }) catch unreachable; // unreachable: 16 bytes hold the name
        if (i < dirs) try tmp.dir.createDirPath(io, path.*[0..2]);
        lock.* = try airlock.lock(io, tmp.dir, path.*, .{});
        taken += 1;
        try lock.file().writePositionalAll(io, path.*, 0);
        _ = try lock.close(io, .{ .level = .none });
        try testing.expectEqual(before, seam.openDescriptors());
    }
    for (paths) |path| try testing.expectError(error.LockHeld, airlock.lock(io, tmp.dir, path, .{}));
    for (&locks, paths, 0..) |*lock, path, i| {
        if (i % 2 == 0) _ = try lock.commit(io, .{ .level = .none }) else lock.release(io);
        try testing.expectEqual(before, seam.openDescriptors());
        try testing.expectEqual(null, try airlock.lockHolder(io, tmp.dir, path));
        var buffer: [64]u8 = undefined;
        try testing.expectEqualDeep(if (i % 2 == 0) path else @as(?[]const u8, null), contents(io, tmp.dir, path, &buffer));
    }
}

test "a closed lock is held by its file and its holder file until it ends" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refs");
    for ([_]Ending{ .commit, .release }) |ending| {
        var lock = try airlock.lock(io, tmp.dir, "refs/main", .{ .holder = .pid_file });
        defer lock.release(io);
        var buffer: [64]u8 = undefined;
        try lock.writer(io, &buffer).writeAll(@tagName(ending));
        try testing.expect((try lock.close(io, .{})).atLeast(.data));
        try testing.expectError(error.LockHeld, airlock.lock(io, tmp.dir, "refs/main", .{}));
        try testing.expectEqual(sys.processId(), (try airlock.lockHolder(io, tmp.dir, "refs/main")).?.pid.?);
        switch (ending) {
            .commit => _ = try lock.commit(io, .{}),
            .release => lock.release(io),
        }
        for ([_][]const u8{ "refs/main.lock", "refs/main~pid.lock" }) |name| try testing.expectError(error.FileNotFound, tmp.dir.access(io, name, .{}));
        // What `writer` still held was written before the lock was closed.
        try testing.expectEqualStrings("commit", contents(io, tmp.dir, "refs/main", &buffer).?);
    }
}

test "a file put at a closed lock's name is not taken for the lock, and stays" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "old" });
    for ([_]Ending{ .commit, .release }) |ending| {
        var lock = try airlock.lock(io, tmp.dir, "config", .{});
        defer lock.release(io);
        try lock.file().writePositionalAll(io, "mine", 0);
        _ = try lock.close(io, .{ .level = .none });
        // Both files are there at once, so the two are never one number.
        try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "theirs" });
        try tmp.dir.rename("other", tmp.dir, "config.lock", io);
        switch (ending) {
            .commit => try testing.expectError(error.LockLost, lock.commit(io, .{})),
            .release => {},
        }
        lock.release(io);
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings("old", contents(io, tmp.dir, "config", &buffer).?);
        try testing.expectEqualStrings("theirs", contents(io, tmp.dir, "config.lock", &buffer).?);
        try tmp.dir.deleteFile(io, "config.lock");
    }
}

test "a closed lock whose file or directory is gone is LockLost" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "refs/main.lock", "refs" }) |gone| {
        try tmp.dir.createDirPath(io, "refs");
        var diagnostics: airlock.Diagnostics = .{};
        var lock = try airlock.lock(io, tmp.dir, "refs/main", .{ .diagnostics = &diagnostics });
        defer lock.release(io);
        _ = try lock.close(io, .{ .level = .none });
        try tmp.dir.deleteTree(io, gone);
        try testing.expectError(error.LockLost, lock.commit(io, .{}));
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "refs/main", .{}));
        try testing.expectEqual(@as(?airlock.LeftError, null), diagnostics.left);
    }
}

test "a closed lock whose rename is denied is closed again, and committed without a second sync" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "refs");
    const rename_call: seam.Call = if (is_windows) .win_rename_ex else .rename;
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    const h = try seam.Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(rename_call, 1, denied)} });
    defer h.destroy();
    const io = h.io();
    const before = seam.openDescriptors();
    var lock = try airlock.lock(io, tmp.dir, "refs/main", .{});
    defer lock.release(io);
    try lock.file().writePositionalAll(io, "new", 0);
    _ = try lock.close(io, .{});
    try testing.expectError(error.AccessDenied, lock.commit(io, .{ .busy_deadline = .fromNanoseconds(0) }));
    try testing.expectEqual(before, seam.openDescriptors());
    try testing.expectError(error.LockHeld, airlock.lock(io, tmp.dir, "refs/main", .{}));
    h.setPlan(&.{});
    h.reset();
    try testing.expect((try lock.commit(io, .{})).reached.atLeast(.data));
    for ([_]seam.Call{ .sync_full, .sync_barrier, .sync_data, .sync_plain, .sync_writeout }) |call| try testing.expectEqual(0, h.count(call));
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("new", contents(testing.io, tmp.dir, "refs/main", &buffer).?);
}

test "a closed lock is released where no descriptor is left to open its directory" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "refs");
    const h = try seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var lock = try airlock.lock(io, tmp.dir, "refs/main", .{ .holder = .pid_file });
    defer lock.release(io);
    _ = try lock.close(io, .{ .level = .none });
    h.setPlan(&.{seam.always(.open_dir, .MFILE)});
    try testing.expectError(error.ProcessFdQuotaExceeded, lock.commit(io, .{}));
    try testing.expectEqual(sys.processId(), (try airlock.lockHolder(testing.io, tmp.dir, "refs/main")).?.pid.?);
    lock.release(io);
    for ([_][]const u8{ "refs/main.lock", "refs/main~pid.lock" }) |name| try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, name, .{}));
}

test "a lock whose sync fails as it is closed is given up, with its holder file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "refs");
    const h = try seam.Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(seam.data_sync, 1, seam.io_error)} });
    defer h.destroy();
    const io = h.io();
    var diagnostics: airlock.Diagnostics = .{};
    var lock = try airlock.lock(io, tmp.dir, "refs/main", .{ .holder = .pid_file, .diagnostics = &diagnostics });
    defer lock.release(io);
    try testing.expectError(error.InputOutput, lock.close(io, .{}));
    for ([_][]const u8{ "refs/main.lock", "refs/main~pid.lock" }) |name| try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, name, .{}));
    try testing.expectEqual(@as(?airlock.LeftError, null), diagnostics.left);
    try testing.expectError(error.Poisoned, lock.close(io, .{}));
    try testing.expectError(error.Poisoned, lock.commit(io, .{}));
}

test "a commit of a closed lock reaches what the close reached and its directory's sync" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ airlock.Level.none, airlock.Level.ordered }) |level| {
        var lock = try airlock.lock(io, tmp.dir, "HEAD", .{});
        defer lock.release(io);
        try lock.file().writePositionalAll(io, "new", 0);
        _ = try lock.close(io, .{ .level = level });
        const done = try lock.commit(io, .{ .level = .data });
        try testing.expectEqual(level == .ordered, done.reached.atLeast(.data));
    }
}

test "a lock committed or released without a close is not asked about" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "refs");
    const h = try seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    for ([_]Ending{ .commit, .release }) |ending| {
        h.reset();
        var lock = try airlock.lock(io, tmp.dir, "refs/main", .{});
        switch (ending) {
            .commit => _ = try lock.commit(io, .{ .level = .none }),
            .release => lock.release(io),
        }
        try testing.expectEqual(1, h.count(.open_dir));
        try testing.expectEqual(0, h.count(.open_file));
        try testing.expectEqual(0, h.count(.stat_id));
    }
}

test "a lock canceled as it writes its holder file leaves neither file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } }, .fault = .{ .fail = error.Canceled } }});
    var diagnostics: airlock.Diagnostics = .{};
    try testing.expectError(error.Canceled, airlock.lock(h.io(), tmp.dir, "config", .{ .holder = .pid_file, .diagnostics = &diagnostics }));
    for ([_][]const u8{ "config.lock", "config~pid.lock" }) |name| try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, name, .{}));
    try testing.expectEqual(@as(?airlock.LeftError, null), diagnostics.left);
}

test "a lock with no holder file to remove leaves nothing to tell" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var diagnostics: airlock.Diagnostics = .{};
    var released = try airlock.lock(io, tmp.dir, "config", .{ .diagnostics = &diagnostics });
    released.release(io);
    var committed = try airlock.lock(io, tmp.dir, "config", .{ .diagnostics = &diagnostics });
    defer committed.release(io);
    _ = try committed.commit(io, .{ .level = .none });
    try testing.expectEqual(@as(?airlock.LeftError, null), diagnostics.left);
}

test "a held lock is LockHeld, at once or after waiting, and taken once released" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var first = try airlock.lock(io, tmp.dir, "index", .{});
    try testing.expectError(error.LockHeld, airlock.lock(io, tmp.dir, "index", .{}));
    try testing.expectError(error.LockHeld, airlock.lock(io, tmp.dir, "index", .{ .contention = .{ .wait = .fromMilliseconds(20) } }));
    // Nothing a refused taker did touched the holder's lock.
    try first.file().writePositionalAll(io, "mine", 0);
    first.release(io);
    var second = try airlock.lock(io, tmp.dir, "index", .{});
    second.release(io);
}

test "Windows: a directory that denies the lock file is AccessDenied, at once or after waiting" {
    if (!is_windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try seam.Seam.create(testing.allocator, io, .{ .plan = &.{seam.always(.create_temp, .ACCESS_DENIED)} });
    defer h.destroy();
    try testing.expectError(error.AccessDenied, airlock.lock(h.io(), tmp.dir, "HEAD", .{}));
    try testing.expectError(error.AccessDenied, airlock.lock(h.io(), tmp.dir, "HEAD", .{ .contention = .{ .wait = .fromMilliseconds(20) } }));
    // Denied once, as by a scanner, and then taken.
    h.setPlan(&.{seam.fail(.create_temp, 1, .ACCESS_DENIED)});
    var lock = try airlock.lock(h.io(), tmp.dir, "HEAD", .{ .contention = .{ .wait = .fromSeconds(10) } });
    lock.release(h.io());
}

test "a waiting lock is taken when its holder lets go" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var first = try airlock.lock(io, tmp.dir, "packed-refs", .{});
    const releaser = try std.Thread.spawn(.{}, struct {
        fn run(l: *airlock.Lock, i: Io) void {
            Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(30), .clock = .awake } }, i) catch |err| switch (err) {
                // The cancel stays asked for, at the thread's next cancelation point; the lock is let go either way.
                error.Canceled => i.recancel(),
            };
            l.release(i);
        }
    }.run, .{ &first, io });
    var second = try airlock.lock(io, tmp.dir, "packed-refs", .{ .contention = .{ .wait = .fromSeconds(10) } });
    releaser.join();
    second.release(io);
}

test "a lock that many threads take and release at once is taken by each" {
    const io = testing.io;
    const Taker = struct {
        dir: Io.Dir,
        start: *Io.Event,
        failed: *std.atomic.Value(u32),

        fn run(t: *const @This()) void {
            t.start.waitUncancelable(testing.io);
            for (0..25) |_| {
                var lock = airlock.lock(testing.io, t.dir, "refs/heads/main", .{ .contention = .{ .wait = .fromSeconds(60) }, .read = true }) catch |err| {
                    std.debug.print("a lock was not taken: {t}\n", .{err});
                    _ = t.failed.fetchAdd(1, .monotonic);
                    continue;
                };
                lock.release(testing.io);
            }
        }
    };
    var failed: std.atomic.Value(u32) = .init(0);
    for (0..4) |_| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "refs/heads");
        var start: Io.Event = .unset;
        const taker: Taker = .{ .dir = tmp.dir, .start = &start, .failed = &failed };
        var threads: [8]std.Thread = undefined;
        for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Taker.run, .{&taker});
        start.set(io);
        for (threads) |thread| thread.join();
    }
    try testing.expectEqual(@as(u32, 0), failed.load(.acquire));
}

test "the holder file is git's, and a lock git holds names its holder" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(null, try airlock.lockHolder(io, tmp.dir, "HEAD"));
    var lock = try airlock.lock(io, tmp.dir, "HEAD", .{ .holder = .pid_file });
    var buffer: [64]u8 = undefined;
    var expected: [32]u8 = undefined;
    try testing.expectEqualStrings(try std.mem.print(&expected, "pid {d}\n", .{sys.processId()}), contents(io, tmp.dir, "HEAD~pid.lock", &buffer).?);
    try testing.expectEqual(sys.processId(), (try airlock.lockHolder(io, tmp.dir, "HEAD")).?.pid.?);
    lock.release(io);
    try testing.expectEqual(null, try airlock.lockHolder(io, tmp.dir, "HEAD"));
    // A lock as git leaves it: `HEAD.lock`, and `HEAD~pid.lock` with git's
    // line. It is reported, never removed.
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD.lock", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD~pid.lock", .data = "pid 12345\n" });
    try testing.expectEqual(12345, (try airlock.lockHolder(io, tmp.dir, "HEAD")).?.pid.?);
    try testing.expectError(error.LockHeld, airlock.lock(io, tmp.dir, "HEAD", .{}));
    try testing.expect(contents(io, tmp.dir, "HEAD.lock", &buffer) != null);
    // A holder file that is not git's line names no one.
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD~pid.lock", .data = "pid -1\n" });
    try testing.expectEqual(null, (try airlock.lockHolder(io, tmp.dir, "HEAD")).?.pid);
    try tmp.dir.deleteFile(io, "HEAD~pid.lock");
    try testing.expectEqual(null, (try airlock.lockHolder(io, tmp.dir, "HEAD")).?.pid);
}

test "a cancel while the holder file is read is told to the task" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD.lock", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD~pid.lock", .data = "pid 12345\n" });
    const h = try seam.Seam.create(testing.allocator, io, .{});
    defer h.destroy();
    try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = error.Canceled } }});
    try testing.expectError(error.Canceled, airlock.lockHolder(h.io(), tmp.dir, "HEAD"));
    try testing.expectEqual(12345, (try airlock.lockHolder(h.io(), tmp.dir, "HEAD")).?.pid.?);
}

test "a holder file that cannot be written or removed leaves the lock taken, as git's, and says so" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [64]u8 = undefined;
    // Asked for and written; asked for none and none there.
    for ([_]airlock.Lock.Holder{ .pid_file, .none }) |holder| {
        var lock = try airlock.lock(io, tmp.dir, "HEAD", .{ .holder = holder });
        defer lock.release(io);
        try testing.expectEqual(@as(std.meta.Tag(airlock.Lock.Marked), switch (holder) {
            .pid_file => .recorded,
            .none => .none,
        }), std.meta.activeTag(lock.holder));
    }
    // A directory where the holder file goes: it can be neither written nor
    // removed, and the lock is taken and committed all the same.
    try tmp.dir.createDirPath(io, "HEAD~pid.lock/in");
    for ([_]airlock.Lock.Holder{ .pid_file, .none }) |holder| {
        var lock = try airlock.lock(io, tmp.dir, "HEAD", .{ .holder = holder });
        defer lock.release(io);
        try testing.expect(lock.holder == .not_recorded);
        try lock.file().writePositionalAll(io, @tagName(holder), 0);
        _ = try lock.commit(io, .{});
        try testing.expectEqualStrings(@tagName(holder), contents(io, tmp.dir, "HEAD", &buffer).?);
        try testing.expect(contents(io, tmp.dir, "HEAD.lock", &buffer) == null);
    }
}

test "a holder file a crash left is this lock's to replace or remove" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ORIG_HEAD~pid.lock", .data = "pid 99999999\n" });
    var none = try airlock.lock(io, tmp.dir, "ORIG_HEAD", .{});
    var buffer: [64]u8 = undefined;
    try testing.expect(contents(io, tmp.dir, "ORIG_HEAD~pid.lock", &buffer) == null);
    none.release(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "ORIG_HEAD~pid.lock", .data = "pid 99999999 and more\n" });
    var mine = try airlock.lock(io, tmp.dir, "ORIG_HEAD", .{ .holder = .pid_file });
    defer mine.release(io);
    try testing.expectEqual(sys.processId(), (try airlock.lockHolder(io, tmp.dir, "ORIG_HEAD")).?.pid.?);
}

test "a link at the holder file's name is replaced, and what it names is left as it was" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "kept\n" });
    tmp.dir.symLink(io, "other", "HEAD~pid.lock", .{}) catch |err| switch (err) {
        // Windows without the right to make links.
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    var lock = try airlock.lock(io, tmp.dir, "HEAD", .{ .holder = .pid_file });
    defer lock.release(io);
    try testing.expect(lock.holder == .recorded);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("kept\n", contents(io, tmp.dir, "other", &buffer).?);
    try testing.expectEqual(Io.File.Kind.file, (try tmp.dir.statFile(io, "HEAD~pid.lock", .{ .follow_symlinks = false })).kind);
    try testing.expectEqual(sys.processId(), (try airlock.lockHolder(io, tmp.dir, "HEAD")).?.pid.?);
}

test "the backoff is git's: squares to a second, a quarter either way" {
    const backoff = airlock.Lock.backoff;
    try testing.expectEqual(1, backoff(0, 0));
    try testing.expectEqual(1, backoff(0, 499));
    try testing.expectEqual(3, backoff(1, 0));
    try testing.expectEqual(4, backoff(1, 499));
    try testing.expectEqual(75, backoff(9, 0));
    try testing.expectEqual(124, backoff(9, 499));
    // Capped at a thousand from the 32nd attempt on.
    try testing.expectEqual(750, backoff(31, 0));
    try testing.expectEqual(1249, backoff(31, 499));
    try testing.expectEqual(750, backoff(std.math.maxInt(u32), 500));
}

test "a suffixed temp is refused a separator, and a name past the longest" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.BadPathName, airlock.create(io, tmp.dir, "x", .{ .temp = .{ .suffix = "/lock" } }));
    // The longest a system's names may be in bytes, and one past the 255 every one of them takes: refused by the temp's name,
    // by the look at the file already there (`.inherit`) or by the create.
    const long: [std.Io.Dir.max_name_bytes]u8 = @splat('n');
    const past: [256]u8 = @splat('n');
    for ([_][]const u8{ &long, &past }) |name| for ([_]airlock.Mode{ .inherit, .default }) |mode| {
        try testing.expectError(error.NameTooLong, airlock.create(io, tmp.dir, name, .{ .temp = .{ .suffix = ".lock" }, .mode = mode }));
    };
    try testing.expectError(error.NameTooLong, airlock.writeFile(io, tmp.dir, &past, "text", .{}));
    try testing.expectError(error.NameTooLong, airlock.lock(io, tmp.dir, &past, .{}));
    try testing.expectError(error.NameTooLong, airlock.stat(io, tmp.dir, &past, .{}));
    try tmp.dir.writeFile(io, .{ .sub_path = "short", .data = "" });
    try testing.expectError(error.NameTooLong, airlock.rename(io, tmp.dir, "short", tmp.dir, &past, .{}));
}

/// std's `Io` where the system calls every name it does not take a bad one, as Windows does.
const Refusing = struct {
    vtable: Io.VTable,

    fn init(base: Io) Refusing {
        var vtable = base.vtable.*;
        vtable.dirOpenFile = openFile;
        return .{ .vtable = vtable };
    }

    fn io(r: *const Refusing, base: Io) Io {
        return .{ .userdata = base.userdata, .vtable = &r.vtable };
    }

    fn openFile(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
        return error.BadPathName;
    }
};

test "a name past the longest is NameTooLong from lockHolder, and from copyFile's source also where std says it is a bad one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const refusing: Refusing = .init(testing.io);
    const past: [256]u8 = @splat('n');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    try testing.expectError(error.NameTooLong, airlock.lockHolder(testing.io, tmp.dir, &past));
    // A name that fits and whose lock's does not.
    try testing.expectError(error.NameTooLong, airlock.lockHolder(testing.io, tmp.dir, past[0..251]));
    for ([_]Io{ testing.io, refusing.io(testing.io) }) |io| {
        try testing.expectError(error.NameTooLong, airlock.copyFile(io, tmp.dir, &past, tmp.dir, "dst", .{}));
    }
    // Longer than any path of Windows', which is 32,767 units, and than any of the others'.
    const longest: [40_000]u8 = @splat('n');
    try testing.expectError(error.NameTooLong, airlock.lockHolder(testing.io, tmp.dir, &longest));
    try testing.expectError(error.NameTooLong, airlock.copyFile(testing.io, tmp.dir, &longest, tmp.dir, "dst", .{}));
    try testing.expectError(error.NameTooLong, airlock.copyFile(testing.io, tmp.dir, "file", tmp.dir, &longest, .{}));
    try testing.expectError(error.NameTooLong, airlock.stat(testing.io, tmp.dir, &longest, .{}));
    // And a link's target longer than a link holds anywhere, asked before the right to make one.
    try testing.expectError(error.NameTooLong, airlock.symLink(testing.io, tmp.dir, longest[0..5000], "link", .{}));
    try testing.expectError(error.NameTooLong, airlock.symLink(testing.io, tmp.dir, "target", &longest, .{}));
    // A character no name has on Windows, and any other has.
    if (builtin.target.os.tag == .windows) {
        try testing.expectError(error.BadPathName, airlock.lockHolder(testing.io, tmp.dir, "a?b"));
    } else try testing.expectEqual(null, try airlock.lockHolder(testing.io, tmp.dir, "a?b"));
    // Nothing is held below a file.
    try testing.expectEqual(null, try airlock.lockHolder(testing.io, tmp.dir, "file/below"));
    try testing.expectError(error.BadPathName, airlock.copyFile(refusing.io(testing.io), tmp.dir, "a?b", tmp.dir, "dst", .{}));
}

/// One thing that happened, said once by the side it happened on.
const Said = aegis.Signal(void);

/// How a test ends its lock.
const Ending = enum { commit, release };

/// Takes a lock, says `ready`, then waits with its cancels blocked until
/// `go`, so the test's cancel is pending when the lock ends: the lock's
/// first cancelation point is the holder file's removal, or the open of a
/// closed one's directory. Ends the lock as `ending` says, then waits up to
/// the test's bound for the cancel.
fn endLockCanceled(io: Io, dir: Io.Dir, ready: *Said, go: *const Said, ending: Ending, closes: bool) Io.Cancelable!void {
    var lock = airlock.lock(io, dir, "refs/main", .{ .holder = .pid_file }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => @panic("the lock is taken"),
    };
    defer lock.release(io);
    if (closes) _ = lock.close(io, .{ .level = .none }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => @panic("the lock closes"),
    };
    {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        aegis.assert.invariant(ready.set(io, {}), "the lock is said to be held once");
        _ = go.waitUncancelable(io);
    }
    switch (ending) {
        .commit => _ = lock.commit(io, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => @panic("the lock commits"),
        },
        .release => lock.release(io),
    }
    // A cancel lost in the lock's end is not met here: the wait runs out.
    try io.sleep(.fromSeconds(5), .awake);
}

fn cancelEndingLock(ending: Ending, closes: bool) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refs");
    var ready: Said = .init();
    var go: Said = .init();
    var task = io.concurrent(endLockCanceled, .{ io, tmp.dir, &ready, &go, ending, closes }) catch return error.SkipZigTest;
    // The lock is held and the task's cancels blocked before the cancel is
    // asked for: one asked sooner lands in the lock's taking.
    _ = ready.waitUncancelable(io);
    // `go` once the cancel below is asked for: the task waits for it with
    // its cancels blocked, so the cancel is pending when the lock ends.
    const opener = try std.Thread.spawn(.{}, struct {
        fn run(event: *Said, i: Io) void {
            i.sleep(.fromMilliseconds(100), .awake) catch |err| switch (err) {
                // This thread is no task of the test's: nothing cancels it.
                error.Canceled => unreachable, // safe: a plain thread is never canceled
            };
            aegis.assert.invariant(event.set(i, {}), "the task is let go once");
        }
    }.run, .{ &go, io });
    defer opener.join();
    try testing.expectError(error.Canceled, task.cancel(io));
    // The lock ended either way: neither it nor its holder file is left.
    try testing.expectEqual(null, try airlock.lockHolder(io, tmp.dir, "refs/main"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "refs/main~pid.lock", .{}));
}

test "a cancel pending as a lock commits reaches the task: the holder file's removal does not take it" {
    try cancelEndingLock(.commit, false);
}

test "a cancel pending as a lock is released reaches the task: the holder file's removal does not take it" {
    try cancelEndingLock(.release, false);
}

test "a cancel pending as a closed lock is committed or released reaches the task, and leaves no lock" {
    for ([_]Ending{ .commit, .release }) |ending| try cancelEndingLock(ending, true);
}
