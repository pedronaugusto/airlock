//! `Batch`: the barrier counts per platform, the rename order and fences,
//! directory dedup, the volume keys, and what a failure leaves behind.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const airlock = @import("airlock.zig");
const harness = @import("testing/harness.zig");
const seam = @import("airlock.testing");
const Seam = seam.Seam;
const Call = seam.Call;

const os = builtin.target.os.tag;
const is_windows = os == .windows;
const is_linux = os == .linux;
const is_darwin = os.isDarwin();
const is_tested_os = is_linux or is_darwin or is_windows;

const io_error: seam.Code = if (is_windows) .IO_DEVICE_ERROR else .IO;

fn expectContents(s: *harness.Scratch, name: []const u8, expected: ?[]const u8) !void {
    var buffer: [64]u8 = undefined;
    const got = s.read(name, &buffer);
    if (expected) |e| {
        try testing.expectEqualStrings(e, got orelse return error.TestExpectedFile);
    } else {
        try testing.expectEqual(@as(?[]const u8, null), got);
    }
}

/// A pending with `bytes` written, for `name` in `dir`.
fn pending(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8) !airlock.Pending {
    var p = try airlock.create(io, dir, name, .{});
    errdefer p.discard(io);
    try p.file().writePositionalAll(io, bytes, 0);
    // The write bound it here: it moves to the caller.
    return p.move();
}

test "three publishes into one directory: the fewest barriers per platform" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var ps: [3]airlock.Pending = undefined;
    for (&ps, [_][]const u8{ "a", "b", "c" }) |*p, name| p.* = try pending(io, s.dir(), name, name);
    defer for (&ps) |*p| p.discard(io);
    var slots: [8]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    for (&ps) |*p| batch.addPending(io, p, .replace);
    h.reset();
    const reached = try batch.commit(io, .{ .parallel = 1 });
    try testing.expect(reached.atLeast(.data));
    for ([_][]const u8{ "a", "b", "c" }) |name| try expectContents(&s, name, name);
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).prefixed);
    if (is_linux) {
        // Each file's fdatasync, then the directory once.
        try testing.expectEqual(@as(u32, 3), h.count(.sync_data));
        try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));
    } else {
        // W (Darwin) or NO_SYNC (Windows) each and on the directory; the device calls are the
        // plan Batch publishes: a barrier and one flush on Darwin, two flushes on Windows.
        try testing.expectEqual(@as(u32, 4), h.count(.sync_writeout));
        try testing.expectEqual(airlock.Batch.device_calls.barrier, h.count(.sync_barrier));
        try testing.expectEqual(airlock.Batch.device_calls.full, h.count(.sync_full));
    }
}

test "files without renames: one flush per volume, no barrier" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ "x", "y" }) |name| try s.write(name, name);
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    const x = try s.dir().openFile(testing.io, "x", .{ .mode = .read_write });
    defer x.close(testing.io);
    var slots: [4]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addFile(x);
    batch.addPath(s.dir(), "y");
    const reached = try batch.commit(io, .{ .parallel = 1 });
    try testing.expect(reached.atLeast(.data));
    if (is_darwin) {
        try testing.expectEqual(@as(u32, 2), h.count(.sync_writeout));
        try testing.expectEqual(@as(u32, 0), h.count(.sync_barrier));
        try testing.expectEqual(@as(u32, 1), h.count(.sync_full));
    } else if (is_windows) {
        try testing.expectEqual(@as(u32, 2), h.count(.sync_writeout));
        try testing.expectEqual(@as(u32, 1), h.count(.sync_full));
    } else {
        try testing.expectEqual(@as(u32, 2), h.count(.sync_data));
    }
}

