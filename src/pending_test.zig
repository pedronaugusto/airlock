//! `Pending` and `writeFile`: the calls a publish makes per level and per
//! platform, each publish mode, and what every failure leaves behind.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const airlock = @import("airlock.zig");
const sys = @import("sys.zig");
const harness = @import("testing/harness.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;
const Call = seam.Call;
const expectCalls = harness.expectCalls;

const os = builtin.target.os.tag;
const is_windows = os == .windows;
const is_linux = os == .linux;
const is_darwin = os.isDarwin();
const is_tested_os = is_linux or is_darwin or is_windows;

const io_error: seam.Code = if (is_windows) .IO_DEVICE_ERROR else .IO;

/// The first call that syncs the temp at `data`.
const temp_sync: Call = if (is_darwin) .sync_barrier else if (is_linux) .sync_data else if (is_windows) .sync_data else .sync_plain;

fn expectContents(s: *harness.Scratch, name: []const u8, expected: ?[]const u8) !void {
    var buffer: [64]u8 = undefined;
    const got = s.read(name, &buffer);
    if (expected) |e| {
        try testing.expectEqualStrings(e, got orelse return error.TestExpectedFile);
    } else {
        try testing.expectEqual(@as(?[]const u8, null), got);
    }
}

/// A commit for `Seam.drive` to run on another task.
pub const Commit = struct {
    p: *airlock.Pending,
    io: Io,
    options: airlock.Pending.CommitOptions,
    result: airlock.Pending.CommitError!airlock.Pending.Committed = undefined,

    pub fn run(c: *Commit) void {
        c.result = c.p.commit(c.io, c.options);
    }
};

/// No temp is left: no entry starts with the default prefix.
fn expectNoTemps(s: *harness.Scratch) !void {
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).prefixed);
}

test "a replace at data: 2 F on Linux and Windows, 1 B + 1 F on Darwin" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("HEAD", "old");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const done = try airlock.writeFile(h.io(), s.dir(), "HEAD", "new", .{});
    try testing.expect(!done.kept);
    try testing.expectEqual(if (is_darwin) airlock.Reached.full else airlock.Reached.data, done.reached);
    try expectContents(&s, "HEAD", "new");
    try expectNoTemps(&s);
    // The temp takes the permissions of the file it replaces, looked at
    // first (on Windows only a read-only attribute, which "HEAD" does not
    // have).
    if (is_windows) {
        try expectCalls(h, &.{ .stat, .close, .create_temp, .sync_data, .open_dir, .win_rename_ex, .sync_dir, .close, .close });
    } else {
        try expectCalls(h, &.{ .stat, .create_temp, .set_mode, temp_sync, .close, .rename, .sync_dir });
    }
}

test "a replace at ordered stops before the directory; at none it syncs nothing" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const ordered = try airlock.writeFile(h.io(), s.dir(), "a", "1", .{ .commit = .{ .level = .ordered } });
    try testing.expectEqual(airlock.Reached.ordered, ordered.reached);
    if (is_windows) {
        try expectCalls(h, &.{ .stat, .create_temp, .sync_data, .win_rename_ex, .close });
    } else {
        try expectCalls(h, &.{ .stat, .create_temp, temp_sync, .close, .rename });
    }
    h.reset();
    const none = try airlock.writeFile(h.io(), s.dir(), "b", "2", .{ .commit = .{ .level = .none } });
    try testing.expectEqual(airlock.Reached.none, none.reached);
    if (is_windows) {
        try expectCalls(h, &.{ .stat, .create_temp, .win_rename_ex, .close });
    } else {
        try expectCalls(h, &.{ .stat, .create_temp, .close, .rename });
    }
    try expectContents(&s, "a", "1");
    try expectContents(&s, "b", "2");
}

test "Darwin with barrier off: a full flush on the file and on the directory" {
    if (!is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const done = try airlock.writeFile(h.io(), s.dir(), "a", "1", .{ .commit = .{ .barrier = false } });
    try testing.expectEqual(airlock.Reached.full, done.reached);
    try expectCalls(h, &.{ .stat, .create_temp, .sync_full, .close, .rename, .sync_dir });
}

test "a nested destination opens its directory once and syncs that one" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "refs/heads");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    _ = try airlock.writeFile(h.io(), s.dir(), "refs/heads/main", "abc", .{});
    try expectContents(&s, "refs/heads/main", "abc");
    var buffer: [16]Call = undefined;
    const got = h.calls(&buffer);
    try testing.expectEqual(Call.open_dir, got[0]);
    try testing.expectEqual(Call.close, got[got.len - 1]);
    // The directory synced is the one that received the name: it is
    // synced through the handle opened first.
    try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));
}

