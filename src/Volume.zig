//! What volume a directory is on, as the platform describes it: whether it
//! is another machine's, and its file system's type name. What a program
//! asks before it puts something there that not every volume holds, such
//! as a Unix socket.
//!
//! A raw call like airlock's others: a test's seam decides it, and over a
//! simulation the volume is local and has no name.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const sys = @import("sys.zig");

const Volume = @This();

/// Mounted from another machine. Darwin and the BSDs: the volume is not
/// `MNT_LOCAL`. Linux, by the file system's magic number: NFS, SMB and
/// CIFS, AFS, Coda, and FUSE, whose server may be anywhere. Windows: a
/// remote device.
remote: bool,
name_bytes: [32]u8,
name_len: u8,

pub const Error = sys.VolumeError;

/// The volume `dir` is on.
pub fn of(io: Io, dir: Io.Dir) Error!Volume {
    const info = try sys.volumeOf(io, dir.handle);
    return .{ .remote = info.remote, .name_bytes = info.name, .name_len = info.name_len };
}

/// How much a volume holds, in bytes.
pub const Space = sys.Space;

/// What `space` can fail with.
pub const SpaceError = sys.SpaceError;

/// How much the volume `dir` is on holds, how much of it is free, and how much
/// the user who asks may take (`Space.available`): one call, and right for a
/// moment. Other programs write to the volume too, so a file that would fit can
/// still meet `error.NoSpaceLeft`; `reserve` takes its space ahead. Over a
/// simulated disk, which has no size, `error.SpaceUnknown`, or what
/// `airlock.testing`'s `Options.space` says.
pub fn space(io: Io, dir: Io.Dir) SpaceError!Space {
    return sys.spaceOf(io, dir.handle);
}

/// The file system's type name, as the platform names it: Darwin's
/// `f_fstypename` (`apfs`, `smbfs`, `msdos`), the type Linux's mount table
/// gives the mount (`ext4`, `nfs4`, `vfat`; for a network file system
/// whose mount is not listed, its kind), Windows' file system name
/// (`NTFS`, `FAT32`). Empty where nothing names it.
pub fn name(v: *const Volume) []const u8 {
    return v.name_bytes[0..v.name_len];
}

test "the volume a temporary directory is on is local and named" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const v = try of(io, tmp.dir);
    try std.testing.expect(!v.remote);
    try std.testing.expect(v.name().len != 0);
}

test "a volume's space: what is free is within the whole, and what a user may take within that" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try space(io, tmp.dir);
    try std.testing.expect(s.block != 0);
    try std.testing.expect(s.total != 0 and s.free <= s.total);
    try std.testing.expect(s.available <= s.free);
}

test "a volume's space is a raw call a seam decides, or gives" {
    const io = std.testing.io;
    const testing = @import("airlock.testing");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const full: Space = .{ .total = 1 << 30, .free = 4096, .available = 0, .block = 4096 };
    const plan = [_]testing.Plan.Entry{testing.fail(.statfs, 1, if (builtin.target.os.tag == .windows) .ACCESS_DENIED else .ACCES)};
    for ([_]?Space{ null, full }) |given| {
        const s = try testing.Seam.create(std.testing.allocator, io, .{ .plan = &plan, .space = given });
        defer s.destroy();
        try std.testing.expectError(error.AccessDenied, space(s.io(), tmp.dir));
        const got = try space(s.io(), tmp.dir);
        if (given) |g| try std.testing.expectEqual(g, got);
        try std.testing.expectEqual(2, s.count(.statfs));
    }
}

test "a cancel while the mount table is read comes back as error.Canceled" {
    // Linux names a volume from /proc/self/mountinfo, read through the `Io`.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const testing = @import("airlock.testing");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try testing.Seam.create(std.testing.allocator, io, .{});
    defer s.destroy();
    try s.fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 1 } }, .fault = .{ .fail = error.Canceled } }});
    try std.testing.expectError(error.Canceled, of(s.io(), tmp.dir));
}

test "a volume query is a raw call a seam decides" {
    const io = std.testing.io;
    const testing = @import("airlock.testing");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try testing.Seam.create(std.testing.allocator, io, .{
        .plan = &.{testing.fail(.statfs, 1, if (builtin.target.os.tag == .windows) .ACCESS_DENIED else .ACCES)},
    });
    defer s.destroy();
    try std.testing.expectError(error.AccessDenied, of(s.io(), tmp.dir));
    _ = try of(s.io(), tmp.dir);
}
