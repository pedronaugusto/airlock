//! Durable files: sync a file or a directory at a chosen level and learn
//! what was reached, publish a file or a symbolic link atomically, create
//! directories durably, put many files under one barrier, remove the temps
//! a crash left, tell files apart by identity, stat a path whole, read a
//! directory with its stats, and ask what volume a directory is on.
//!
//! Every call that may block takes `io: Io` first and never stores it;
//! nothing allocates; buffers and slot storage belong to the caller.

const level = @import("level.zig");
const platform = @import("platform.zig");
const names = @import("names.zig");
const beneath = @import("beneath.zig");

/// An application-supplied executor for raw blocking syncs.
pub const Blocking = @import("Blocking.zig");

/// What a caller asks a call to make durable.
pub const Level = level.Level;
/// What a call reached, weakest first.
pub const Reached = level.Reached;
/// The level and the Darwin barrier choice of one sync.
pub const SyncOptions = level.SyncOptions;

/// Syncs an open file at a level and reports what was reached.
pub const syncFile = platform.syncFile;
/// Makes a range written through a file's mapping (std's `MemoryMap`)
/// durable at a level, and reports what was reached.
pub const syncMapped = platform.syncMapped;
/// What `syncMapped` can fail with.
pub const MappedSyncError = platform.MappedSyncError;
/// `std.Io.File.SyncError` plus the errors of reopening a directory for
/// its sync.
pub const DirSyncError = platform.DirSyncError;
/// Syncs a directory's entries: the names created, renamed and removed in it.
pub const syncDir = platform.syncDir;
/// `std.Io.File.SyncError` plus the errors of opening the file.
pub const SyncPathError = platform.SyncPathError;
/// Opens a file by path and syncs it; weaker than `syncFile` on the writing handle.
pub const syncPath = platform.syncPath;

/// A file written under a temp name and published by `commit`.
pub const Pending = @import("Pending.zig");
/// The temp name of a `Pending`: random with a prefix, exact, the
/// destination's with a suffix, or none, the file made in place.
pub const Temp = Pending.Temp;
/// The permissions a `Pending` gets: by default the destination's.
pub const Mode = Pending.Mode;
/// Whose a file that replaces another is: the process's, or the replaced one's.
pub const Owner = Pending.Owner;
/// Whether a link at the destination is replaced, or what it leads to.
pub const Links = Pending.Links;
/// How `create` names, opens and sets up the temp.
pub const CreateOptions = Pending.CreateOptions;
/// What `create` can fail with.
pub const CreateError = Pending.CreateError;
/// Creates the temp for a destination, in the destination's directory.
pub const create = Pending.create;
/// `create`, a write of a whole buffer and `commit`, as one call.
pub const writeFile = Pending.writeFile;
/// `writeFile` that refuses a level the filesystem cannot keep.
pub const writeFileOrRefuse = Pending.writeFileOrRefuse;
/// The create and commit options of `writeFile`.
pub const WriteFileOptions = Pending.WriteFileOptions;
/// What `writeFile` can fail with.
pub const WriteFileError = Pending.WriteFileError;
/// What `writeFileOrRefuse` can fail with.
pub const WriteFileOrRefuseError = Pending.WriteFileOrRefuseError;

/// A durable copy: a clone where the filesystem makes one, else a copy,
/// published as `commit` publishes.
pub const copyFile = Pending.copyFile;
pub const CopyOptions = Pending.CopyOptions;
pub const CopyError = Pending.CopyError;
pub const Copied = Pending.Copied;
/// Whether a copy is a clone: where the filesystem makes one, always, or never.
pub const Clone = Pending.Clone;
/// What a copy came to: a clone or a copy of the bytes.
pub const By = Pending.By;
/// How `Pending.copyFrom` fills a pending, for copies made durable together.
pub const CopyFromOptions = Pending.CopyFromOptions;
pub const CopyFromError = Pending.CopyFromError;

