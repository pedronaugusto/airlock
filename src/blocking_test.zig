//! Executor integration through shakedown's real-Io seam: publication,
//! cancellation, fallbacks, fences, kept names, and concurrent batches.
const std = @import("std");
const aegis = @import("aegis");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const airlock = @import("airlock.zig");
const seam = @import("airlock.testing");
const harness = @import("testing/harness.zig");

const Calls = aegis.units.Count(enum { call }, u32);
const Workers = aegis.units.Count(enum { worker }, u32);

const Executor = struct {
    calls: aegis.Atomic(Calls) = .init(.fromRaw(0)),
    workers: aegis.Atomic(Workers) = .init(.fromRaw(0)),
    /// The calls made before the one to cancel: null cancels none.
    cancel_after: ?Calls = null,
    blocking: airlock.Blocking = .{ .run = run },

    fn hook(e: *Executor) *airlock.Blocking {
        return &e.blocking;
    }

    fn run(self: *airlock.Blocking, io: Io, job: *airlock.Blocking.Job) Io.Cancelable!void {
        const e: *Executor = @alignCast(@fieldParentPtr("blocking", self));
        try io.checkCancel();
        const before = e.calls.fetchAddWrapping(.fromRaw(1), .monotonic);
        if (e.cancel_after) |after| if (before.eql(after)) return error.Canceled;
        const thread = std.Thread.spawn(.{}, work, .{ e, std.Thread.getCurrentId(), job }) catch @panic("test worker unavailable");
        thread.join();
    }

    fn work(e: *Executor, caller: std.Thread.Id, job: *airlock.Blocking.Job) void {
        aegis.assert.invariant(caller != std.Thread.getCurrentId(), "a blocking job runs on another thread");
        job.execute();
        _ = e.workers.fetchAddWrapping(.fromRaw(1), .monotonic);
    }
};

test "blocking hook runs file and directory syncs elsewhere and none makes no job" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    var e: Executor = .{};
    const io = h.io();
    const file = try s.dir().createFile(io, "file", .{});
    defer file.close(io);
    try file.writePositionalAll(io, "contents", 0);
    _ = try airlock.syncFile(io, file, .{ .level = .none, .blocking = e.hook() });
    _ = try airlock.syncDir(io, s.dir(), .{ .level = .ordered, .blocking = e.hook() });
    try testing.expectEqual(0, e.calls.load(.monotonic).raw());
    _ = try airlock.syncFile(io, file, .{ .blocking = e.hook() });
    _ = try airlock.syncDir(io, s.dir(), .{ .blocking = e.hook() });
    _ = try airlock.syncPath(io, s.dir(), "file", .{ .blocking = e.hook() });
    try testing.expectEqual(h.syncs(), e.workers.load(.monotonic).raw());
    try testing.expectEqual(3, e.calls.load(.monotonic).raw());
}

test "blocking hook cancellation preserves prepublish and postpublish states" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var e: Executor = .{ .cancel_after = .fromRaw(0) };
    var p = try airlock.create(io, s.dir(), "dest", .{});
    defer p.discard(io);
    try p.file().writePositionalAll(io, "new", 0);
    try testing.expectError(error.Canceled, p.commit(io, .{ .blocking = e.hook() }));
    try testing.expectEqual(airlock.Pending.State.open, p.state());
    var buffer: [16]u8 = undefined;
    try testing.expect(s.read("dest", &buffer) == null);
    e.calls.store(.fromRaw(0), .monotonic);
    e.cancel_after = .fromRaw(1);
    try testing.expectError(error.PublishedNotDurable, p.commit(io, .{ .blocking = e.hook() }));
    try testing.expectEqual(airlock.Pending.State.published, p.state());
    try testing.expectEqual(error.Canceled, p.cause().?);
    try testing.expectEqualStrings("new", s.read("dest", &buffer).?);
}