test "create_new refuses a taken name and keep_existing keeps it" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("obj", "first");
    const io = testing.io;
    try testing.expectError(error.PathAlreadyExists, airlock.writeFile(io, s.dir(), "obj", "second", .{ .commit = .{ .publish = .create_new } }));
    try expectContents(&s, "obj", "first");
    try expectNoTemps(&s);
    const kept = try airlock.writeFile(io, s.dir(), "obj", "second", .{ .commit = .{ .publish = .keep_existing } });
    try testing.expect(kept.kept);
    // Nothing airlock did made the existing file durable.
    try testing.expectEqual(airlock.Reached.none, kept.reached);
    try expectContents(&s, "obj", "first");
    try expectNoTemps(&s);
    const fresh = try airlock.writeFile(io, s.dir(), "new", "x", .{ .commit = .{ .publish = .create_new } });
    try testing.expect(!fresh.kept);
    try expectContents(&s, "new", "x");
}

test "a publish that finds the name taken removes its temp whatever the task is told, and says so when it cannot" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "first");
    const removal: Call = if (is_windows) .dispose else .unlink;
    const refusal: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    for ([_]airlock.Pending.Publish{ .create_new, .keep_existing }) |publish| {
        const options: airlock.Pending.CommitOptions = .{ .level = .none, .publish = publish };
        {
            // A cancel at every call on the temp: none lands in its removal.
            const h = try Seam.create(testing.allocator, testing.io, .{});
            defer h.destroy();
            const io = h.io();
            var p = try airlock.create(io, s.dir(), "a", .{ .temp = .{ .exact = "a.lock" } });
            defer p.discard(io);
            try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .foreign, .n = 1, .path = .{ .exact = "a.lock" } } }, .fault = .{ .fail = error.Canceled }, .times = 0 }});
            if (publish == .create_new) {
                try testing.expectError(error.PathAlreadyExists, p.commit(io, options));
            } else try testing.expect((try p.commit(io, options)).kept);
            try testing.expectEqual(@as(u32, 1), h.count(removal));
            try testing.expectEqual(@as(usize, 1), (try s.entries("a")).count);
        }
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(removal, refusal)} });
        defer h.destroy();
        const io = h.io();
        var diagnostics: airlock.Diagnostics = .{};
        var p = try airlock.create(io, s.dir(), "a", .{ .temp = .{ .exact = "a.lock" }, .diagnostics = &diagnostics });
        defer p.discard(io);
        if (publish == .create_new) {
            try testing.expectError(error.PathAlreadyExists, p.commit(io, options));
        } else try testing.expect((try p.commit(io, options)).kept);
        try testing.expectEqual(@as(?airlock.LeftError, error.AccessDenied), diagnostics.left);
        try s.dir().deleteFile(testing.io, "a.lock");
    }
    try expectContents(&s, "a", "first");
}

test "no-replace without the rename falls back to a link, then to a check without links" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const refusal: seam.Code = .INVAL;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.rename_noreplace, refusal)} });
    defer h.destroy();
    _ = try airlock.writeFile(h.io(), s.dir(), "a", "1", .{ .commit = .{ .publish = .create_new } });
    try expectContents(&s, "a", "1");
    try expectNoTemps(&s);
    try testing.expectEqual(@as(u32, 1), h.count(.link));
    try testing.expectEqual(@as(u32, 1), h.count(.unlink));

    const nolink = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{
        seam.always(.rename_noreplace, refusal),
        seam.always(.link, .PERM),
    } });
    defer nolink.destroy();
    try testing.expectError(error.OperationUnsupported, airlock.writeFile(nolink.io(), s.dir(), "b", "2", .{ .commit = .{ .publish = .create_new } }));
    try expectNoTemps(&s);
    const kept = try airlock.writeFile(nolink.io(), s.dir(), "a", "other", .{ .commit = .{ .publish = .keep_existing } });
    try testing.expect(kept.kept);
    _ = try airlock.writeFile(nolink.io(), s.dir(), "c", "3", .{ .commit = .{ .publish = .keep_existing } });
    try expectContents(&s, "a", "1");
    try expectContents(&s, "c", "3");
    try expectNoTemps(&s);
}

test "a failed sync poisons: the temp is gone, the destination untouched, no rename" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("HEAD", "old");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(temp_sync, io_error)} });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "HEAD", .{});
    defer p.discard(h.io());
    try p.file().writePositionalAll(h.io(), "new", 0);
    try testing.expectError(error.InputOutput, p.commit(h.io(), .{}));
    try testing.expectEqual(airlock.Pending.State.poisoned, p.state());
    try testing.expectEqual(@as(?anyerror, error.InputOutput), p.cause());
    try testing.expectError(error.Poisoned, p.commit(h.io(), .{}));
    try expectContents(&s, "HEAD", "old");
    try expectNoTemps(&s);
    try testing.expectEqual(@as(u32, 0), h.count(.rename) + h.count(.win_rename_ex));
    // EIO is answered by nothing: no second sync of that file, anywhere.
    try testing.expectEqual(@as(u32, 1), h.count(temp_sync));
}