test "files without renames at ordered: one barrier per volume, and a refused one is told" {
    if (!is_darwin and !is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ "x", "y" }) |name| try s.write(name, name);
    const x = try s.dir().openFile(testing.io, "x", .{ .mode = .read_write });
    defer x.close(testing.io);
    const refusals = [_]seam.Plan.Entry{ seam.always(.sync_barrier, seam.refused), seam.always(.sync_full, seam.refused) };
    for ([_]bool{ false, true }) |refused| {
        if (refused and !is_darwin) continue;
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        const io = h.io();
        var slots: [4]airlock.Batch.Slot = undefined;
        var batch: airlock.Batch = .init(&slots);
        defer batch.reset(io);
        if (refused) {
            h.setPlan(&refusals);
            batch.addFile(x);
            try testing.expectError(error.LevelUnavailable, batch.commitOrRefuse(io, .{ .level = .ordered }));
            batch.reset(io);
            h.reset();
        }
        batch.addFile(x);
        batch.addPath(s.dir(), "y");
        const reached = try batch.commit(io, .{ .level = .ordered });
        try testing.expectEqual(if (refused) airlock.Reached.written else airlock.Reached.ordered, reached);
        try testing.expectEqual(@as(u32, 2), h.count(.sync_writeout));
        try testing.expectEqual(@as(u32, 1), h.count(if (is_darwin) .sync_barrier else .sync_full));
    }
}

test "at ordered an existing file kept by the batch gets a barrier after it is written out" {
    if (!is_darwin and !is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("obj", "theirs");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var p = try pending(io, s.dir(), "obj", "ours");
    defer p.discard(io);
    var slots: [1]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &p, .keep_existing);
    h.reset();
    try testing.expectEqual(airlock.Reached.ordered, try batch.commit(io, .{ .level = .ordered, .parallel = 1 }));
    try expectContents(&s, "obj", "theirs");
    // The temp's writeout and barrier, then the kept file's.
    const device: Call = if (is_darwin) .sync_barrier else .sync_full;
    var buffer: [64]Call = undefined;
    var syncs: [4]Call = undefined;
    var n: usize = 0;
    for (h.calls(&buffer)) |c| if (c == .sync_writeout or c == device) {
        syncs[n] = c;
        n += 1;
    };
    try testing.expectEqualSlices(Call, &.{ .sync_writeout, device, .sync_writeout, device }, syncs[0..n]);
}

test "renames happen in add order, and the directories are synced once each" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "pack");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var pack = try pending(io, s.dir(), "pack/p.pack", "P");
    defer pack.discard(io);
    var rev = try pending(io, s.dir(), "pack/p.rev", "R");
    defer rev.discard(io);
    var idx = try pending(io, s.dir(), "pack/p.idx", "I");
    defer idx.discard(io);
    var slots: [8]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &pack, .replace);
    batch.addPending(io, &rev, .replace);
    batch.fence();
    batch.addPending(io, &idx, .replace);
    batch.addDir(s.dir());
    h.reset();
    _ = try batch.commit(io, .{ .parallel = 1 });
    var names: [3][]const u8 = undefined;
    var n: usize = 0;
    for (h.fio.trace().records()) |r| {
        const f = r.event.foreign orelse continue;
        if (f.call != @backingInt(Call.rename) and f.call != @backingInt(Call.win_rename_ex)) continue;
        names[n] = r.event.subject.path.?;
        n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("p.pack", names[0]);
    try testing.expectEqualStrings("p.rev", names[1]);
    try testing.expectEqualStrings("p.idx", names[2]);
    // pack/ once at the fence and once after; the root once.
    if (is_linux) try testing.expectEqual(@as(u32, 3), h.count(.sync_dir));
    // One parent opened for all three pendings (Windows also reopens each
    // directory it flushes).
    if (!is_windows) try testing.expectEqual(@as(u32, 1), h.count(.open_dir));
    for ([_][]const u8{ "pack/p.pack", "pack/p.rev", "pack/p.idx" }, [_][]const u8{ "P", "R", "I" }) |name, bytes| try expectContents(&s, name, bytes);
}

test "a fence on Darwin writes out every directory touched, then one barrier" {
    if (!is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.dir().createDirPath(testing.io, "one");
    try s.dir().createDirPath(testing.io, "two");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var a = try pending(io, s.dir(), "one/a", "a");
    defer a.discard(io);
    var b = try pending(io, s.dir(), "two/b", "b");
    defer b.discard(io);
    var c = try pending(io, s.dir(), "c", "c");
    defer c.discard(io);
    var slots: [8]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &a, .replace);
    batch.addPending(io, &b, .replace);
    batch.fence();
    batch.addPending(io, &c, .replace);
    h.reset();
    _ = try batch.commit(io, .{ .parallel = 1 });
    var buffer: [64]Call = undefined;
    const calls = h.calls(&buffer);
    // After the second rename: W on one/, W on two/, then the barrier,
    // then the third rename.
    var i: usize = 0;
    var renames: usize = 0;
    while (i < calls.len and renames < 2) : (i += 1) {
        if (calls[i] == .rename) renames += 1;
    }
    try testing.expectEqualSlices(Call, &.{ .sync_writeout, .sync_writeout, .sync_barrier, .rename }, calls[i .. i + 4]);
}

