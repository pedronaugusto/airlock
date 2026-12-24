//! `lock`: git's lock-file protocol, its contention and backoff, the holder
//! file byte for byte as git writes and reads it, and `Temp.suffix` under it.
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
    const long: [std.Io.Dir.max_name_bytes]u8 = @splat('n');
    try testing.expectError(error.NameTooLong, airlock.create(io, tmp.dir, &long, .{ .temp = .{ .suffix = ".lock" } }));
}

/// One thing that happened, said once by the side it happened on.
const Said = aegis.Signal(void);

/// How a task told to stop ends its lock in the cancel tests below.
const Ending = enum { commit, release };

/// Takes a lock, says `ready`, then waits with its cancels blocked until
/// `go`, so the test's cancel is pending when the lock ends: the lock's
/// first cancelation point is the holder file's removal. Ends the lock as
/// `ending` says, then waits up to the test's bound for the cancel.
fn endLockCanceled(io: Io, dir: Io.Dir, ready: *Said, go: *const Said, ending: Ending) Io.Cancelable!void {
    var lock = airlock.lock(io, dir, "HEAD", .{ .holder = .pid_file }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => @panic("the lock is taken"),
    };
    defer lock.release(io);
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

fn cancelEndingLock(ending: Ending) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ready: Said = .init();
    var go: Said = .init();
    var task = io.concurrent(endLockCanceled, .{ io, tmp.dir, &ready, &go, ending }) catch return error.SkipZigTest;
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
    try testing.expectEqual(null, try airlock.lockHolder(io, tmp.dir, "HEAD"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "HEAD~pid.lock", .{}));
}

test "a cancel pending as a lock commits reaches the task: the holder file's removal does not take it" {
    try cancelEndingLock(.commit);
}

test "a cancel pending as a lock is released reaches the task: the holder file's removal does not take it" {
    try cancelEndingLock(.release);
}
