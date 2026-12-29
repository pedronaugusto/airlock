//! Every single fault at every step of each operation, airlock's raw calls
//! and std's `Io` calls alike, through shakedown's `everyFault`. After each
//! run the check asserts what the operation
//! promises whatever failed: the destination is old or new and never torn,
//! no temp is left, a failed sync is never followed by another sync of that
//! file, an interrupted call is made again, what a run reported is no more
//! than the crash model proves for the calls it made, and a batch's fence
//! holds at every crash point.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");
const seam = @import("airlock.testing");
const model_mod = @import("testing/model.zig");
const Seam = seam.Seam;
const Call = seam.Call;

const os = builtin.target.os.tag;
const is_windows = os == .windows;
const is_linux = os == .linux;
const is_darwin = os.isDarwin();
const is_tested_os = is_linux or is_darwin or is_windows;

/// The operation a fault case runs.
pub const Kind = enum { replace, create_new, keep_existing, ordered, sync_file, sync_mapped, rename, rename_preserve, remove, batch, batch_two_dirs, sym_link, make_path, copy, lock, closed_lock_committed, closed_lock_released, temp_dir, temp_file, replace_owned, replace_linked, root_write };

/// The error classes tried at each of airlock's calls: a refusal where the
/// call has one, a failure, a full disk, an interruption, a cancel, and on
/// Windows contention.
fn faultClasses(call: Call) []const shakedown.IoFault {
    const F = shakedown.IoFault;
    if (is_windows) {
        const common = [_]F{ .{ .fail = error.IO_DEVICE_ERROR }, .{ .fail = error.DISK_FULL }, .{ .fail = error.Canceled } };
        return switch (call) {
            .sync_data, .sync_writeout => &(common ++ [_]F{.{ .fail = error.INVALID_PARAMETER }}),
            .sync_full, .sync_dir => &(common ++ [_]F{.{ .fail = error.NOT_SUPPORTED }}),
            .win_rename_ex, .rename, .open_dir => &(common ++ [_]F{ .{ .fail = error.SHARING_VIOLATION }, .{ .fail = error.DELETE_PENDING }, .{ .fail = error.FILE_DELETED } }),
            .make_dir => &(common ++ [_]F{ .{ .fail = error.OBJECT_PATH_NOT_FOUND }, .{ .fail = error.OBJECT_NAME_COLLISION } }),
            .create_temp => &(common ++ [_]F{ .{ .fail = error.DELETE_PENDING }, .{ .fail = error.FILE_DELETED } }),
            .stat_id => &.{.{ .fail = error.Canceled }},
            .close, .volume_name => &.{},
            else => &common,
        };
    }
    const common = [_]F{ .{ .fail = error.IO }, .{ .fail = error.NOSPC }, .{ .fail = error.INTR }, .{ .fail = error.Canceled } };
    const darwin_refusal = [_]F{.{ .fail = error.NOTTY }};
    const refusal = [_]F{.{ .fail = error.INVAL }};
    return switch (call) {
        .sync_full, .sync_barrier, .sync_dir => if (is_darwin) &(common ++ darwin_refusal) else &(common ++ refusal),
        .sync_data, .sync_plain, .sync_writeout, .rename_noreplace => &(common ++ refusal),
        .link, .set_owner => &(common ++ [_]F{.{ .fail = error.PERM }}),
        // A parent that vanished: makePath starts again.
        .make_dir => &(common ++ [_]F{ .{ .fail = error.NOENT }, .{ .fail = error.EXIST } }),
        .symlink => &(common ++ [_]F{.{ .fail = error.EXIST }}),
        .create_temp => &.{ .{ .fail = error.ACCES }, .{ .fail = error.NOSPC }, .{ .fail = error.INTR }, .{ .fail = error.Canceled } },
        .open_dir, .open_file, .unlink, .remove_dir => &.{ .{ .fail = error.ACCES }, .{ .fail = error.INTR }, .{ .fail = error.Canceled } },
        .stat_id, .stat, .read_link => &.{ .{ .fail = error.ACCES }, .{ .fail = error.INTR }, .{ .fail = error.Canceled } },
        .getfl => &.{ .{ .fail = error.ACCES }, .{ .fail = error.INTR } },
        // Two filesystems: the copy is made another way.
        .clone => &(common ++ [_]F{.{ .fail = error.XDEV }}),
        .close => &.{ .{ .fail = error.IO }, .{ .fail = error.INTR } },
        else => &common,
    };
}