/// How many times `call` was made between the `n`-th rename and the next.
fn countAfterRename(h: *Seam, n: usize, call: Call) !usize {
    var renames: usize = 0;
    var count: usize = 0;
    for (h.fio.trace().records()) |r| {
        const f = r.event.foreign orelse continue;
        const c: Call = @fromBackingInt(@as(u8, @intCast(f.call)));
        if (c == .rename or c == .win_rename_ex) {
            if (renames == n) return count;
            renames += 1;
        } else if (renames == n and c == call) count += 1;
    }
    return error.TestExpectedRename;
}

test "Windows: a fence flushes each volume renamed on before it" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ "one", "two" }) |name| try s.dir().createDirPath(testing.io, name);
    // The first file is on a volume of its own: another device name.
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .volume_name, .n = 1 } }, .fault = .{ .value = 0xfeed } },
    } });
    defer h.destroy();
    const io = h.io();
    var a = try pending(io, s.dir(), "one/a", "a");
    defer a.discard(io);
    var b = try pending(io, s.dir(), "two/b", "b");
    defer b.discard(io);
    var c = try pending(io, s.dir(), "two/c", "c");
    defer c.discard(io);
    var slots: [4]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &a, .replace);
    batch.addPending(io, &b, .replace);
    batch.fence();
    batch.addPending(io, &c, .replace);
    h.reset();
    _ = try batch.commit(io, .{ .parallel = 1 });
    try testing.expectEqual(@as(usize, 2), try countAfterRename(h, 2, .sync_writeout));
    try testing.expectEqual(@as(usize, 2), try countAfterRename(h, 2, .sync_full));
}

test "a fence on Darwin flushes where a later rename is not known to be on the same volume" {
    if (!is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(.rename, 1, .ACCES)} });
    defer h.destroy();
    const io = h.io();
    // Synced by a commit of its own, the batch does not sync it again and
    // so learns no volume from it.
    var later = try pending(io, s.dir(), "later", "l");
    defer later.discard(io);
    try testing.expectError(error.AccessDenied, later.commit(io, .{}));
    h.setPlan(&.{});
    var first = try pending(io, s.dir(), "first", "f");
    defer first.discard(io);
    var slots: [3]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &first, .replace);
    batch.fence();
    batch.addPending(io, &later, .replace);
    h.reset();
    _ = try batch.commit(io, .{ .parallel = 1 });
    try testing.expectEqual(@as(usize, 1), try countAfterRename(h, 1, .sync_writeout));
    try testing.expectEqual(@as(usize, 0), try countAfterRename(h, 1, .sync_barrier));
    try testing.expectEqual(@as(usize, 1), try countAfterRename(h, 1, .sync_full));
}

test "keep_existing on a taken name syncs the existing file inside the batch" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("obj", "theirs");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var p = try pending(io, s.dir(), "obj", "ours");
    defer p.discard(io);
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &p, .keep_existing);
    const reached = try batch.commit(io, .{ .parallel = 1 });
    try testing.expect(reached.atLeast(.data));
    try testing.expectEqual(airlock.Pending.State.kept, p.state());
    try expectContents(&s, "obj", "theirs");
    try testing.expectEqual(@as(u32, 1), h.count(.open_file));
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).prefixed);
    // Whoever made the name may never have synced its directory: the
    // batch syncs the entry as it syncs the file.
    if (is_linux) {
        try testing.expectEqual(@as(u32, 1), h.count(.sync_dir));
    } else {
        // A W on the directory, which names no file, before the one flush.
        var dir_writeouts: u32 = 0;
        for (h.fio.trace().records()) |r| {
            const f = r.event.foreign orelse continue;
            if (f.call == @backingInt(Call.sync_writeout) and r.event.subject.path == null) dir_writeouts += 1;
        }
        try testing.expectEqual(@as(u32, 1), dir_writeouts);
        // Windows has no barrier: a flush before the renames and one after.
        try testing.expectEqual(@as(u32, if (is_windows) 2 else 1), h.count(.sync_full));
    }
}

