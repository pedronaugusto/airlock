//! `copyFile`: a durable copy, cloned where the filesystem clones, copied
//! where it does not, and never under its name until whole.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const airlock = @import("airlock.zig");

const is_darwin = builtin.target.os.tag.isDarwin();

fn expectSame(io: Io, dir: Io.Dir, a: []const u8, b: []const u8) !void {
    const gpa = testing.allocator;
    const x = try dir.readFileAlloc(io, a, gpa, .unlimited);
    defer gpa.free(x);
    const y = try dir.readFileAlloc(io, b, gpa, .unlimited);
    defer gpa.free(y);
    try testing.expectEqualSlices(u8, x, y);
}

fn source(io: Io, dir: Io.Dir, name: []const u8, len: usize, seed: u64) !void {
    const gpa = testing.allocator;
    const bytes = try gpa.alloc(u8, len);
    defer gpa.free(bytes);
    var prng: std.Random.DefaultPrng = .init(seed);
    prng.random().bytes(bytes);
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
}

test "a copy holds the source's bytes at every size, cloned where the filesystem clones" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]usize{ 0, 1, 4095, 4096, 65537, 1 << 20 }, 0..) |len, i| {
        try source(io, tmp.dir, "src", len, i);
        const auto = try airlock.copyFile(io, tmp.dir, "src", tmp.dir, "dst", .{});
        try expectSame(io, tmp.dir, "src", "dst");
        // APFS clones; the CI's ext4 and NTFS copy.
        if (is_darwin) try testing.expectEqual(.clone, auto.by);
        const copied = try airlock.copyFile(io, tmp.dir, "src", tmp.dir, "dst", .{ .clone = .never });
        try testing.expectEqual(.copy, copied.by);
        try expectSame(io, tmp.dir, "src", "dst");
    }
}

test "clone always: a clone, or CloneUnsupported with nothing published" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try source(io, tmp.dir, "src", 10000, 7);
    if (airlock.copyFile(io, tmp.dir, "src", tmp.dir, "dst", .{ .clone = .always })) |copied| {
        try testing.expectEqual(.clone, copied.by);
        try expectSame(io, tmp.dir, "src", "dst");
    } else |err| {
        try testing.expectEqual(error.CloneUnsupported, err);
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, "dst", .{}));
    }
}

test "a copy replaces its destination whole, and a missing source touches nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "dst", .data = "old" });
    try testing.expectError(error.FileNotFound, airlock.copyFile(io, tmp.dir, "missing", tmp.dir, "dst", .{}));
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("old", try tmp.dir.readFile(io, "dst", &buffer));
    try source(io, tmp.dir, "src", 3000, 3);
    _ = try airlock.copyFile(io, tmp.dir, "src", tmp.dir, "dst", .{});
    try expectSame(io, tmp.dir, "src", "dst");
    // Only the copy is left: no temp beside it.
    var names: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(io)) |_| names += 1;
    try testing.expectEqual(2, names);
}

test "a copy takes the source's permissions, or those asked" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try source(io, tmp.dir, "src", 100, 1);
    try tmp.dir.setFilePermissions(io, "src", .fromMode(0o640), .{});
    for ([_]bool{ true, false }) |clone| {
        _ = try airlock.copyFile(io, tmp.dir, "src", tmp.dir, "a", .{ .clone = if (clone) .auto else .never });
        try testing.expectEqual(0o640, (try tmp.dir.statFile(io, "a", .{})).permissions.toMode() & 0o777);
        _ = try airlock.copyFile(io, tmp.dir, "src", tmp.dir, "b", .{ .clone = if (clone) .auto else .never, .mode = .{ .exact = .fromMode(0o600) } });
        try testing.expectEqual(0o600, (try tmp.dir.statFile(io, "b", .{})).permissions.toMode() & 0o777);
    }
}

test "copies made durable together: each a pending filled by copyFrom, one batch commits them" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sizes = [_]usize{ 0, 4096, 70000 };
    const sources = [_][]const u8{ "src0", "src1", "src2" };
    // Borrowed by each pending until the batch commits it.
    const dests = [_][]const u8{ "dst0", "dst1", "dst2" };
    var pendings: [sizes.len]airlock.Pending = undefined;
    var count: usize = 0;
    defer for (pendings[0..count]) |*p| p.discard(io);
    var slots: [sizes.len + 1]airlock.Batch.Slot = undefined;
    var batch: airlock.Batch = .init(&slots);
    defer batch.reset(io);
    for (sizes, sources, dests, 0..) |len, src, dst, i| {
        try source(io, tmp.dir, src, len, i);
        const from = try tmp.dir.openFile(io, src, .{});
        defer from.close(io);
        pendings[count] = try airlock.create(io, tmp.dir, dst, .{});
        count += 1;
        const by = try pendings[count - 1].copyFrom(io, from, .{});
        if (is_darwin) try testing.expectEqual(.clone, by);
        batch.addPending(io, &pendings[count - 1], .replace);
    }
    batch.addDir(tmp.dir);
    _ = try batch.commit(io, .{});
    for (sources, dests) |src, dst| try expectSame(io, tmp.dir, src, dst);
}

