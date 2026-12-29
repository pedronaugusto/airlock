//! The tests of code that calls airlock: a log whose second sync fails, then the same log on a
//! simulated disk.

const std = @import("std");
const airlock = @import("airlock");
const shakedown = @import("shakedown");
const seam = @import("airlock.testing");

/// The code under test: records appended to a file, each synced before `write` returns.
const Log = struct {
    file: std.Io.File,
    end: u64 = 0,

    fn write(log: *Log, io: std.Io, bytes: []const u8) !void {
        try log.file.writePositionalAll(io, bytes, log.end);
        _ = try airlock.syncFile(io, log.file, .{});
        log.end += bytes.len;
    }
};

const record = "one record\n";

test "a log says that its second sync failed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "log", .{});
    defer file.close(io);
    var log: Log = .{ .file = file };

    // --- README:seam ---
    const hooked = try seam.Seam.create(gpa, io, .{ .plan = &.{seam.fail(seam.data_sync, 2, seam.io_error)} });
    defer hooked.destroy();
    try log.write(hooked.io(), record); // the first sync succeeds
    try std.testing.expectError(error.InputOutput, log.write(hooked.io(), record)); // the second fails
    try std.testing.expectEqual(2, hooked.syncs());
    // --- README:seam ---
}

test "a log on a simulated disk" {
    const sim = try shakedown.Sim.init(std.testing.allocator, .{ .seed = 1, .fs = .{} });
    defer sim.deinit();
    try std.testing.expect(sim.run(simulated, .{ std.testing.allocator, sim }) == .finished);
}

fn simulated(gpa: std.mem.Allocator, sim: *shakedown.Sim) !void {
    // --- README:seam-sim ---
    const hooked = try seam.Seam.create(gpa, sim.io(), .{});
    defer hooked.destroy();
    // --- README:seam-sim ---
    const io = hooked.io();
    const file = try std.Io.Dir.cwd().createFile(io, "log", .{});
    defer file.close(io);
    var log: Log = .{ .file = file };
    try log.write(io, record);
    try std.testing.expectEqual(1, hooked.syncs());
}