pub const Operation = struct {
    kind: Kind,
    scratch: harness.Scratch = undefined,
    h: *Seam = undefined,
    reached: airlock.Reached = .none,
    published: bool = false,
    /// Why a closed lock's release left it, where it did.
    diagnostics: airlock.Diagnostics = .{},

    /// The destinations each operation writes, and what was there before.
    fn dests(s: *const Operation) []const []const u8 {
        return switch (s.kind) {
            .batch => &.{ "a", "b", "c" },
            .batch_two_dirs => &.{ "a", "sub/b", "sub/c" },
            .rename, .rename_preserve => &.{"b"},
            .closed_lock_committed, .closed_lock_released => &.{"sub/a"},
            else => &.{"a"},
        };
    }

    fn existedBefore(s: *const Operation) bool {
        return s.kind != .create_new and s.kind != .keep_existing and s.kind != .rename_preserve;
    }

    pub fn setUp(s: *Operation, fio: *shakedown.FaultIo) !void {
        s.scratch = .init();
        errdefer s.scratch.cleanup();
        try s.scratch.dir().createDirPath(testing.io, "sub");
        if (s.existedBefore()) {
            for (s.dests()) |d| try s.scratch.write(d, "old");
        }
        if (s.kind == .rename or s.kind == .rename_preserve or s.kind == .copy) try s.scratch.write("src", "new");
        if (s.kind == .sym_link or s.kind == .replace_linked or s.kind == .root_write) {
            // "a" is a link to "old-target"; the run points it at
            // "new-target". Reading through it says which.
            try s.scratch.dir().deleteFile(testing.io, "a");
            try s.scratch.write("old-target", "old");
            try s.scratch.write("new-target", "new");
            try s.scratch.dir().symLink(testing.io, "old-target", "a", .{});
        }
        s.h = try Seam.over(testing.allocator, fio, .{});
        s.reached = .none;
        s.published = false;
        s.diagnostics = .{};
    }

    /// `check` has judged the run by now: the harness and the scratch go.
    pub fn tearDown(s: *Operation) void {
        s.h.destroy();
        s.scratch.cleanup();
    }

    pub fn run(s: *Operation, base: Io) !void {
        _ = base;
        const io = s.h.io();
        const dir = s.scratch.dir();
        switch (s.kind) {
            .replace, .ordered, .create_new, .keep_existing => {
                const publish: airlock.Pending.Publish = switch (s.kind) {
                    .create_new => .create_new,
                    .keep_existing => .keep_existing,
                    else => .replace,
                };
                const level: airlock.Level = if (s.kind == .ordered) .ordered else .data;
                const done = try airlock.writeFile(io, dir, "a", "new", .{ .commit = .{ .publish = publish, .level = level } });
                s.reached = done.reached;
            },
            .sync_file => {
                const file = try dir.openFile(testing.io, "a", .{ .mode = .read_write });
                defer file.close(testing.io);
                try file.writePositionalAll(io, "new", 0);
                s.reached = try airlock.syncFile(io, file, .{});
            },
            .sync_mapped => {
                const file = try dir.openFile(testing.io, "a", .{ .mode = .read_write });
                defer file.close(testing.io);
                var map = try file.createMemoryMap(testing.io, .{ .len = 3 });
                defer map.destroy(testing.io);
                @memcpy(map.memory[0..3], "new");
                s.reached = try airlock.syncMapped(io, &map, map.memory[0..3], .{});
            },
            .rename => s.reached = try airlock.rename(io, dir, "src", dir, "b", .{}),
            .rename_preserve => s.reached = try airlock.renamePreserve(io, dir, "src", dir, "b", .{}),
            .remove => s.reached = try airlock.remove(io, dir, "a", .{}),
            .sym_link => s.reached = try airlock.symLink(io, dir, "new-target", "a", .{}),
            .make_path => s.reached = (try airlock.makePath(io, dir, "sub/x/y", .{})).reached,
            .batch, .batch_two_dirs => try s.runBatch(io),
            .copy => s.reached = (try airlock.copyFile(io, dir, "src", dir, "a", .{})).committed.reached,
            .lock => {
                var lock = try airlock.lock(io, dir, "a", .{ .holder = .pid_file });
                defer lock.release(io);
                try lock.file().writePositionalAll(io, "new", 0);
                s.reached = (try lock.commit(io, .{})).reached;
            },
            .closed_lock_committed, .closed_lock_released => {
                var lock = try airlock.lock(io, dir, "sub/a", .{ .holder = .pid_file, .diagnostics = &s.diagnostics });
                defer lock.release(io);
                try lock.file().writePositionalAll(io, "new", 0);
                _ = try lock.close(io, .{});
                if (s.kind == .closed_lock_committed) s.reached = (try lock.commit(io, .{})).reached;
            },
            .replace_owned => s.reached = (try airlock.writeFile(io, dir, "a", "new", .{ .create = .{ .owner = .keep_if_allowed } })).reached,
            .replace_linked => {
                var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
                s.reached = (try airlock.writeFile(io, dir, "a", "new", .{ .create = .{ .links = .{ .follow = &buffer } } })).reached;
            },
            .root_write => {
                const root: airlock.Root = .of(dir);
                s.reached = (try root.writeFile(io, .init("a"), "new", .{ .create = .{ .links = .{ .follow = &.{} } } })).reached;
            },
            .temp_dir => try fillTempDir(io, dir),
            .temp_file => {
                var t = try airlock.tempFile(io, dir, .{});
                defer t.deinit(io);
                try t.file().writePositionalAll(io, "new", 0);
                try t.remove(io);
            },
        }
        s.published = true;
    }

    /// A folder with a file, and a directory two deep, which is lifted.
    fn fillTempDir(io: Io, dir: Io.Dir) !void {
        var t = try airlock.tempDir(io, dir, .{});
        defer t.deinit(io);
        try t.dir().writeFile(testing.io, .{ .sub_path = "f", .data = "new" });
        try t.dir().createDirPath(testing.io, "x/y/z");
        try t.dir().writeFile(testing.io, .{ .sub_path = "x/y/f", .data = "new" });
        try t.remove(io);
    }

    fn runBatch(s: *Operation, io: Io) !void {
        // What a caller's defers do: every pending ends with the call.
        var pendings: [3]airlock.Pending = undefined;
        var count: usize = 0;
        defer for (pendings[0..count]) |*p| p.discard(io);
        const dir = s.scratch.dir();
        for (s.dests()) |d| {
            pendings[count] = try airlock.create(io, dir, d, .{});
            count += 1;
            try pendings[count - 1].file().writePositionalAll(io, "new", 0);
        }
        var slots: [8]airlock.Batch.Slot = undefined;
        var batch: airlock.Batch = .init(&slots);
        defer batch.reset(io);
        batch.addPending(io, &pendings[0], .replace);
        batch.addPending(io, &pendings[1], .replace);
        batch.fence();
        batch.addPending(io, &pendings[2], .replace);
        batch.addDir(dir);
        s.reached = try batch.commit(io, .{ .parallel = 1 });
    }

    pub fn faultsFor(s: *Operation, record: shakedown.IoTrace.Record) []const shakedown.IoFault {
        _ = s;
        const f = record.event.foreign orelse return &.{};
        return faultClasses(@fromBackingInt(@as(u8, @intCast(f.call))));
    }

    pub fn check(s: *Operation, base: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        _ = base;
        const err: ?anyerror = if (result) |_| null else |e| e;
        try s.checkFiles(err);
        try s.checkNoTemps(err);
        if (injected) |inj| try s.checkInjected(inj, err);
        try s.checkModel(err);
    }

    /// Old or new, never torn; new once the operation succeeded; untouched
    /// if it failed before publishing anything.
    fn checkFiles(s: *Operation, err: ?anyerror) !void {
        var buffer: [16]u8 = undefined;
        const published = err == null or err.? == error.PublishedNotDurable;
        const initially: ?[]const u8 = if (s.existedBefore()) "old" else null;
        // The file is under one name, the old one until it is renamed.
        if (s.kind == .rename_preserve) try testing.expectEqualDeep(if (published) null else @as(?[]const u8, "new"), s.scratch.read("src", &buffer));
        for (s.dests()) |d| {
            const got = s.scratch.read(d, &buffer);
            switch (s.kind) {
                // An in-place write is the caller's; only the sync is airlock's.
                .sync_file, .sync_mapped => if (err == null) try testing.expectEqualStrings("new", got.?),
                // Directories: all of them once it succeeded; any prefix of
                // them if it failed.
                .make_path => if (err == null) (try s.scratch.dir().openDir(testing.io, "sub/x/y", .{})).close(testing.io),
                .remove => if (err == null) try testing.expectEqual(@as(?[]const u8, null), got),
                .closed_lock_released, .temp_dir, .temp_file => try testing.expectEqualStrings("old", got orelse return error.MissingDestination),
                else => {
                    if (got) |bytes| {
                        if (!std.mem.eql(u8, bytes, "old") and !std.mem.eql(u8, bytes, "new")) return error.TornDestination;
                    }
                    // A batch, a rename or a link swap that failed after
                    // its rename may leave the new name; it is then never
                    // torn.
                    const batch = s.kind == .batch or s.kind == .batch_two_dirs or s.kind == .rename or s.kind == .sym_link;
                    if (err == null or (published and !batch)) {
                        try testing.expectEqualStrings("new", got orelse return error.MissingDestination);
                    } else if (!published and !batch) {
                        try testing.expectEqualDeep(initially, got);
                    }
                },
            }
        }
    }

    fn checkNoTemps(s: *Operation, err: ?anyerror) !void {
        _ = err;
        try testing.expectEqual(@as(usize, 0), (try s.scratch.entries(".")).prefixed);
        // A lock ends with its call, committed or released, whatever failed.
        if (s.kind == .lock) try testing.expectError(error.FileNotFound, s.scratch.dir().access(testing.io, "a.lock", .{}));
        // So does a closed one, unless its release could not ask what is at
        // its name, or remove it, and told so.
        if (s.kind == .closed_lock_committed or s.kind == .closed_lock_released) {
            if (s.scratch.dir().access(testing.io, "sub/a.lock", .{})) |_| {
                if (s.kind == .closed_lock_committed or s.diagnostics.left == null) return error.LockLeft;
            } else |access| try testing.expectEqual(error.FileNotFound, access);
        }
        var sub = try s.scratch.dir().openDir(testing.io, "sub", .{ .iterate = true });
        defer sub.close(testing.io);
        var it = sub.iterate();
        while (try it.next(testing.io)) |e| {
            if (std.mem.startsWith(u8, e.name, ".")) return error.TempLeft;
        }
    }

    fn checkInjected(s: *Operation, inj: shakedown.Injected, err: ?anyerror) !void {
        if (inj.call != .foreign) return;
        const records = s.h.fio.trace().records();
        var at: ?usize = null;
        for (records, 0..) |r, i| if (r.step == inj.step) {
            at = i;
        };
        const index = at orelse return;
        const record = records[index];
        const call: Call = @fromBackingInt(@as(u8, @intCast(record.event.foreign.?.call)));
        const name = @errorName(inj.fault.fail);
        // An interruption is retried in place: the same call, at once.
        if (std.mem.eql(u8, name, "INTR")) {
            if (call == .close) {
                if (record.event.subject.path == null) return;
                for (records[index + 1 ..]) |r| {
                    const f = r.event.foreign orelse continue;
                    if (f.call == @backingInt(Call.close) and eqlPath(r.event.subject.path, record.event.subject.path)) return error.CloseRetried;
                }
                return;
            }
            try testing.expectEqual(@as(?anyerror, null), err);
            return;
        }
        // A failed sync is final for that file: nothing syncs it again.
        const failure = std.mem.eql(u8, name, "IO") or std.mem.eql(u8, name, "NOSPC") or std.mem.eql(u8, name, "IO_DEVICE_ERROR") or std.mem.eql(u8, name, "DISK_FULL");
        if (failure and isSync(call) and record.event.subject.path != null) {
            for (records[index + 1 ..]) |r| {
                const f = r.event.foreign orelse continue;
                if (isSync(@fromBackingInt(@as(u8, @intCast(f.call)))) and eqlPath(r.event.subject.path, record.event.subject.path)) return error.SyncAfterFailure;
            }
        }
    }

    fn checkModel(s: *Operation, err: ?anyerror) !void {
        // A clone writes the copy's temp in one call the model does not
        // replay as a write: never torn is checked above, at every fault.
        if (s.kind == .batch_two_dirs or s.kind == .rename or s.kind == .rename_preserve or s.kind == .remove or s.kind == .sync_file or s.kind == .sync_mapped or s.kind == .make_path or s.kind == .copy or s.kind == .closed_lock_released or s.kind == .temp_dir or s.kind == .temp_file) return;
        var m: model_mod.Model = .init(model_mod.native());
        // The batch's fence comes after its first two renames.
        if (s.kind == .batch) m.fenceAt(2);
        const proved = m.replay(s.h);
        // No crash shows a rename after the fence without those before
        // it, unless the filesystem refused the fence's sync and the batch
        // said so.
        if (!m.fencesHeld() and (err != null or s.reached.atLeast(.ordered))) return error.FenceBroken;
        if (err != null) return;
        if (s.reached.atLeast(.ordered) and !proved.atLeast(.ordered)) return error.ReportedAboveModel;
        if (s.reached.atLeast(.data) and !proved.atLeast(.data)) return error.ReportedAboveModel;
    }
};

