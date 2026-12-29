//! A path from untrusted input walked beneath a root directory: refused by its
//! text, then taken one directory at a time, each opened from the one before
//! without following a link. A link met on the way is refused, or, where the
//! caller's tree has links of its own, its target is walked in its place by the
//! same rules, so that nothing the tree holds leads out of it.
//!
//! On Linux `openat2` opens the directory a name is in with one call, held
//! beneath the root by the kernel. Where it does not, for whatever reason, the
//! walk says what is there.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const aegis = @import("aegis");
const assert = aegis.assert;
const sys = @import("sys.zig");
const paths = @import("paths.zig");
const held = @import("held.zig");
const names = @import("names.zig");
const platform = @import("platform.zig");
const level_mod = @import("level.zig");
const diagnostics_mod = @import("diagnostics.zig");
const Parent = held.Parent;
const Reached = level_mod.Reached;
const Level = level_mod.Level;
const SyncOptions = level_mod.SyncOptions;
const Diagnostics = diagnostics_mod.Diagnostics;

const is_linux = builtin.target.os.tag == .linux;

/// Why and where a path was refused: the component, a slice of the path. For a
/// link that leads out, the component whose link, or whose link's link, does.
pub const Refusal = struct { why: paths.Escape, component: []const u8 };

/// What `resolve` does with a symbolic link where a directory is named.
pub const Links = enum {
    /// Refused, wherever it leads: an extractor's, whose tree may have been
    /// given one by an earlier member.
    refuse,
    /// Followed while it stays beneath the root, through at most forty links.
    /// Its target is read as names from the link's own directory: a `..` that
    /// stays beneath the root is followed, and one past it, an absolute target
    /// (one that names a place inside too) and on Windows a drive, a stream, a
    /// device or a junction are `error.Escapes`.
    inside,
};

/// What `resolve` does with a missing directory and with a link, and where it
/// says why it failed.
pub const ResolveOptions = struct {
    /// Create the directories the path names that are missing, each synced
    /// into its parent as `makePath` syncs (an extractor's); null: a missing
    /// one is `error.FileNotFound`, as one that only a link names always is.
    create: ?SyncOptions = null,
    /// Whether a link in a directory's place is refused, or followed inside.
    links: Links = .refuse,
    /// Filled in when the call returns `error.Escapes`.
    refusal: ?*Refusal = null,
    /// Filled in when the call returns `error.PublishedNotDurable`.
    diagnostics: ?*Diagnostics = null,
};

/// What `resolve` can fail with. Only `Escapes` says the path is not to be
/// trusted; the rest is the filesystem's.
pub const ResolveError = sys.OpenDirError || sys.MakeDirError || platform.DirSyncError || error{
    /// The path leaves the root: by its text (absolute, `..`, and on
    /// Windows a drive, a stream, a device or a stripped end) or through a
    /// symbolic link (on Windows a junction too) in a directory component.
    /// `ResolveOptions.refusal` says which and where.
    Escapes,
    /// A directory was created; the sync of the directory that received it
    /// failed or was canceled.
    PublishedNotDurable,
};

/// A path resolved beneath a root: the directory its last component is
/// named in, held, and that name.
pub const Resolved = struct {
    /// Private: the directory, the root itself lent or one opened.
    parent: Parent,
    /// The last component: what the caller creates, opens, renames or
    /// removes in `dir()`. It may itself be a link: airlock's own calls on
    /// it replace the name in one step and never write through it, unless
    /// `CreateOptions.links` says to; a caller opening it says not to follow
    /// one. `Root` opens what a link inside leads to.
    name: []const u8,

    /// The directory `name` is in.
    pub fn dir(r: *Resolved) Io.Dir {
        return r.parent.dir();
    }

    /// Closes the directory, when it is not the root.
    pub fn close(r: *Resolved, io: Io) void {
        r.parent.close(io);
    }
};

/// Resolves `path`, from untrusted input (an archive's member, a patch's
/// file), beneath `root`: refused (`error.Escapes`) unless every component
/// stays below it, by its text (`paths.escapes`) and on disk, each directory
/// opened from the one before without following a link, so a link planted
/// in the tree (an archive's earlier member) is never entered, and nothing
/// can be swapped in between the check and the use. With
/// `options.links` as `inside`, a link is walked by the same rules instead.
/// With `options.create`, the missing directories are created on the way.
pub fn resolve(io: Io, root: Io.Dir, path: aegis.input.Untrusted([]const u8), options: ResolveOptions) ResolveError!Resolved {
    var walk: Walk = .init(root, options);
    errdefer walk.close(io);
    const name = try walk.run(io, path.readForParse(), .name);
    return .{ .parent = walk.parent.move(), .name = name };
}

/// How many links a walk goes through, as Linux follows a path.
const max_links = 40;
/// How many directories a walk opens once it has met a link: targets can send it
/// to and fro far more often than they are long.
const max_opened = 4096;
/// The most bytes the links' targets still to walk take together, and the most
/// of the names walked that a `..` in a target can go back over.
const max_text = 4096;