test "a failed sync whose temp cannot be removed tells the pending's diagnostics, and a clean one tells nothing" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const removal: Call = if (is_windows) .dispose else .unlink;
    const refusal: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.always(temp_sync, io_error), seam.always(removal, refusal) } });
    defer h.destroy();
    var diagnostics: airlock.Diagnostics = .{};
    var p = try airlock.create(h.io(), s.dir(), "HEAD", .{ .diagnostics = &diagnostics });
    defer p.discard(h.io());
    try testing.expectError(error.InputOutput, p.commit(h.io(), .{}));
    try testing.expectEqual(airlock.Pending.State.poisoned, p.state());
    try testing.expectEqual(@as(?airlock.LeftError, error.AccessDenied), diagnostics.left);
    try testing.expectEqual(@as(usize, 1), (try s.entries(".")).prefixed);

    // Where every removal is made, nothing is told.
    var clean: airlock.Diagnostics = .{};
    var q = try airlock.create(testing.io, s.dir(), "other", .{ .diagnostics = &clean });
    q.discard(testing.io);
    try testing.expectEqual(@as(?airlock.LeftError, null), clean.left);
}

test "EIO from close is a failed sync, and EINTR from close is closed" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.close, 1, .IO)} });
    defer h.destroy();
    try testing.expectError(error.InputOutput, airlock.writeFile(h.io(), s.dir(), "a", "1", .{}));
    try expectContents(&s, "a", null);
    try expectNoTemps(&s);

    const intr = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.close, 1, .INTR)} });
    defer intr.destroy();
    _ = try airlock.writeFile(intr.io(), s.dir(), "b", "2", .{});
    try testing.expectEqual(@as(u32, 1), intr.count(.close));
    try expectContents(&s, "b", "2");
}

test "a directory sync that fails after the rename is PublishedNotDurable, with its cause" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.sync_dir, io_error)} });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "a", .{});
    defer p.discard(h.io());
    try p.file().writePositionalAll(h.io(), "new", 0);
    try testing.expectError(error.PublishedNotDurable, p.commit(h.io(), .{}));
    try testing.expectEqual(@as(?anyerror, error.InputOutput), p.cause());
    try testing.expectEqual(airlock.Pending.State.published, p.state());
    try expectContents(&s, "a", "new");
    try expectNoTemps(&s);
}

test "a cancel before the rename publishes nothing; after it, PublishedNotDurable" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const rename_call: Call = if (is_windows) .win_rename_ex else .rename;
    const before = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = rename_call, .n = 1 } }, .fault = .canceled }} });
    defer before.destroy();
    var p = try airlock.create(before.io(), s.dir(), "a", .{});
    defer p.discard(before.io());
    try testing.expectError(error.Canceled, p.commit(before.io(), .{}));
    try testing.expectEqual(airlock.Pending.State.synced, p.state());
    try expectContents(&s, "a", null);
    // The retry renames without a second sync.
    _ = try p.commit(before.io(), .{});
    try testing.expectEqual(@as(u32, 1), before.count(temp_sync));
    try expectContents(&s, "a", "");

    const after = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .sync_dir, .n = 1 } }, .fault = .canceled }} });
    defer after.destroy();
    var q = try airlock.create(after.io(), s.dir(), "b", .{});
    defer q.discard(after.io());
    try testing.expectError(error.PublishedNotDurable, q.commit(after.io(), .{}));
    try testing.expectEqual(@as(?anyerror, error.Canceled), q.cause());
}

fn discardCanceled(io: Io, dir: Io.Dir) Io.Cancelable!void {
    var p = airlock.create(io, dir, "a", .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => @panic("the temp is made"),
    };
    // Canceled while it waits, the task is told again and lets the temp go.
    io.sleep(.fromSeconds(30), .awake) catch io.recancel();
    p.discard(io);
    return io.checkCancel();
}

test "a discard removes the temp whatever the task is told: a cancel waits for its next cancelation point" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    var task = testing.io.concurrent(discardCanceled, .{ testing.io, s.dir() }) catch return error.SkipZigTest;
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    try testing.expectError(error.Canceled, task.cancel(testing.io));
    // A temp left would be a lock left: stale for whoever comes next.
    var it = s.dir().iterate();
    try testing.expectEqual(@as(?Io.Dir.Entry, null), try it.next(testing.io));
}

test "a rename refused for access stays synced, and the retry makes no second sync" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const rename_call: Call = if (is_windows) .win_rename_ex else .rename;
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    // Windows retries a denial until the deadline: the clock makes that
    // instant.
    const h = try Seam.create(testing.allocator, testing.io, .{
        .plan = &.{.{ .at = .{ .nth = .{ .call = rename_call, .n = 1 } }, .fault = .{ .code = denied }, .times = if (is_windows) 0 else 1 }},
        .clock = true,
    });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "a", .{});
    defer p.discard(h.io());
    var first: Commit = .{ .p = &p, .io = h.io(), .options = .{ .busy_deadline = .fromMilliseconds(50) } };
    try h.drive(testing.io, &first);
    try testing.expectError(error.AccessDenied, first.result);
    try testing.expectEqual(airlock.Pending.State.synced, p.state());
    h.setPlan(&.{});
    _ = try p.commit(h.io(), .{});
    try testing.expectEqual(@as(u32, 1), h.count(temp_sync));
    try expectContents(&s, "a", "");
}