test "a limit copies the source's first bytes, and a source shorter than it is EndOfStream" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try source(io, tmp.dir, "src", 20000, 5);
    const from = try tmp.dir.openFile(io, "src", .{});
    defer from.close(io);
    for ([_]u64{ 0, 1, 12345, 20000 }) |limit| {
        var p = try airlock.create(io, tmp.dir, "dst", .{});
        defer p.discard(io);
        try testing.expectEqual(.copy, try p.copyFrom(io, from, .{ .limit = limit }));
        _ = try p.commit(io, .{});
        const gpa = testing.allocator;
        const whole = try tmp.dir.readFileAlloc(io, "src", gpa, .unlimited);
        defer gpa.free(whole);
        const got = try tmp.dir.readFileAlloc(io, "dst", gpa, .unlimited);
        defer gpa.free(got);
        try testing.expectEqualSlices(u8, whole[0..@intCast(limit)], got);
    }
    var p = try airlock.create(io, tmp.dir, "short", .{});
    defer p.discard(io);
    try testing.expectError(error.EndOfStream, p.copyFrom(io, from, .{ .limit = 20001 }));
}

test "a copy is of the whole source, wherever its descriptor stands" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try source(io, tmp.dir, "src", 3000, 9);
    const from = try tmp.dir.openFile(io, "src", .{});
    defer from.close(io);
    var start: [1000]u8 = undefined;
    try testing.expect(try from.readStreaming(io, &.{&start}) > 0);
    // Part of it read, and then copied before.
    for (0..2) |_| {
        var p = try airlock.create(io, tmp.dir, "dst", .{});
        defer p.discard(io);
        try testing.expectEqual(.copy, try p.copyFrom(io, from, .{ .clone = .never, .size = 3000 }));
        _ = try p.commit(io, .{});
        try expectSame(io, tmp.dir, "src", "dst");
    }
}

test "a copy whose bytes are not the size its stat gave is SourceChanged, and publishes nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "src", .data = "abc" });
    const src = try tmp.dir.openFile(io, "src", .{});
    defer src.close(io);
    // A source cut short under the copy, as a short read of nothing at its end makes it look.
    var p = try airlock.create(io, tmp.dir, "dst", .{});
    defer p.discard(io);
    try testing.expectError(error.SourceChanged, p.copyFrom(io, src, .{ .clone = .never, .size = 5 }));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "dst", .{}));
    var q = try airlock.create(io, tmp.dir, "dst", .{});
    defer q.discard(io);
    try testing.expectEqual(airlock.By.copy, try q.copyFrom(io, src, .{ .clone = .never, .size = 3 }));
}

test "on Darwin an exact temp is copied, and clone always refuses it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try source(io, tmp.dir, "src", 3000, 2);
    const from = try tmp.dir.openFile(io, "src", .{});
    defer from.close(io);
    {
        var p = try airlock.create(io, tmp.dir, "dst", .{ .temp = .{ .exact = "dst.new" } });
        defer p.discard(io);
        const by = try p.copyFrom(io, from, .{});
        if (is_darwin) try testing.expectEqual(.copy, by);
        _ = try p.commit(io, .{});
        try expectSame(io, tmp.dir, "src", "dst");
    }
    if (!is_darwin) return;
    var p = try airlock.create(io, tmp.dir, "other", .{ .temp = .{ .exact = "other.new" } });
    defer p.discard(io);
    try testing.expectError(error.CloneUnsupported, p.copyFrom(io, from, .{ .clone = .always }));
}

test "on Darwin a temp named for its destination is copied, however long the name is" {
    if (!is_darwin) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try source(io, tmp.dir, "src", 3000, 6);
    const from = try tmp.dir.openFile(io, "src", .{});
    defer from.close(io);
    // With the suffix, as long as a random name, and past the longest one.
    for ([_][]const u8{ "a-name-of-thirty-characters-xx", "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" }) |name| {
        {
            var p = try airlock.create(io, tmp.dir, name, .{ .temp = .{ .suffix = ".lock" } });
            defer p.discard(io);
            try testing.expectError(error.CloneUnsupported, p.copyFrom(io, from, .{ .clone = .always }));
        }
        var lock = try airlock.lock(io, tmp.dir, name, .{});
        defer lock.release(io);
        try testing.expectEqual(.copy, try lock.pending.copyFrom(io, from, .{}));
        _ = try lock.commit(io, .{});
        try expectSame(io, tmp.dir, "src", name);
    }
}