/// Where a call puts the error behind `error.PublishedNotDurable`, and why
/// a name airlock made could not be removed.
pub const Diagnostics = names.Diagnostics;
/// What a removal of a name airlock made can fail with: `Diagnostics.left`.
pub const LeftError = names.LeftError;
/// The errors a sync after a name changed can fail with.
pub const SyncAfterError = names.SyncAfterError;
/// The directory syncs and the Windows retry of `rename`, `renamePreserve`
/// and `remove`.
pub const RenameOptions = names.RenameOptions;
/// What `rename` can fail with.
pub const RenameError = names.RenameError;
/// Renames, replacing, and syncs the directories involved.
pub const rename = names.rename;
/// Renames, replacing, with no sync: git's rename.
pub const renameUnsynced = names.renameUnsynced;
/// What `renamePreserve` can fail with.
pub const RenamePreserveError = names.RenamePreserveError;
/// Renames only where nothing is at the new name, and syncs as `rename`
/// does; something there is `error.PathAlreadyExists` on every host.
pub const renamePreserve = names.renamePreserve;
/// What `renamePreserveUnsynced` can fail with.
pub const RenamePreserveUnsyncedError = names.RenamePreserveUnsyncedError;
/// Renames only where nothing is at the new name, with no sync.
pub const renamePreserveUnsynced = names.renamePreserveUnsynced;
/// What `remove` can fail with.
pub const RemoveError = names.RemoveError;
/// Removes a file and syncs its directory.
pub const remove = names.remove;
/// The syncs of `makePath`.
pub const MakePathOptions = names.MakePathOptions;
/// What `makePath` can fail with.
pub const MakePathError = names.MakePathError;
/// What `makePath` created and reached.
pub const Made = names.Made;
/// Creates the missing directories of a path and syncs each new entry.
pub const makePath = names.makePath;
/// A path from untrusted input resolved beneath a root directory: no `..`,
/// no absolute path, no link entered on the way, or none that leads out.
pub const resolve = beneath.resolve;
pub const Resolved = beneath.Resolved;
pub const ResolveOptions = beneath.ResolveOptions;
pub const ResolveError = beneath.ResolveError;
/// Whether `resolve` refuses a link or follows it beneath the root.
pub const ResolveLinks = beneath.Links;
pub const Refusal = beneath.Refusal;
/// A folder whose files are reached by paths from untrusted input, none of
/// which leads outside it.
pub const Root = @import("Root.zig");
/// Why a path escapes its root (`Refusal.why`).
pub const Escape = @import("paths.zig").Escape;
/// Whether a path escapes by its text alone, with no file system asked.
pub const escapes = @import("paths.zig").escapes;
/// `escapes` by the Windows rules on every host, for names that may be
/// unpacked on another system.
pub const windowsEscapes = @import("paths.zig").windowsEscapes;
/// Where a path escapes, and why: what `escapes` and `windowsEscapes` give.
pub const Escaped = @import("paths.zig").Escaped;
/// What `hardLink` can fail with.
pub const HardLinkError = names.HardLinkError;
/// A second name for a file, never replacing one: `linkat`, or Windows's
/// `FileLinkInformation`; a filesystem without hard links by name.
pub const hardLink = names.hardLink;
/// The syncs and the temp prefix of `symLink`.
pub const SymLinkOptions = names.SymLinkOptions;
/// What `symLink` can fail with.
pub const SymLinkError = names.SymLinkError;
/// What `symLinkOrRefuse` can fail with.
pub const SymLinkOrRefuseError = names.SymLinkOrRefuseError;
/// Points a name at a target atomically: a temp link renamed over it.
pub const symLink = names.symLink;
/// `symLink` that refuses a level the filesystem cannot keep.
pub const symLinkOrRefuse = names.symLinkOrRefuse;
/// What `setTimes` can fail with.
pub const SetTimesError = names.SetTimesError;
/// A file's, a directory's or a link's own times, by name, on every platform.
pub const setTimes = names.setTimes;
/// How old a leftover temp must be for `pruneTemps`.
pub const PruneOptions = names.PruneOptions;
/// What `pruneTemps` can fail with.
pub const PruneError = names.PruneError;
/// Removes the random temps a crash left behind, by prefix and age.
pub const pruneTemps = names.pruneTemps;

/// Many files, publishes and directories under the fewest barriers.
pub const Batch = @import("Batch.zig");

/// git's lock-file protocol: `<path>.lock` taken exclusively, with git's
/// backoff and holder file, committed as the new `<path>` or released;
/// `Lock.close` holds one between its writing and its end with no descriptor.
pub const Lock = @import("Lock.zig");
pub const LockOptions = Lock.Options;
pub const LockError = Lock.Error;
/// Takes `<path>.lock` in `dir`.
pub const lock = Lock.take;
/// What a held `<path>.lock` says of its holder; null when it is not held.
pub const lockHolder = Lock.heldBy;

const open_mod = @import("open.zig");
/// Opens a file for writing, or makes it empty: for one several processes
/// share, which any of them may be the first to make.
pub const openOrCreate = open_mod.openOrCreate;
/// How `openOrCreate` opens the file, and what it is made with.
pub const OpenOrCreateOptions = open_mod.Options;
/// What `openOrCreate` can fail with.
pub const OpenOrCreateError = open_mod.Error;