test "Windows retries a busy rename with backoff until the deadline" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.win_rename_ex, .SHARING_VIOLATION)}, .clock = true });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "a", .{});
    defer p.discard(h.io());
    var commit: Commit = .{ .p = &p, .io = h.io(), .options = .{ .busy_deadline = .fromMilliseconds(2000) } };
    try h.drive(testing.io, &commit);
    try testing.expectError(error.FileBusy, commit.result);
    // Doubling from 1 ms, capped at 100 ms, with jitter in [0.5, 1.5):
    // about 25 sleeps fill 2 s, and the last one stops at the deadline.
    const sleeps = h.fio.count(.sleep);
    try testing.expect(sleeps >= 15 and sleeps <= 45);
    try testing.expectEqual(sleeps + 1, h.count(.win_rename_ex));
    try testing.expectEqual(airlock.Pending.State.synced, p.state());
}

test "refuse on Darwin decides before the rename: a refused flush publishes nothing" {
    if (!is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{
        seam.always(.sync_barrier, .NOTTY),
        seam.always(.sync_full, .NOTTY),
    } });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "a", .{});
    defer p.discard(h.io());
    try p.file().writePositionalAll(h.io(), "new", 0);
    try testing.expectError(error.LevelUnavailable, p.commitOrRefuse(h.io(), .{}));
    try testing.expectEqual(@as(u32, 0), h.count(.rename));
    p.discard(h.io());
    try expectContents(&s, "a", "old");
    try expectNoTemps(&s);
}

test "Darwin: a directory flush does not make durable a file no sync reached" {
    if (!is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    // Every sync of the temp is refused, so its bytes never left the page
    // cache; the directory's own F_FULLFSYNC is accepted.
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{
        seam.always(.sync_barrier, .NOTTY),
        seam.always(.sync_full, .NOTTY),
        seam.always(.sync_plain, .INVAL),
    } });
    defer h.destroy();
    const committed = try airlock.writeFile(h.io(), s.dir(), "a", "new", .{});
    try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));
    try testing.expectEqual(airlock.Reached.none, committed.reached);
}

test "refuse on Linux learns of a refused directory sync after the rename" {
    if (!is_linux) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.sync_dir, .INVAL)} });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "a", .{});
    defer p.discard(h.io());
    try testing.expectError(error.PublishedNotDurable, p.commitOrRefuse(h.io(), .{}));
    try testing.expectEqual(@as(?anyerror, error.LevelUnavailable), p.cause());
    // Reported, a refused directory sync leaves the publish ordered.
    const reported = try airlock.writeFile(h.io(), s.dir(), "b", "2", .{});
    try testing.expectEqual(airlock.Reached.ordered, reported.reached);
}

test "an exact name is a lock: taken is PathAlreadyExists, and it publishes" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "refs/heads");
    const io = testing.io;
    var lock = try airlock.create(io, s.dir(), "refs/heads/main", .{ .temp = .{ .exact = "main.lock" } });
    defer lock.discard(io);
    try testing.expectError(error.PathAlreadyExists, airlock.create(io, s.dir(), "refs/heads/main", .{ .temp = .{ .exact = "main.lock" } }));
    try testing.expectError(error.BadPathName, airlock.create(io, s.dir(), "refs/heads/main", .{ .temp = .{ .exact = "a/main.lock" } }));
    try lock.file().writePositionalAll(io, "0123", 0);
    // relic's lock commit at ordered: one file sync, no directory sync.
    const h = try Seam.create(testing.allocator, io, .{});
    defer h.destroy();
    _ = try lock.commit(h.io(), .{ .level = .ordered });
    try testing.expectEqual(@as(u32, 1), h.count(temp_sync));
    try testing.expectEqual(@as(u32, 0), h.count(.sync_dir));
    try expectContents(&s, "refs/heads/main", "0123");
    try expectContents(&s, "refs/heads/main.lock", null);
}

test "a random name that collides is drawn again" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const exists: seam.Code = if (is_windows) .OBJECT_NAME_COLLISION else .EXIST;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.create_temp, 1, exists)} });
    defer h.destroy();
    _ = try airlock.writeFile(h.io(), s.dir(), "a", "1", .{ .create = .{ .temp = .{ .random = "tmp_obj_" } } });
    try testing.expectEqual(@as(u32, 2), h.count(.create_temp));
    try testing.expectEqual(@as(usize, 0), (try s.entries("tmp_obj_")).prefixed);
    try testing.expectError(error.BadPathName, airlock.create(h.io(), s.dir(), "a", .{ .temp = .{ .random = "x/" } }));
}