test "a clone of an old file, not yet committed, is no leftover to prune" {
    if (!is_darwin) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try source(io, tmp.dir, "src", 3000, 8);
    try airlock.setTimes(io, tmp.dir, "src", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * 1_000_000_000 } } });
    const from = try tmp.dir.openFile(io, "src", .{});
    defer from.close(io);
    var p = try airlock.create(io, tmp.dir, "dst", .{});
    defer p.discard(io);
    try testing.expectEqual(.clone, try p.copyFrom(io, from, .{}));
    try testing.expectEqual(@as(u32, 0), try airlock.pruneTemps(io, tmp.dir, ".", .{}));
    _ = try p.commit(io, .{});
    try expectSame(io, tmp.dir, "src", "dst");
}

test "a pending filled from a file is written on, a clone as a copy, whatever the file's permissions" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |read_only| for ([_]bool{ true, false }) |clone| {
        try source(io, tmp.dir, "src", 3000, 9);
        if (builtin.target.os.tag != .windows) try tmp.dir.setFilePermissions(io, "src", .fromMode(if (read_only) 0o444 else 0o644), .{});
        {
            const from = try tmp.dir.openFile(io, "src", .{});
            defer from.close(io);
            var p = try airlock.create(io, tmp.dir, "dst", .{ .mode = .{ .exact = .default_file } });
            defer p.discard(io);
            const by = try p.copyFrom(io, from, .{ .clone = if (clone) .auto else .never });
            if (is_darwin) try testing.expectEqual(if (clone) airlock.By.clone else airlock.By.copy, by);
            try p.file().writePositionalAll(io, "more", 3000);
            _ = try p.commit(io, .{});
        }
        try tmp.dir.deleteFile(io, "src");
        const bytes = try tmp.dir.readFileAlloc(io, "dst", testing.allocator, .unlimited);
        defer testing.allocator.free(bytes);
        try testing.expectEqual(3004, bytes.len);
        try testing.expectEqualStrings("more", bytes[3000..]);
        if (builtin.target.os.tag != .windows) try testing.expect((try tmp.dir.statFile(io, "dst", .{})).permissions.toMode() & 0o200 != 0);
    };
}

const seam = @import("airlock.testing");
const Seam = seam.Seam;
const is_linux = builtin.target.os.tag == .linux;

test "on Darwin a source open to more than the copy is copied, not cloned" {
    if (!is_darwin) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try source(testing.io, tmp.dir, "src", 5000, 4);
    const private: airlock.CopyOptions = .{ .mode = .{ .exact = .fromMode(0o600) } };
    for ([_]std.posix.mode_t{ 0o644, 0o640, 0o620, 0o600 }) |mode| {
        try tmp.dir.setFilePermissions(testing.io, "src", .fromMode(mode), .{});
        const h = try Seam.create(testing.allocator, testing.io, .{});
        defer h.destroy();
        const copied = try airlock.copyFile(h.io(), tmp.dir, "src", tmp.dir, "dst", private);
        try testing.expectEqual(if (mode == 0o600) airlock.By.clone else airlock.By.copy, copied.by);
        try testing.expectEqual(@as(u32, if (mode == 0o600) 1 else 0), h.count(.clone));
        try expectSame(testing.io, tmp.dir, "src", "dst");
        try testing.expectEqual(0o600, (try tmp.dir.statFile(testing.io, "dst", .{})).permissions.toMode() & 0o777);
    }
}

test "a refused clone is a copy, and a failed clone publishes nothing" {
    // Only where airlock asks for a clone; elsewhere it copies without asking.
    const is_windows = builtin.target.os.tag == .windows;
    if (!is_linux and !is_darwin and !is_windows) return error.SkipZigTest;
    const two_volumes: seam.Code = if (is_windows) .NOT_SAME_DEVICE else .XDEV;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try source(testing.io, tmp.dir, "src", 5000, 9);
    {
        const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.clone, two_volumes)} });
        defer h.destroy();
        const copied = try airlock.copyFile(h.io(), tmp.dir, "src", tmp.dir, "dst", .{});
        try testing.expectEqual(.copy, copied.by);
        try testing.expectEqual(1, h.count(.clone));
        try expectSame(testing.io, tmp.dir, "src", "dst");
        try testing.expectError(error.CloneUnsupported, airlock.copyFile(h.io(), tmp.dir, "src", tmp.dir, "other", .{ .clone = .always }));
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "other", .{}));
    }
    const h = try Seam.create(testing.allocator, testing.io, .{ .plan = &.{seam.always(.clone, seam.io_error)} });
    defer h.destroy();
    try testing.expectError(error.InputOutput, airlock.copyFile(h.io(), tmp.dir, "src", tmp.dir, "failed", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "failed", .{}));
    // Nothing beside the two files: the failed copy's temp is gone.
    var names: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |_| names += 1;
    try testing.expectEqual(2, names);
}