test "blocking hook leaves shakedown refusal retries and final sync failures intact" {
    // The BSDs' chain is one call, their plain fsync, so a refusal of it has
    // no fallback to count: there the plan only interrupts it once.
    const bsd = !builtin.target.os.tag.isDarwin() and builtin.target.os.tag != .linux and builtin.target.os.tag != .windows;
    const first: seam.Call = if (builtin.target.os.tag.isDarwin()) .sync_full else if (bsd) .sync_plain else .sync_data;
    const refused: seam.Code = if (builtin.target.os.tag == .windows) .INVALID_PARAMETER else .INVAL;
    const interrupted: seam.Code = if (builtin.target.os.tag == .windows) .CANCELLED else .INTR;
    const failed: seam.Code = if (builtin.target.os.tag == .windows) .IO_DEVICE_ERROR else .IO;
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const plan: []const seam.Plan.Entry = if (bsd) &.{seam.fail(first, 1, interrupted)} else &.{ seam.fail(first, 1, interrupted), seam.fail(first, 2, refused) };
    const h = try seam.Seam.create(testing.allocator, testing.io, .{ .plan = plan });
    defer h.destroy();
    const file = try s.dir().createFile(h.io(), "file", .{});
    defer file.close(h.io());
    var e: Executor = .{};
    const reached = try airlock.syncFile(h.io(), file, .{ .blocking = e.hook() });
    try testing.expectEqual(if (builtin.target.os.tag.isDarwin()) airlock.Reached.written else airlock.Reached.full, reached);
    try testing.expectEqual(1, e.calls.load(.monotonic).raw());
    try testing.expectEqual(if (bsd) 2 else 3, h.syncs());
    h.setPlan(&.{seam.always(first, failed)});
    try testing.expectError(error.InputOutput, airlock.syncFile(h.io(), file, .{ .blocking = e.hook() }));
    try testing.expectEqual(1, e.calls.load(.monotonic).raw());
}

test "blocking hook reaches batch fences kept files and all name operations" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var e: Executor = .{};
    try s.write("kept", "same");
    var slots: [4]airlock.Batch.Slot = undefined;
    var b: airlock.Batch = .init(&slots);
    defer b.reset(io);
    var kept = try airlock.create(io, s.dir(), "kept", .{});
    defer kept.discard(io);
    try kept.file().writePositionalAll(io, "same", 0);
    b.addPending(io, &kept, .keep_existing);
    b.fence();
    var p = try airlock.create(io, s.dir(), "published", .{});
    defer p.discard(io);
    try p.file().writePositionalAll(io, "new", 0);
    b.addPending(io, &p, .replace);
    try testing.expect((try b.commitOrRefuse(io, .{ .blocking = e.hook() })).atLeast(.data));
    const sync: airlock.SyncOptions = .{ .blocking = e.hook() };
    _ = try airlock.rename(io, s.dir(), "published", s.dir(), "renamed", .{ .sync = sync });
    _ = try airlock.remove(io, s.dir(), "renamed", .{ .sync = sync });
    _ = try airlock.makePath(io, s.dir(), "a/b", .{ .sync = sync });
    if (builtin.target.os.tag != .windows) _ = try airlock.symLinkOrRefuse(io, s.dir(), "kept", "link", .{ .sync = sync });
    try testing.expectEqual(h.syncs(), e.workers.load(.monotonic).raw());
    try testing.expectEqual(e.calls.load(.monotonic).raw(), e.workers.load(.monotonic).raw());
}

test "blocking hook permits concurrent batch jobs and reads errno on the worker" {
    var s: harness.Scratch = .init();
    defer s.cleanup();
    const h = try seam.Seam.create(testing.allocator, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var e: Executor = .{};
    var files: [16]Io.File = undefined;
    var opened: usize = 0;
    defer for (files[0..opened]) |f| f.close(io);
    var slots: [16]airlock.Batch.Slot = undefined;
    var b: airlock.Batch = .init(&slots);
    defer b.reset(io);
    for (&files, 0..) |*f, i| {
        var name: [16]u8 = undefined;
        f.* = try s.dir().createFile(io, try std.mem.print(&name, "f{d}", .{i}), .{});
        opened += 1;
        try f.writePositionalAll(io, "dirty", 0);
        b.addFile(f.*);
    }
    try testing.expect((try b.commit(io, .{ .parallel = 16, .blocking = e.hook() })).atLeast(.data));
    try testing.expectEqual(h.syncs(), e.workers.load(.monotonic).raw());
    if (builtin.target.os.tag == .linux) {
        const sys = @import("sys.zig");
        try testing.expectError(error.BadHandle, sys.linuxFsync(io, e.hook(), -1, .sync_full, null));
    }
}