test "permissions: exact ignores umask, inherit copies the destination's" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const exact: Io.File.Permissions = .fromMode(0o640);
    _ = try airlock.writeFile(io, s.dir(), "a", "1", .{ .create = .{ .mode = .{ .exact = exact } } });
    try testing.expectEqual(@as(std.posix.mode_t, 0o640), (try s.dir().statFile(io, "a", .{})).permissions.toMode() & 0o777);
    try s.write("b", "old");
    try s.dir().setFilePermissions(io, "b", .fromMode(0o604), .{});
    _ = try airlock.writeFile(io, s.dir(), "b", "new", .{ .create = .{ .mode = .inherit } });
    try testing.expectEqual(@as(std.posix.mode_t, 0o604), (try s.dir().statFile(io, "b", .{})).permissions.toMode() & 0o777);
}

test "the writer is flushed by commit, with writeback along the way on Linux" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "log", .{ .writeback_bytes = 8 });
    defer p.discard(h.io());
    var buffer: [4]u8 = undefined;
    const w = p.writer(h.io(), &buffer);
    try w.writeAll("0123456789");
    try w.writeAll("abc");
    _ = try p.commit(h.io(), .{});
    try expectContents(&s, "log", "0123456789abc");
    try testing.expectEqual(@as(u32, if (sys.has_writeback) 1 else 0), h.count(.writeback));
}

test "a second writer continues the first: what the first still held is written before it" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("failed", "old");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var first: [16]u8 = undefined;
    var second: [16]u8 = undefined;
    {
        var p = try airlock.create(io, s.dir(), "whole", .{});
        defer p.discard(io);
        try p.writer(io, &first).writeAll("header");
        try p.writer(io, &second).writeAll("body");
        _ = try p.commit(io, .{});
        try expectContents(&s, "whole", "headerbody");
    }
    // The first writer's bytes cannot be written: the commit says so.
    try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } }});
    var p = try airlock.create(io, s.dir(), "failed", .{});
    defer p.discard(io);
    try p.writer(io, &first).writeAll("header");
    try p.writer(io, &second).writeAll("body");
    try testing.expectError(error.NoSpaceLeft, p.commit(io, .{}));
    try expectContents(&s, "failed", "old");
    try expectNoTemps(&s);
}

test "a cancel as a second writer writes the first one's bytes is told to the task, and nothing is published" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.Canceled } }});
    var p = try airlock.create(io, s.dir(), "a", .{});
    defer p.discard(io);
    var first: [16]u8 = undefined;
    var second: [16]u8 = undefined;
    try p.writer(io, &first).writeAll("header");
    const w = p.writer(io, &second);
    try testing.expectError(error.Canceled, io.checkCancel());
    try w.writeAll("body");
    try testing.expectError(error.Canceled, p.commit(io, .{}));
    try expectContents(&s, "a", null);
    try expectNoTemps(&s);
}

test "a cancel as commit writes the buffered bytes leaves the pending open, and the next commit publishes them" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.Canceled } }});
    var p = try airlock.create(io, s.dir(), "a", .{});
    defer p.discard(io);
    var buffer: [16]u8 = undefined;
    try p.writer(io, &buffer).writeAll("abc");
    try testing.expectError(error.Canceled, p.commit(io, .{}));
    try testing.expectEqual(airlock.Pending.State.open, p.state());
    try testing.expectEqual(@as(?anyerror, null), p.cause());
    try expectContents(&s, "a", null);
    _ = try p.commit(io, .{});
    try expectContents(&s, "a", "abc");
}

test "a writeback error is a failed sync at commit" {
    if (!sys.has_writeback) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.writeback, .IO)} });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "log", .{ .writeback_bytes = 4 });
    defer p.discard(h.io());
    var buffer: [2]u8 = undefined;
    const w = p.writer(h.io(), &buffer);
    try testing.expectError(error.WriteFailed, w.writeAll("0123456789"));
    try testing.expectError(error.InputOutput, p.commit(h.io(), .{}));
    try testing.expectEqual(airlock.Pending.State.poisoned, p.state());
    try expectNoTemps(&s);
}

test "on Linux a file past 2 GiB is written, published and synced by its path" {
    // Elsewhere a hole may take the disk's space.
    if (!is_linux) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const end: u64 = 3 << 30;
    var p = try airlock.create(io, s.dir(), "big", .{});
    defer p.discard(io);
    try p.file().writePositionalAll(io, "end", end);
    _ = try p.commit(io, .{});
    try testing.expectEqual(end + 3, (try s.dir().statFile(io, "big", .{})).size);
    try testing.expect((try airlock.syncPath(io, s.dir(), "big", .{})).atLeast(.data));
}

test "discard is idempotent and never unlinks after the publish" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    var p = try airlock.create(io, s.dir(), "a", .{});
    p.discard(io);
    p.discard(io);
    try expectNoTemps(&s);
    try expectContents(&s, "a", null);
    var q = try airlock.create(io, s.dir(), "b", .{});
    _ = try q.commit(io, .{});
    const h = try Seam.create(testing.allocator, io, .{});
    defer h.destroy();
    q.discard(h.io());
    q.discard(h.io());
    try expectCalls(h, &.{});
    try expectContents(&s, "b", "");
}