test "a failed sync poisons the batch: nothing renamed, temps gone, the slot named" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const first: Call = if (is_linux) .sync_data else .sync_writeout;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(first, 2, io_error)} });
    defer h.destroy();
    const io = h.io();
    var a = try pending(io, s.dir(), "a", "a");
    defer a.discard(io);
    var b = try pending(io, s.dir(), "b", "b");
    defer b.discard(io);
    var slots: [4]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &a, .replace);
    batch.addPending(io, &b, .replace);
    try testing.expectError(error.InputOutput, batch.commit(io, .{ .parallel = 1 }));
    const failure = batch.failure().?;
    try testing.expectEqual(try airlock.Batch.SlotIndex.from(1, slots.len), failure.slot);
    try testing.expectEqual(@as(anyerror, error.InputOutput), failure.cause);
    try testing.expectEqual(airlock.Pending.State.poisoned, b.state());
    try testing.expectEqual(airlock.Pending.State.discarded, a.state());
    try expectContents(&s, "a", null);
    try expectContents(&s, "b", null);
    try testing.expectEqual(@as(usize, 0), (try s.entries(".")).count);
}

test "a failure after the directories were sorted names the slot by when it was added" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const names = [_][]const u8{ "d0", "d1", "d2" };
    var dirs: [3]Io.Dir = undefined;
    var ids: [3]airlock.FileId = undefined;
    for (names, &dirs, &ids) |name, *dir, *id| {
        try s.dir().createDir(testing.io, name, .default_dir);
        dir.* = try s.dir().openDir(testing.io, name, .{});
        id.* = try airlock.FileId.ofPath(testing.io, s.dir(), name, .{});
    }
    defer for (dirs) |dir| dir.close(testing.io);
    // Added from the largest identity to the smallest: a commit syncs the
    // directories smallest first, so the first sync is the last slot added.
    var added = [_]usize{ 0, 1, 2 };
    std.mem.sort(usize, &added, &ids, struct {
        fn larger(by: *const [3]airlock.FileId, a: usize, b: usize) bool {
            return by[a].order(by[b]) == .gt;
        }
    }.larger);
    const first: Call = if (is_linux) .sync_dir else .sync_writeout;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(first, 1, io_error)} });
    defer h.destroy();
    const io = h.io();
    var slots: [3]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    for (added) |i| batch.addDir(dirs[i]);
    try testing.expectError(error.InputOutput, batch.commit(io, .{ .parallel = 1 }));
    const failure = batch.failure().?;
    try testing.expectEqual(try airlock.Batch.SlotIndex.from(2, slots.len), failure.slot);
}

test "a failure after a rename is PublishedNotDurable" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const after: Call = if (is_linux) .sync_dir else if (is_darwin) .sync_full else .sync_full;
    const n: u32 = if (is_windows) 2 else 1;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(after, n, io_error)} });
    defer h.destroy();
    const io = h.io();
    var a = try pending(io, s.dir(), "a", "a");
    defer a.discard(io);
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &a, .replace);
    try testing.expectError(error.PublishedNotDurable, batch.commit(io, .{ .parallel = 1 }));
    try testing.expectEqual(@as(anyerror, error.InputOutput), batch.failure().?.cause);
    try expectContents(&s, "a", "a");
}

test "a batch says how much room it has left; the caller commits a full one and starts the next" {
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    try testing.expectEqual(@as(usize, 2), batch.room());
    batch.fence();
    try testing.expectEqual(@as(usize, 1), batch.room());
    batch.fence();
    try testing.expectEqual(@as(usize, 0), batch.room());
    batch.reset(testing.io);
    try testing.expectEqual(@as(usize, 2), batch.room());
}