fn isSync(call: Call) bool {
    return switch (call) {
        .sync_full, .sync_barrier, .sync_data, .sync_plain, .sync_writeout, .sync_dir => true,
        else => false,
    };
}

fn eqlPath(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn everyFault(kind: Kind) !void {
    if (!is_tested_os) return error.SkipZigTest;
    var ctx: Operation = .{ .kind = kind };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const result = shakedown.everyFault(testing.allocator, testing.io, &ctx, .{
        .short = true,
        .diagnostics = &report,
        .errors = &.{ error.InputOutput, error.NoSpaceLeft },
    });
    _ = result catch |err| {
        if (report.failure) |f| {
            std.debug.print("every fault {t}: {t} at {any}\n{s}\n", .{ kind, f.err, f.injected, f.trace });
        }
        return err;
    };
}

test "every fault: replace at data" {
    try everyFault(.replace);
}

test "every fault: a replace that keeps what it may of the owner" {
    if (is_windows) return error.SkipZigTest;
    try everyFault(.replace_owned);
}

test "every fault: replace at ordered" {
    try everyFault(.ordered);
}

test "every fault: create_new" {
    try everyFault(.create_new);
}

test "every fault: keep_existing" {
    try everyFault(.keep_existing);
}

test "every fault: syncFile" {
    try everyFault(.sync_file);
}

test "every fault: syncMapped" {
    try everyFault(.sync_mapped);
}

test "every fault: rename" {
    try everyFault(.rename);
}

test "every fault: a rename that preserves" {
    try everyFault(.rename_preserve);
}

test "every fault: remove" {
    try everyFault(.remove);
}

test "every fault: a batch of three with a fence" {
    try everyFault(.batch);
}

test "every fault: a batch over two directories" {
    try everyFault(.batch_two_dirs);
}

test "every fault: a symbolic link swap" {
    if (is_windows) return error.SkipZigTest;
    try everyFault(.sym_link);
}

test "every fault: a replace of what a symbolic link leads to" {
    if (is_windows) return error.SkipZigTest;
    try everyFault(.replace_linked);
}

test "every fault: a replace beneath a root, through a link" {
    if (is_windows) return error.SkipZigTest;
    try everyFault(.root_write);
}

test "every fault: copyFile" {
    try everyFault(.copy);
}

test "every fault: a lock committed" {
    try everyFault(.lock);
}

test "every fault: a lock closed, then committed" {
    try everyFault(.closed_lock_committed);
}

test "every fault: a lock closed, then released" {
    try everyFault(.closed_lock_released);
}

test "every fault: a temporary folder made, filled and removed" {
    try everyFault(.temp_dir);
}

test "every fault: a temporary file made and removed" {
    try everyFault(.temp_file);
}

test "every fault: makePath" {
    try everyFault(.make_path);
}

test "the model proves what a real replace reports, and no more" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    inline for (.{ airlock.Level.ordered, airlock.Level.data }) |level| {
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        const done = try airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .commit = .{ .level = level } });
        var m: model_mod.Model = .init(model_mod.native());
        const proved = m.replay(h);
        try testing.expectEqual(@as(u8, 1), m.dest_count);
        try testing.expectEqual(@as(u8, 1), m.temp_count);
        try testing.expectEqual(if (level == .data) airlock.Reached.data else airlock.Reached.ordered, proved);
        try testing.expect(done.reached.atLeast(level));
    }
}