test "Windows: a pending delete on the lock name is Busy, a real denial is not" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_]seam.Code{ .DELETE_PENDING, .FILE_DELETED }) |deleting| {
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.create_temp, 1, deleting)} });
        defer h.destroy();
        try testing.expectError(error.Busy, airlock.create(h.io(), s.dir(), "HEAD", .{ .temp = .{ .exact = "HEAD.lock" } }));
    }
    const denied = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.create_temp, 1, .ACCESS_DENIED)} });
    defer denied.destroy();
    try testing.expectError(error.AccessDenied, airlock.create(denied.io(), s.dir(), "HEAD", .{ .temp = .{ .exact = "HEAD.lock" } }));
}

test "Windows: a replace succeeds while a reader holds the target with delete sharing" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    // std opens with read, write and delete sharing, as a polite scanner does.
    const reader = try s.dir().openFile(testing.io, "a", .{});
    defer reader.close(testing.io);
    _ = try airlock.writeFile(testing.io, s.dir(), "a", "new", .{});
    try expectContents(&s, "a", "new");
}

test "a retried commit keeps what its first sync reached: reported, or refused" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const rename_call: Call = if (is_windows) .win_rename_ex else .rename;
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(rename_call, 1, denied)} });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "a", .{});
    defer p.discard(h.io());
    // The first commit asks for no sync, and its rename is denied.
    try testing.expectError(error.AccessDenied, p.commit(h.io(), .{ .level = .none, .busy_deadline = .fromNanoseconds(0) }));
    try testing.expectEqual(airlock.Pending.State.synced, p.state());
    // On POSIX the temp is closed, so nothing can sync it now: refused,
    // nothing is published and the pending is as it was...
    try testing.expectError(error.LevelUnavailable, p.commitOrRefuse(h.io(), .{ .level = .data }));
    try testing.expectEqual(airlock.Pending.State.synced, p.state());
    try testing.expectEqual(@as(?[]const u8, null), s.read("a", &.{}));
    // ...or reported: published, and no more durable than its first sync.
    const committed = try p.commit(h.io(), .{ .level = .data });
    try testing.expectEqual(airlock.Reached.none, committed.reached);
    try expectContents(&s, "a", "");
}

test "a replace keeps a private file private" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("credentials", "old");
    try s.dir().setFilePermissions(io, "credentials", .fromMode(0o600), .{});
    _ = try airlock.writeFile(io, s.dir(), "credentials", "new", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), (try s.dir().statFile(io, "credentials", .{})).permissions.toMode() & 0o777);
    try expectContents(&s, "credentials", "new");
}

test "the temp of a private file is private from its create on" {
    if (!is_linux and !is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    try s.dir().setFilePermissions(testing.io, "a", .fromMode(0o600), .{});
    // The mode cannot be set, nor the temp removed: what is left is the
    // temp as the create made it.
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.always(.set_mode, .ACCES), seam.always(.unlink, .ACCES) } });
    defer h.destroy();
    try testing.expectError(error.AccessDenied, airlock.create(h.io(), s.dir(), "a", .{ .temp = .{ .exact = "a.new" } }));
    const stat = try s.dir().statFile(testing.io, "a.new", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o077);
}

test "a failed write through the writer poisons the pending" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } }});
    var p = try airlock.create(h.io(), s.dir(), "a", .{});
    defer p.discard(h.io());
    var buffer: [4]u8 = undefined;
    const w = p.writer(h.io(), &buffer);
    try testing.expectError(error.WriteFailed, w.writeAll("0123456789"));
    // A caller that commits anyway: what reached the file is unknown, so
    // nothing is published.
    try testing.expectError(error.NoSpaceLeft, p.commit(h.io(), .{}));
    try expectContents(&s, "a", "old");
    try expectNoTemps(&s);
}

test "the writer writes a long run of one byte in a few calls" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .trace = .off });
    defer h.destroy();
    var p = try airlock.create(h.io(), s.dir(), "pad", .{});
    defer p.discard(h.io());
    var buffer: [4096]u8 = undefined;
    const w = p.writer(h.io(), &buffer);
    try w.writeAll("head");
    try w.splatByteAll(0, 1 << 16);
    _ = try p.commit(h.io(), .{});
    // A buffer's worth per call: 64 KiB through a 4 KiB buffer.
    try testing.expect(h.fio.count(.file_write_streaming) <= 24);
    const stat = try s.dir().statFile(testing.io, "pad", .{});
    try testing.expectEqual(@as(u64, 4 + (1 << 16)), stat.size);
}

test "Windows: the legacy rename replaces a read-only file without waiting out the deadline" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const read_only: Io.File.Permissions = @fromBackingInt(1); // FILE_ATTRIBUTE_READONLY
    _ = try airlock.writeFile(testing.io, s.dir(), "a", "old", .{ .create = .{ .mode = .{ .exact = read_only } } });
    // FAT and systems before RS5 have no POSIX rename by handle.
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.win_rename_ex, .NOT_SUPPORTED)} });
    defer h.destroy();
    _ = try airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .commit = .{ .busy_deadline = .fromNanoseconds(0) } });
    try expectContents(&s, "a", "new");
    try testing.expectEqual(@as(u32, 2), h.count(.rename));
}