test "Linux and Darwin sync concurrently and the calls are the same multiset" {
    if (!is_linux and !is_darwin) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    var names: [16][8]u8 = undefined;
    var counts: [2][@typeInfo(Call).@"enum".field_names.len]u32 = undefined;
    for ([_]u8{ 1, 16 }, 0..) |parallel, round| {
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        const io = h.io();
        var ps: [16]airlock.Pending = undefined;
        for (&ps, &names, 0..) |*p, *name, i| {
            const n = std.mem.print(name, "f{d}-{d}", .{ i, round }) catch unreachable; // unreachable: 8 bytes hold the name
            p.* = try pending(io, s.dir(), n, "x");
        }
        defer for (&ps) |*p| p.discard(io);
        var slots: [16]airlock.Batch.Slot = undefined;
        var batch: airlock.Batch = .init(&slots);
        defer batch.reset(io);
        for (&ps) |*p| batch.addPending(io, p, .replace);
        h.reset();
        _ = try batch.commit(io, .{ .parallel = parallel });
        for (&counts[round], 0..) |*c, i| c.* = h.count(@fromBackingInt(@as(u8, @intCast(i))));
    }
    try testing.expectEqualSlices(u32, &counts[0], &counts[1]);
}

test "two hundred nested pendings stay within one descriptor each, plus parallel" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const count = 200;
    var names: [count][16]u8 = undefined;
    var ps: [count]airlock.Pending = undefined;
    var slots: [count]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    const before = seam.openDescriptors();
    for (&ps, &names, 0..) |*p, *name, i| {
        const n = std.mem.print(name, "d{d}/f", .{i % 50}) catch unreachable; // unreachable: 16 bytes hold the name
        if (i < 50) try s.dir().createDirPath(io, n[0 .. n.len - 2]);
        p.* = try airlock.create(io, s.dir(), n, .{});
        batch.addPending(io, p, .replace);
    }
    defer for (&ps) |*p| p.discard(io);
    try testing.expect(seam.openDescriptors() - before <= count);
    _ = try batch.commit(io, .{ .parallel = 1 });
    try testing.expectEqual(before, seam.openDescriptors());
}

test "Windows: two directories that differ only in the device name are two volumes" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    // A cloned volume keeps the serial and the file ids; only the NT
    // device name tells it apart. Give the second slot another one.
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .volume_name, .n = 2 } }, .fault = .{ .value = 0xfeed } },
    } });
    defer h.destroy();
    const io = h.io();
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addDir(s.dir());
    batch.addDir(s.dir());
    _ = try batch.commit(io, .{});
    try testing.expectEqual(@as(u32, 2), h.count(.sync_writeout));
    try testing.expectEqual(@as(u32, 2), h.count(.sync_full));
}

test "Windows: NO_SYNC refused (ReFS) flushes each file instead" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ "x", "y" }) |name| try s.write(name, name);
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.sync_writeout, .INVALID_PARAMETER)} });
    defer h.destroy();
    const io = h.io();
    const x = try s.dir().openFile(testing.io, "x", .{ .mode = .read_write });
    defer x.close(testing.io);
    const y = try s.dir().openFile(testing.io, "y", .{ .mode = .read_write });
    defer y.close(testing.io);
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addFile(x);
    batch.addFile(y);
    try testing.expectEqual(airlock.Reached.full, try batch.commit(io, .{}));
    // A flush per file, and no volume flush for what they covered.
    try testing.expectEqual(@as(u32, 2), h.count(.sync_full));
}

test "Windows: a batch where no directory can be opened for its flush is ordered" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var p = try pending(io, s.dir(), "a", "a");
    defer p.discard(io);
    var slots: [1]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &p, .replace);
    const refusals = [_]seam.Plan.Entry{seam.always(.open_dir, seam.refused)};
    h.setPlan(&refusals);
    try testing.expectEqual(airlock.Reached.ordered, try batch.commit(io, .{}));
    try expectContents(&s, "a", "a");
}