test "on Darwin the model shows the window barrier = false closes" {
    if (!is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    inline for (.{ true, false }) |barrier| {
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        _ = try airlock.writeFile(h.io(), s.dir(), "a", "new", .{ .commit = .{ .barrier = barrier } });
        var honoured: model_mod.Model = .init(.darwin);
        var dropped: model_mod.Model = .init(.darwin_barrier_dropped);
        try testing.expectEqual(airlock.Reached.data, honoured.replay(h));
        // A drive that drops the barrier can tear the replace in the
        // window before the directory's flush; without the barrier there
        // is no window.
        try testing.expectEqual(if (barrier) airlock.Reached.none else airlock.Reached.data, dropped.replay(h));
    }
}

test "the model proves a batch with a fence" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var ps: [3]airlock.Pending = undefined;
    for (&ps, [_][]const u8{ "a", "b", "c" }) |*p, name| p.* = try airlock.create(io, s.dir(), name, .{});
    defer for (&ps) |*p| p.discard(io);
    var slots: [4]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &ps[0], .replace);
    batch.addPending(io, &ps[1], .replace);
    batch.fence();
    batch.addPending(io, &ps[2], .replace);
    _ = try batch.commit(io, .{ .parallel = 1 });
    var m: model_mod.Model = .init(model_mod.native());
    m.fenceAt(2);
    try testing.expectEqual(airlock.Reached.data, m.replay(h));
    try testing.expectEqual(@as(u8, 3), m.dest_count);
    try testing.expect(m.fencesHeld());
}