/// A temporary folder, private to its user, and removed with what is in it.
pub const TempDir = @import("TempDir.zig");
/// Makes a temporary folder in a directory.
pub const tempDir = TempDir.create;
/// A temporary file, private to its user, under a name or under none.
pub const TempFile = @import("TempFile.zig");
/// Makes a temporary file in a directory.
pub const tempFile = TempFile.create;
/// A temporary file with no name, gone once it is closed.
pub const unnamedFile = TempFile.unnamed;

/// Which file a handle or path is, by volume and file number.
pub const FileId = @import("FileId.zig");

const stat_mod = @import("stat.zig");
/// What one stat of a path reports, as the platform reports it.
pub const Stat = stat_mod.Stat;
/// Whether `stat` follows a symbolic link.
pub const StatOptions = stat_mod.Options;
/// What `stat` can fail with: `FileNotFound` and `NotDir` apart.
pub const StatError = stat_mod.Error;
/// The whole stat of a path, in one call.
pub const stat = stat_mod.stat;

/// What volume a directory is on: remote or not, and its type's name.
pub const Volume = @import("Volume.zig");

const reserve_mod = @import("reserve.zig");
/// Takes room on the volume for a file before its bytes are written.
pub const reserve = reserve_mod.reserve;
/// What `reserve` can fail with.
pub const ReserveError = reserve_mod.Error;

/// One directory's entries with their stats, into a caller's buffer: Darwin
/// reads them in batches.
pub const Scan = @import("Scan.zig");
/// A scan of a directory from its first entry.
pub const scan = Scan.init;

test {
    _ = level;
    _ = platform;
    _ = names;
    _ = beneath;
    _ = Root;
    _ = Pending;
    _ = Batch;
    _ = Lock;
    _ = open_mod;
    _ = TempDir;
    _ = TempFile;
    _ = FileId;
    _ = stat_mod;
    _ = Volume;
    _ = reserve_mod;
    _ = Scan;
}

const std = @import("std");

/// What glint replaces in a program that imports airlock: std's file syncs and atomic files,
/// which say nothing of what reached the disk, by airlock's levels and commits.
pub const lint_rules = .{
    .version = 2,
    .rules = .{
        .{ .id = .AR001, .name = "durability", .kind = .ban, .reads = .replaces, .default = true, .purpose = "std's sync and atomic file report nothing of what reached the disk, never sync the directory a name went into, and treat a filesystem's refusal as a bug: airlock syncs at a level, says what was reached and publishes in one rename" },
    },
    .replaces = .{
        .{ .rule = .AR001, .decl = std.Io.File.sync, .with = .{ syncFile, syncDir }, .why = "std's sync turns a filesystem's refusal into a panic or Unexpected and says nothing of what it reached; syncFile syncs at a level and returns what was reached" },
        .{ .rule = .AR001, .decl = std.Io.Dir.createFileAtomic, .with = .{ create, writeFile }, .why = "std's atomic file is renamed into place with nothing synced, the file or its directory; airlock's commit syncs the temp through the handle that wrote it, renames, and syncs the directory" },
        .{ .rule = .AR001, .decl = std.Io.File.Atomic, .with = .{ create, writeFile, Pending }, .why = "std's atomic file is linked or renamed into place with nothing synced; airlock's commit syncs the temp, renames, and syncs the directory" },
        .{ .rule = .AR001, .decl = std.Io.Dir.symLinkAtomic, .with = symLink, .why = "airlock's symLink makes the temp link durable before it replaces the name, and syncs the directory" },
        .{ .rule = .AR001, .decl = std.posix.fdatasync, .with = syncFile, .why = "a raw data sync panics on a refusal and reaches no directory; syncFile syncs at a level and returns what was reached" },
        .{ .rule = .AR001, .decl = std.posix.syncfs, .with = .{ syncFile, Batch }, .why = "syncfs flushes every process's writes on the volume and reports errors only on newer kernels; syncFile and a Batch sync exactly what was written" },
        .{ .rule = .AR001, .symbol = "fsync", .with = syncFile, .why = "a raw sync reaches no directory and says nothing of what it reached; syncFile does both" },
        .{ .rule = .AR001, .symbol = "fdatasync", .with = syncFile, .why = "a raw sync reaches no directory and says nothing of what it reached; syncFile does both" },
        .{ .rule = .AR001, .symbol = "syncfs", .with = .{ syncFile, Batch }, .why = "syncfs flushes every process's writes on the volume; syncFile and a Batch sync exactly what was written" },
        .{ .rule = .AR001, .symbol = "NtFlushBuffersFile", .with = syncFile, .why = "a raw flush turns a filesystem's refusal into Unexpected; syncFile falls back and says what it reached" },
        .{ .rule = .AR001, .symbol = "NtFlushBuffersFileEx", .with = syncFile, .why = "a raw flush turns a filesystem's refusal into Unexpected; syncFile falls back and says what it reached" },
    },
};