test "Windows: a batch that refuses publishes nothing where no directory can be opened for its flush" {
    if (!is_windows) return error.SkipZigTest;
    // At `data` every directory is flushed, at `ordered` one a fence follows.
    for ([_]airlock.Level{ .data, .ordered }) |level| {
        var s: harness.Scratch = .init();
        defer s.cleanup();
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        const io = h.io();
        var p = try pending(io, s.dir(), "a", "a");
        defer p.discard(io);
        var slots: [2]airlock.Batch.Slot = undefined;
        var batch: airlock.Batch = .init(&slots);
        defer batch.reset(io);
        batch.addPending(io, &p, .replace);
        batch.fence();
        const refusals = [_]seam.Plan.Entry{seam.always(.open_dir, seam.refused)};
        h.setPlan(&refusals);
        try testing.expectError(error.LevelUnavailable, batch.commitOrRefuse(io, .{ .level = level }));
        try testing.expectEqual(@as(u32, 0), h.count(.win_rename_ex));
        try expectContents(&s, "a", null);
    }
}

test "pendings in as many directories as slots stay within one descriptor per slot, plus parallel, at the peak" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const count = 96;
    const parallel = 4;
    const h = try Seam.create(testing.allocator, testing.io, .{ .trace = .off, .sample_descriptors = true });
    defer h.destroy();
    const io = h.io();
    var names: [count][16]u8 = undefined;
    var ps: [count]airlock.Pending = undefined;
    var slots: [count]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    const before = seam.openDescriptors();
    for (&ps, &names, 0..) |*p, *name, i| {
        const n = std.mem.print(name, "d{d}/f", .{i}) catch unreachable; // unreachable: 16 bytes hold the name
        try s.dir().createDirPath(testing.io, n[0 .. n.len - 2]);
        p.* = try pending(io, s.dir(), n, "x");
        batch.addPending(io, p, .replace);
    }
    defer for (&ps) |*p| p.discard(io);
    h.reset();
    _ = try batch.commit(io, .{ .parallel = parallel });
    // Each pending holds its temp; the batch may add `parallel` more.
    try testing.expect(h.peakDescriptors().? - before <= count + parallel);
    try testing.expectEqual(before, seam.openDescriptors());
}

test "addPath files are opened parallel at a time and closed after their sync" {
    if (is_windows or !is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const count = 64;
    const parallel = 4;
    var names: [count][8]u8 = undefined;
    for (&names, 0..) |*name, i| try s.write(std.mem.print(name, "f{d}", .{i}) catch unreachable, "x"); // unreachable: 8 bytes hold the name
    const h = try Seam.create(testing.allocator, testing.io, .{ .trace = .off, .sample_descriptors = true });
    defer h.destroy();
    const io = h.io();
    var slots: [count]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    for (&names, 0..) |*name, i| batch.addPath(s.dir(), std.mem.print(name, "f{d}", .{i}) catch unreachable); // unreachable: as above
    const before = seam.openDescriptors();
    h.reset();
    try testing.expect((try batch.commit(io, .{ .parallel = parallel })).atLeast(.data));
    // At most `parallel` open at once, and on macOS one more kept for the
    // volume's flush.
    try testing.expect(h.peakDescriptors().? - before <= parallel + 1);
    try testing.expectEqual(before, seam.openDescriptors());
}

test "a pending a refused rename left synced joins a batch without a second sync" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("a", "old");
    const rename_call: Call = if (is_windows) .win_rename_ex else .rename;
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.fail(rename_call, 1, denied)} });
    defer h.destroy();
    const io = h.io();
    var p = try pending(io, s.dir(), "a", "new");
    defer p.discard(io);
    try testing.expectError(error.AccessDenied, p.commit(io, .{ .busy_deadline = .fromNanoseconds(0) }));
    h.setPlan(&.{});
    h.reset();
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &p, .replace);
    try testing.expect((try batch.commit(io, .{ .parallel = 1 })).atLeast(.data));
    try expectContents(&s, "a", "new");
    // The temp was synced by the first commit and, on POSIX, closed: the
    // batch makes no call on it before the rename.
    for (h.fio.trace().records()) |r| {
        const f = r.event.foreign orelse continue;
        const c: Call = @fromBackingInt(@as(u8, @intCast(f.call)));
        if (c == rename_call) break;
        switch (c) {
            .sync_full, .sync_barrier, .sync_data, .sync_plain, .sync_writeout => return error.TestUnexpectedSync,
            else => {},
        }
    }
}