/// One path on its way beneath a root. It holds the text of the links it goes
/// through, and `run`'s answer may be a slice of it, so it stays where it is
/// until its caller is done.
pub const Walk = struct {
    root: aegis.own.Unowned(Io.Dir),
    options: ResolveOptions,
    /// The directory reached.
    parent: Parent,
    /// `parent` is not the directory `walked` names: a `..` took a name off.
    behind: bool = false,
    /// What `options.create` made, and what its syncs reached.
    made: names.Made = .{ .reached = .none, .created = 0 },
    /// The component of the caller's path the walk is at, or in a link of.
    component: []const u8 = "",
    links: u32 = 0,
    opened: u32 = 0,
    /// The names of the directories from the root to the one reached, none of
    /// them a link, each after a `/`.
    walked: [max_text]u8 = undefined,
    walked_len: usize = 0,
    /// They did not all fit.
    walked_is_short: bool = false,
    /// What is left of the targets of the links met, at the end of the buffer:
    /// the name the walk is at is `[rest_at..rest_next]`.
    rest: [max_text]u8 = undefined,
    rest_at: usize = max_text,
    rest_next: usize = max_text,

    /// What `run` does with the path's last component.
    pub const Last = enum {
        /// It is the answer, a link or not.
        name,
        /// Where it is a link, what that leads to is the answer: a name in
        /// `dir()`, there or not, or none where the link leads to a directory
        /// the walk was in.
        followed,
        /// It is a directory, entered like the others; the answer is no name.
        directory,
    };

    pub fn init(root: Io.Dir, options: ResolveOptions) Walk {
        return .{ .root = .of(root), .options = options, .parent = .{ .lent = .of(root) } };
    }

    /// The directory reached.
    pub fn dir(w: *Walk) Io.Dir {
        return w.parent.dir();
    }

    pub fn close(w: *Walk, io: Io) void {
        w.parent.close(io);
    }

    /// Walks `text`, and gives the name that is left in `dir()`; empty where
    /// `dir()` itself is what the path names. Once for a walk.
    pub fn run(w: *Walk, io: Io, text: []const u8, last: Last) ResolveError![]const u8 {
        if (paths.escapes(text)) |e| return refuse(w.options.refusal, e.why, text[e.start..e.end]);
        if (is_linux and w.options.links == .inside and w.options.create == null) {
            if (try w.runDirect(io, text, last)) |name| return name;
        }
        var own: paths.Components = .{ .path = text, .at = 0, .end = paths.trimmedEnd(text) };
        while (true) {
            const of_link = w.nextOfTarget();
            const name = of_link orelse own.next() orelse break;
            if (of_link == null) {
                w.component = name;
            } else if (std.mem.eql(u8, name, "..")) {
                try w.back();
                continue;
            }
            if (last != .directory and w.isLast(own)) {
                try w.catchUp(io);
                if (last == .followed and try w.follow(io, name)) continue;
                return name;
            }
            try w.enter(io, name, of_link == null);
        }
        try w.catchUp(io);
        return "";
    }

    /// `openat2`'s answer to the whole walk, or nothing: then no link was
    /// followed and the walk starts at the root.
    fn runDirect(w: *Walk, io: Io, text: []const u8, last: Last) ResolveError!?[]const u8 {
        var own: paths.Components = .{ .path = text, .at = 0, .end = paths.trimmedEnd(text) };
        var name: []const u8 = "";
        var before: usize = 0;
        while (own.next()) |component| {
            name = component;
            before = own.at - component.len;
        }
        const dirs = if (last == .directory) text else text[0..before];
        if (dirs.len != 0) {
            const handle = try sys.openBeneath(io, w.root.get().handle, dirs) orelse return null;
            w.parent = .{ .owned = .init(.{ .handle = handle }) };
        }
        switch (last) {
            .directory => return "",
            .name => return name,
            .followed => {},
        }
        w.component = name;
        if (!try w.follow(io, name)) return name;
        // The names walked are not known here, and a target may go back.
        w.close(io);
        w.parent = .{ .lent = w.root };
        w.links = 0;
        w.rest_at = w.rest.len;
        w.rest_next = w.rest.len;
        return null;
    }

    /// The next name of the links' targets.
    fn nextOfTarget(w: *Walk) ?[]const u8 {
        var each: paths.Components = .{ .path = &w.rest, .at = w.rest_next, .end = w.rest.len };
        const name = each.next();
        w.rest_next = each.at;
        w.rest_at = each.at - if (name) |n| n.len else 0;
        return name;
    }

    /// Whether nothing comes after the name the walk is at. `own` is a copy.
    fn isLast(w: *const Walk, own: paths.Components) bool {
        var targets: paths.Components = .{ .path = &w.rest, .at = w.rest_next, .end = w.rest.len };
        var after = own;
        return targets.next() == null and after.next() == null;
    }

    /// Enters the directory `name`, or puts the target of the link it is in its
    /// place. Only a component of the caller's own is created.
    fn enter(w: *Walk, io: Io, name: []const u8, is_own: bool) ResolveError!void {
        try w.catchUp(io);
        var was_made = false;
        while (true) {
            try w.countOpened();
            const child = sys.openDirNoFollow(io, w.dir().handle, name) catch |err| switch (err) {
                error.IsLink, error.SymLinkLoop => {
                    if (w.options.links == .refuse) return refuse(w.options.refusal, .link, w.component);
                    if (try w.follow(io, name)) return;
                    // It was one a moment ago.
                    try w.countLink();
                    continue;
                },
                error.FileNotFound => {
                    if (!is_own or was_made) return error.FileNotFound;
                    try w.make(io, name, w.options.create orelse return error.FileNotFound);
                    was_made = true;
                    continue;
                },
                else => |e| return e,
            };
            w.parent.close(io);
            w.parent = .{ .owned = .init(.{ .handle = child }) };
            return w.push(name);
        }
    }

    fn make(w: *Walk, io: Io, name: []const u8, sync: SyncOptions) ResolveError!void {
        if (sys.makeDir(io, w.dir().handle, name, .shared)) {
            w.made.created += 1;
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        }
        if (@backingInt(sync.level) < @backingInt(Level.data)) return;
        // Whoever created it, its entry is synced before anything goes under
        // it, as `makePath` does.
        const reached = names.syncOne(io, sync.blocking, w.dir(), platform.default_busy_deadline) catch |err| {
            if (w.made.created == 0) return err;
            return names.notDurable(w.options.diagnostics, err);
        };
        // Nothing synced yet is `none`, which no sync reaches.
        w.made.reached = if (w.made.reached == .none) reached else Reached.min(w.made.reached, reached);
    }

    /// Reads the link `name` and puts its target in its place; false where
    /// `name` is no link, or not there.
    fn follow(w: *Walk, io: Io, name: []const u8) ResolveError!bool {
        if (w.rest_at == 0) return error.NameTooLong;
        // Before the name in the buffer, where `name` may be.
        const target = sys.readLink(io, w.dir().handle, name, w.rest[0..w.rest_at]) catch |err| switch (err) {
            error.NotLink, error.FileNotFound, error.UnsupportedReparsePointType => return false,
            error.FileSystem => return error.InputOutput,
            // Another program has it for now.
            error.AntivirusInterference, error.FileBusy => return error.AccessDenied,
            else => |e| return e,
        };
        try w.countLink();
        if (paths.targetEscapes(target)) return refuse(w.options.refusal, .link, w.component);
        // What follows it in the buffer starts with a separator, or is nothing.
        const start = w.rest_next - target.len;
        @memmove(w.rest[start..w.rest_next], target);
        w.rest_at = start;
        w.rest_next = start;
        return true;
    }

    fn countLink(w: *Walk) error{SymLinkLoop}!void {
        w.links += 1;
        if (w.links > max_links) return error.SymLinkLoop;
    }

    fn countOpened(w: *Walk) error{SymLinkLoop}!void {
        // The caller's own path is as long as the caller lets it be.
        if (w.links == 0) return;
        w.opened += 1;
        if (w.opened > max_opened) return error.SymLinkLoop;
    }

    fn push(w: *Walk, name: []const u8) void {
        const end = w.walked_len + 1 + name.len;
        if (w.walked_is_short or end > w.walked.len) {
            w.walked_is_short = true;
            return;
        }
        w.walked[w.walked_len] = '/';
        @memcpy(w.walked[w.walked_len + 1 .. end], name);
        w.walked_len = end;
    }

    /// A `..` in a target: the directory before, by the names walked, since
    /// the system's own `..` of a directory moved meanwhile is somewhere else.
    fn back(w: *Walk) ResolveError!void {
        if (w.walked_is_short) return error.NameTooLong;
        if (w.walked_len == 0) return refuse(w.options.refusal, .link, w.component);
        w.walked_len = std.mem.findScalarLast(u8, w.walked[0..w.walked_len], '/') orelse assert.never("each name walked is after a separator");
        w.behind = true;
    }

    /// Opens the directory the names walked lead to, from the root, after a
    /// `..`: once for as many as come together.
    fn catchUp(w: *Walk, io: Io) ResolveError!void {
        if (!w.behind) return;
        w.parent.close(io);
        w.parent = .{ .lent = w.root };
        var each: paths.Components = .{ .path = w.walked[0..w.walked_len], .at = 0, .end = w.walked_len };
        while (each.next()) |name| {
            try w.countOpened();
            const child = sys.openDirNoFollow(io, w.dir().handle, name) catch |err| switch (err) {
                // A link took a directory's place since.
                error.IsLink, error.SymLinkLoop => return refuse(w.options.refusal, .link, w.component),
                else => |e| return e,
            };
            w.parent.close(io);
            w.parent = .{ .owned = .init(.{ .handle = child }) };
        }
        w.behind = false;
    }
};

fn refuse(refusal: ?*Refusal, why: paths.Escape, component: []const u8) error{Escapes} {
    if (refusal) |r| r.* = .{ .why = why, .component = component };
    return error.Escapes;
}