test "Windows: a read-only file the legacy rename cannot replace stays read-only" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const read_only: Io.File.Permissions = @fromBackingInt(1); // FILE_ATTRIBUTE_READONLY
    _ = try airlock.writeFile(testing.io, s.dir(), "a", "old", .{ .create = .{ .mode = .{ .exact = read_only } } });
    // Denied with the attribute and without it, as where a reader holds the file; then canceled in between.
    const Case = struct { second: seam.Plan.Entry, err: anyerror };
    for ([_]Case{
        .{ .second = seam.fail(.rename, 2, .ACCESS_DENIED), .err = error.AccessDenied },
        .{ .second = .{ .at = .{ .nth = .{ .call = .rename, .n = 2 } }, .fault = .canceled }, .err = error.Canceled },
    }) |case| {
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{
            seam.always(.win_rename_ex, .NOT_SUPPORTED), seam.fail(.rename, 1, .ACCESS_DENIED), case.second,
        } });
        defer h.destroy();
        try testing.expectError(case.err, airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .commit = .{ .busy_deadline = .fromNanoseconds(0) } }));
        try testing.expectEqual(@as(u32, 2), h.count(.rename));
        try expectContents(&s, "a", "old");
        try testing.expect((try airlock.stat(testing.io, s.dir(), "a", .{})).attributes & 1 != 0); // FILE_ATTRIBUTE_READONLY
    }
}

test "Windows: a read-only file that stays, and cannot be made read-only again, is told" {
    if (!is_windows) return error.SkipZigTest;
    const read_only: Io.File.Permissions = @fromBackingInt(1); // FILE_ATTRIBUTE_READONLY
    // The one call that gives the attribute back, after the second try failed.
    var unrestored = seam.fail(.set_mode, 1, .ACCESS_DENIED);
    unrestored.at.nth.after = 2;
    for ([_]enum { replace, remove }{ .replace, .remove }) |how| {
        var s: harness.Scratch = .init();
        defer s.cleanup();
        _ = try airlock.writeFile(testing.io, s.dir(), "a", "old", .{ .create = .{ .mode = .{ .exact = read_only } } });
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = switch (how) {
            .replace => &.{ seam.always(.win_rename_ex, .NOT_SUPPORTED), seam.fail(.rename, 1, .ACCESS_DENIED), seam.fail(.rename, 2, .SHARING_VIOLATION), unrestored },
            .remove => &.{ seam.fail(.dispose, 1, .NOT_SUPPORTED), seam.fail(.dispose, 2, .CANNOT_DELETE), seam.fail(.dispose, 3, .SHARING_VIOLATION), unrestored },
        } });
        defer h.destroy();
        switch (how) {
            .replace => try testing.expectError(error.AccessDenied, airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .commit = .{ .busy_deadline = .fromNanoseconds(0) } })),
            .remove => try testing.expectError(error.AccessDenied, airlock.remove(h.io(), s.dir(), "a", .{ .sync = .{ .level = .none } })),
        }
        try expectContents(&s, "a", "old");
        try testing.expect((try airlock.stat(testing.io, s.dir(), "a", .{})).attributes & 1 == 0); // FILE_ATTRIBUTE_READONLY
    }
}

test "a gate stands a task at the first create of a name until the test lets it go" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    var reached: Io.Event = .unset;
    var release: Io.Event = .unset;
    const h = try Seam.create(testing.allocator, testing.io, .{ .gate = .{ .call = .create_temp, .suffix = "main.lock", .reached = &reached, .release = &release } });
    defer h.destroy();
    const Task = struct {
        fn run(io: Io, dir: Io.Dir) !void {
            // Another name passes the gate; the lock stands at it.
            var other = try airlock.create(io, dir, "other", .{ .temp = .{ .exact = "other.lock" } });
            other.discard(io);
            var lock = try airlock.create(io, dir, "main", .{ .temp = .{ .exact = "main.lock" } });
            defer lock.discard(io);
            try lock.file().writePositionalAll(io, "held\n", 0);
        }
    };
    var task = try testing.io.concurrent(Task.run, .{ h.io(), s.dir() });
    // the test's verdict is already made; cancelling a task that has ended is the cleanup
    defer _ = task.cancel(testing.io) catch {};
    try reached.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(20) } });
    try testing.expect(s.read("main.lock", &.{}) == null);
    release.set(testing.io);
    try task.await(testing.io);
    // It is the first matching call that waits: a second passes.
    var again = try airlock.create(h.io(), s.dir(), "main", .{ .temp = .{ .exact = "main.lock" } });
    again.discard(h.io());
}