test "a synced pending is what its first sync reached: a batch refuses it below the level, or reports it" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const rename_call: Call = if (is_windows) .win_rename_ex else .rename;
    const denied: seam.Code = if (is_windows) .ACCESS_DENIED else .ACCES;
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{ seam.fail(rename_call, 1, denied), seam.fail(rename_call, 2, denied) } });
    defer h.destroy();
    const io = h.io();
    // Two pendings committed with no sync, their renames denied: synced at
    // `none`, and on POSIX closed, so nothing can sync them now.
    var p = try pending(io, s.dir(), "a", "new");
    defer p.discard(io);
    var q = try pending(io, s.dir(), "b", "new");
    defer q.discard(io);
    try testing.expectError(error.AccessDenied, p.commit(io, .{ .level = .none, .busy_deadline = .fromNanoseconds(0) }));
    try testing.expectError(error.AccessDenied, q.commit(io, .{ .level = .none, .busy_deadline = .fromNanoseconds(0) }));
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &p, .replace);
    try testing.expectError(error.LevelUnavailable, batch.commitOrRefuse(io, .{ .level = .data, .parallel = 1 }));
    try expectContents(&s, "a", null);
    batch.reset(io);
    batch.addPending(io, &q, .replace);
    try testing.expectEqual(airlock.Reached.none, try batch.commit(io, .{ .level = .data, .parallel = 1 }));
    try expectContents(&s, "b", "new");
}

test "Windows: a batch syncs a read-only file it keeps, and leaves it read-only" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    // A loose object as git and relic leave it: read-only.
    const read_only: Io.File.Permissions = @fromBackingInt(1); // FILE_ATTRIBUTE_READONLY
    _ = try airlock.writeFile(testing.io, s.dir(), "obj", "theirs", .{ .create = .{ .mode = .{ .exact = read_only } } });
    try expectReadOnly(s.dir(), "obj");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var p = try pending(io, s.dir(), "obj", "ours");
    defer p.discard(io);
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &p, .keep_existing);
    try testing.expect((try batch.commit(io, .{ .parallel = 1 })).atLeast(.data));
    try expectContents(&s, "obj", "theirs");
    try expectReadOnly(s.dir(), "obj");
    try testing.expect((try airlock.syncPath(io, s.dir(), "obj", .{})).atLeast(.data));
    try expectReadOnly(s.dir(), "obj");
}

test "Windows: a sync of a read-only file that another sync of it overtakes is made all the same" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const io = testing.io;
    const read_only: Io.File.Permissions = @fromBackingInt(1); // FILE_ATTRIBUTE_READONLY
    _ = try airlock.writeFile(io, s.dir(), "obj", "x", .{ .create = .{ .mode = .{ .exact = read_only } } });
    try s.write("clear", "x");
    {
        // Denied while the file was read-only, and found with the attribute
        // clear: the other sync is between its own two steps.
        const h = try Seam.create(testing.allocator, io, .{ .plan = &.{seam.fail(.open_file, 1, .ACCESS_DENIED)} });
        defer h.destroy();
        try testing.expect((try airlock.syncPath(h.io(), s.dir(), "clear", .{})).atLeast(.data));
    }
    {
        // Both at once, over and over: each meets the other at any step.
        const Task = struct {
            fn run(dir: Io.Dir) !void {
                for (0..32) |_| try testing.expect((try airlock.syncPath(testing.io, dir, "obj", .{})).atLeast(.data));
            }
        };
        var other = try io.concurrent(Task.run, .{s.dir()});
        // the test's verdict is already made; cancelling a task that has ended is the cleanup
        defer _ = other.cancel(io) catch {};
        try Task.run(s.dir());
        try other.await(io);
        try expectReadOnly(s.dir(), "obj");
    }
    // Denied for another reason, it is said at once.
    const h = try Seam.create(testing.allocator, io, .{ .plan = &.{ seam.fail(.open_file, 1, .ACCESS_DENIED), seam.fail(.open_file, 3, .ACCESS_DENIED) } });
    defer h.destroy();
    try testing.expectError(error.AccessDenied, airlock.syncPath(h.io(), s.dir(), "clear", .{}));
}