test "the same batch without its fence breaks the fence's promise in the model" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var ps: [3]airlock.Pending = undefined;
    for (&ps, [_][]const u8{ "a", "b", "c" }) |*p, name| p.* = try airlock.create(io, s.dir(), name, .{});
    defer for (&ps) |*p| p.discard(io);
    var slots: [3]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    for (&ps) |*p| batch.addPending(io, p, .replace);
    _ = try batch.commit(io, .{ .parallel = 1 });
    var m: model_mod.Model = .init(model_mod.native());
    m.fenceAt(2);
    // Durable at the end all the same; only the order in between is lost.
    try testing.expectEqual(airlock.Reached.data, m.replay(h));
    try testing.expect(!m.fencesHeld());
}

test "the model proves what a real symbolic link swap reports" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("release-1", "1");
    try s.dir().symLink(testing.io, "release-1", "current", .{});
    inline for (.{ airlock.Level.ordered, airlock.Level.data }) |level| {
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        const reached = try airlock.symLink(h.io(), s.dir(), "release-2", "current", .{ .sync = .{ .level = level } });
        var m: model_mod.Model = .init(model_mod.native());
        const proved = m.replay(h);
        try testing.expectEqual(if (level == .data) airlock.Reached.data else airlock.Reached.ordered, proved);
        try testing.expect(reached.atLeast(level));
    }
}