test "a gate opened again lets its task go and stands the next one that comes" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    var reached: Io.Event = .unset;
    var release: Io.Event = .unset;
    const h = try Seam.create(testing.allocator, testing.io, .{ .gate = .{ .call = .create_temp, .suffix = "main.lock", .reached = &reached, .release = &release } });
    defer h.destroy();
    const Task = struct {
        fn run(io: Io, dir: Io.Dir) !void {
            var lock = try airlock.create(io, dir, "main", .{ .temp = .{ .exact = "main.lock" } });
            lock.discard(io);
        }
    };
    // Nobody stands there yet: nothing changes.
    h.reopen();
    for (0..3) |_| {
        var task = try testing.io.concurrent(Task.run, .{ h.io(), s.dir() });
        // the test's verdict is already made; cancelling a task that has ended is the cleanup
        defer _ = task.cancel(testing.io) catch {};
        try reached.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(20) } });
        try testing.expect(s.read("main.lock", &.{}) == null);
        h.reopen();
        try task.await(testing.io);
        try testing.expect(!reached.isSet());
    }
    try testing.expectEqual(@as(u32, 3), h.count(.create_temp));
}

test "in place: created under its own name, committed at none with no rename and no sync" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var p = try airlock.create(io, s.dir(), "a", .{ .temp = .in_place });
    defer p.discard(io);
    try p.file().writePositionalAll(io, "0123", 0);
    // Under its name from the start: a reader sees it partial.
    try expectContents(&s, "a", "0123");
    const done = try p.commit(io, .{ .level = .none });
    try testing.expectEqual(airlock.Reached.none, done.reached);
    try testing.expectEqual(@as(u32, 1), h.count(.create_temp));
    try testing.expectEqual(@as(u32, 0), h.count(.rename) + h.count(.rename_noreplace) + h.count(.win_rename_ex));
    try testing.expectEqual(@as(u32, 0), h.count(temp_sync) + h.count(.sync_dir));
    try expectContents(&s, "a", "0123");
    try expectNoTemps(&s);
}

test "in place: a taken name, or a link at it, is PathAlreadyExists; discard removes the file" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    try s.write("taken", "old");
    try testing.expectError(error.PathAlreadyExists, airlock.create(io, s.dir(), "taken", .{ .temp = .in_place }));
    try expectContents(&s, "taken", "old");
    // The link is never followed: its target is not made, on Windows as on POSIX.
    try s.dir().symLink(io, "target", "link", .{});
    try testing.expectError(error.PathAlreadyExists, airlock.create(io, s.dir(), "link", .{ .temp = .in_place }));
    try expectContents(&s, "target", null);
    var p = try airlock.create(io, s.dir(), "gone", .{ .temp = .in_place, .mode = .{ .exact = .default_file } });
    p.discard(io);
    p.discard(io);
    try expectContents(&s, "gone", null);
}

test "Windows: a read-only file is removed where a file system has no POSIX delete, and one that stays is read-only" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const read_only: Io.File.Permissions = @fromBackingInt(1); // FILE_ATTRIBUTE_READONLY
    const create: airlock.Pending.CreateOptions = .{ .mode = .{ .exact = read_only } };
    _ = try airlock.writeFile(testing.io, s.dir(), "a", "old", .{ .create = create });
    {
        // A temp of a taken name.
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.dispose, 1, .NOT_SUPPORTED)} });
        defer h.destroy();
        const kept = try airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .create = create, .commit = .{ .publish = .keep_existing } });
        try testing.expect(kept.kept);
        try expectNoTemps(&s);
    }
    {
        // Refused without the attribute too.
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.fail(.dispose, 1, .NOT_SUPPORTED), seam.fail(.dispose, 3, .CANNOT_DELETE) } });
        defer h.destroy();
        try testing.expectError(error.AccessDenied, airlock.remove(h.io(), s.dir(), "a", .{}));
        try expectContents(&s, "a", "old");
        try testing.expect((try airlock.stat(testing.io, s.dir(), "a", .{})).attributes & 1 != 0); // FILE_ATTRIBUTE_READONLY
    }
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.dispose, 1, .NOT_SUPPORTED)} });
    defer h.destroy();
    _ = try airlock.remove(h.io(), s.dir(), "a", .{});
    try expectContents(&s, "a", null);
}

test "over a simulation a cancel planned at a temp's close closes the simulated file" {
    const shakedown = @import("shakedown");
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{} });
    defer sim.deinit();
    const Run = struct {
        fn run(base: Io, fs: *shakedown.Sim.Fs) !void {
            const h = try Seam.create(testing.allocator, base, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .close, .n = 1 } }, .fault = .canceled }} });
            defer h.destroy();
            const io = h.io();
            var p = try airlock.create(io, Io.Dir.cwd(), "a", .{});
            defer p.discard(io);
            const handle = p.file().handle;
            _ = try p.commit(io, .{});
            try testing.expectError(error.BadHandle, fs.flush(handle, .data));
        }
    };
    try harness.finished(sim.run(Run.run, .{ sim.io(), sim.fs() }));
}