test "Windows: a sync waits for a file another process holds, as long as it is told to" {
    if (!is_windows) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    try s.write("obj", "theirs");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    const at: seam.Plan.At = .{ .nth = .{ .call = .open_file, .n = 1, .path = .{ .exact = "obj" } } };
    const once = [_]seam.Plan.Entry{.{ .at = at, .fault = .{ .code = .SHARING_VIOLATION } }};
    const always = [_]seam.Plan.Entry{.{ .at = at, .fault = .{ .code = .SHARING_VIOLATION }, .times = 0 }};
    var slots: [1]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    for ([_]bool{ true, false }) |by_path| {
        var p = try pending(io, s.dir(), "obj", "ours");
        defer p.discard(io);
        if (by_path) batch.addPath(s.dir(), "obj") else batch.addPending(io, &p, .keep_existing);
        h.setPlan(&once);
        try testing.expect((try batch.commit(io, .{ .parallel = 1 })).atLeast(.data));
        batch.reset(io);
        try expectContents(&s, "obj", "theirs");
    }
    h.setPlan(&once);
    try testing.expect((try airlock.syncPath(io, s.dir(), "obj", .{})).atLeast(.data));
    batch.addPath(s.dir(), "obj");
    h.setPlan(&always);
    try testing.expectError(error.FileBusy, batch.commit(io, .{ .parallel = 1, .busy_deadline = .zero }));
}

/// Windows: the file refuses an open for writing.
fn expectReadOnly(dir: Io.Dir, name: []const u8) !void {
    const file = dir.openFile(testing.io, name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => |e| return e,
    };
    file.close(testing.io);
    return error.TestExpectedReadOnly;
}

test "a batch at every level publishes the bytes still in a pending's writer" {
    if (!is_tested_os) return error.SkipZigTest;
    for ([_]airlock.Level{ .none, .ordered, .data }) |level| {
        var s: harness.Scratch = .init();
        defer s.cleanup();
        const io = testing.io;
        var p = try airlock.create(io, s.dir(), "a", .{});
        defer p.discard(io);
        var buffer: [16]u8 = undefined;
        try p.writer(io, &buffer).writeAll("buffered");
        var slots: [1]airlock.Batch.Slot = undefined;
        var batch: airlock.Batch = .init(&slots);
        defer batch.reset(io);
        batch.addPending(io, &p, .replace);
        _ = try batch.commit(io, .{ .level = level });
        try expectContents(&s, "a", "buffered");
    }
}

test "a batch at none whose writer cannot write its last bytes publishes nothing" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    for ([_][]const u8{ "a", "b" }) |name| try s.write(name, "old");
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    try h.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } }});
    const io = h.io();
    var a = try pending(io, s.dir(), "a", "new");
    defer a.discard(io);
    var b = try airlock.create(io, s.dir(), "b", .{});
    defer b.discard(io);
    var buffer: [16]u8 = undefined;
    try b.writer(io, &buffer).writeAll("buffered");
    var slots: [2]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    batch.addPending(io, &a, .replace);
    batch.addPending(io, &b, .replace);
    try testing.expectError(error.NoSpaceLeft, batch.commit(io, .{ .level = .none }));
    try testing.expectEqual(try airlock.Batch.SlotIndex.from(1, slots.len), batch.failure().?.slot);
    for ([_][]const u8{ "a", "b" }) |name| try expectContents(&s, name, "old");
    try testing.expectEqual(@as(usize, 2), (try s.entries(".")).count);
}

test "in place: a batch at none publishes files with no rename" {
    if (!is_tested_os) return error.SkipZigTest;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var ps: [3]airlock.Pending = undefined;
    for (&ps, [_][]const u8{ "a", "b", "c" }) |*p, name| {
        p.* = try airlock.create(io, s.dir(), name, .{ .temp = .in_place });
        try p.file().writePositionalAll(io, name, 0);
    }
    defer for (&ps) |*p| p.discard(io);
    var slots: [8]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    for (&ps) |*p| batch.addPending(io, p, .replace);
    h.reset();
    const reached = try batch.commit(io, .{ .level = .none, .parallel = 1 });
    try testing.expectEqual(airlock.Reached.none, reached);
    for ([_][]const u8{ "a", "b", "c" }) |name| try expectContents(&s, name, name);
    try testing.expectEqual(@as(u32, 0), h.count(.rename) + h.count(.rename_noreplace) + h.count(.win_rename_ex));
}
