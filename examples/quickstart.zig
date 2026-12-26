//! A file replaced so that a power cut leaves the old one or the new one.
// --- README:quickstart ---
const std = @import("std");
const airlock = @import("airlock");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const dir = std.Io.Dir.cwd();

    // Readers see the old file or the new one, never a part of it, and
    // once this returns the new one survives a power cut.
    const config = try airlock.writeFile(io, dir, "config.json", "{\"v\":2}\n", .{});
    std.debug.print("config.json: {t}\n", .{config.reached});

    // The same for contents written as they come: nothing is under the
    // name until `commit`.
    var report = try airlock.create(io, dir, "report.txt", .{});
    defer report.discard(io);
    var buffer: [4096]u8 = undefined;
    const out = report.writer(io, &buffer);
    for (1..4) |line| try out.print("line {d}\n", .{line});
    _ = try report.commit(io, .{});
}
// --- README:quickstart ---
