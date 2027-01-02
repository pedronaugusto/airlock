# airlock

airlock makes files durable in Zig. It syncs a file, a directory or a range
written through a file's mapping at a level you choose and tells you what was
reached, publishes a file atomically (replace,
create or keep) and a symbolic link too, creates directories durably, puts many
files under the fewest barriers, removes the temps a crash left behind,
makes temporary folders and files, tells files apart by identity rather than by path, stats a path whole and says
what volume a directory is on.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/airlock#v0.11.0"` and add
the `airlock` module to your module's imports. It depends on `std` and on
[aegis](https://github.com/pedronaugusto/aegis), for its typed ids, its owners
of what airlock opens and its always-on contracts; the dependency brings it, and
nothing is wired by hand.

## Stability

airlock is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.6 to 0.7), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

<!-- BEGIN GENERATED zig build docs -- quickstart -->
```zig
const std = @import("std");
const airlock = @import("airlock");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const dir = std.Io.Dir.cwd();

    // Readers see the old file or the new one, never a part of it, and
    // once this returns the new one survives a power cut.
    const config = try airlock.writeFile(io, dir, "config.json", "{\"v\":2}\n", .{});
    std.debug.assert(config.reached.atLeast(.data));

    // The same for contents written as they come: nothing is under the
    // name until `commit`.
    var report = try airlock.create(io, dir, "report.txt", .{});
    defer report.discard(io);
    var buffer: [4096]u8 = undefined;
    const out = report.writer(io, &buffer);
    for (1..4) |line| try out.print("line {d}\n", .{line});
    _ = try report.commit(io, .{});
}
```
<!-- END GENERATED -->

[examples/usage.zig](examples/usage.zig) replaces a file durably, creates a
directory durably, streams an object into a temp and publishes it only if the
name is free, and compares two paths by identity.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const airlock = @import("airlock");

const io = init.io;

// Replace a file: readers see the old contents or the new ones, and
// once this returns the new ones survive a power cut.
const config = try airlock.writeFile(io, dir, "config.json", "{\"v\":2}\n", .{});
std.debug.assert(config.reached.atLeast(.data));

// Create the directories an object goes into, each new one's entry
// synced in the directory that received it.
_ = try airlock.makePath(io, dir, "objects/ab", .{});

// Stream into a temp next to the destination, and publish it only if
// the name is free: an object that already exists is kept as it is.
var object = try airlock.create(io, dir, "objects/ab/cdef", .{ .temp = .{ .random = "tmp_obj_" } });
defer object.discard(io);
var buffer: [4096]u8 = undefined;
const w = object.writer(io, &buffer);
try w.writeAll("blob 5\x00hello");

// A batch syncs each file cheaply, flushes each volume once, renames
// in the order the files were added, then syncs each directory once.
var slots: [8]airlock.Batch.Slot = undefined;
var batch: airlock.Batch = .init(&slots);
defer batch.reset(io);
batch.addPending(io, &object, .keep_existing);
const reached = try batch.commit(io, .{ .level = .data });
std.debug.assert(reached.atLeast(.data));

// Identity, not spelling: two paths to one file are one file.
const a = try airlock.FileId.ofPath(io, dir, "objects/ab/cdef", .{});
const b = try airlock.FileId.ofPath(io, cwd, ".zig-cache/airlock-example/objects/ab/cdef", .{});
std.debug.assert(a.eql(b));
```
<!-- END GENERATED -->

What is thrown away goes into a temporary folder or file:

<!-- BEGIN GENERATED zig build docs -- temporary -->
```zig
// A folder only this user may enter, for work that is thrown away:
// `deinit` removes it with all that is in it, and follows no link out.
const system = airlock.TempDir.systemPath(init.environ_map) orelse ".";
const tmp = try Io.Dir.cwd().openDir(io, system, .{});
defer tmp.close(io);
var work = try airlock.tempDir(io, tmp, .{ .prefix = "build-" });
defer work.deinit(io);
try work.dir().writeFile(io, .{ .sub_path = "main.o", .data = "..." });

// A file with no name, gone once it is closed.
const spill = try airlock.unnamedFile(io, tmp);
defer spill.close(io);
```
<!-- END GENERATED -->

## Design

Every call takes a `Level`: `none`, `ordered` (after a power cut, the old file
or the complete new one, never a torn one), `data` (contents, length and any
name changed are durable) or `full` (all metadata too). Every call returns
`Reached`, what actually happened, because filesystems refuse calls: `exFAT`
and SMB on macOS refuse `F_FULLFSYNC`, ReFS and FAT refuse the data-only flush
on Windows. airlock falls back to the strongest call the filesystem accepts
and says so in `Reached`; `reached.atLeast(level)` tells a caller whether the
promise was kept. A publish that must not happen below its level calls
`commitOrRefuse` (or `writeFileOrRefuse`, `Batch.commitOrRefuse`,
`symLinkOrRefuse`), which decides before the rename on macOS and Windows and
returns `error.LevelUnavailable` instead of publishing; only these four can
return that error. A fallback happens only on the codes that mean the
filesystem cannot be asked. Any other error means the bytes did
not get down: it is returned, never retried and never answered with a weaker
call, since the kernel may already have dropped the pages and cleared the
error. Only `EINTR` is retried, after a cancel check, and never for `close`.

The calls per level and platform:

| Level | Linux | macOS | Windows |
|---|---|---|---|
| `ordered`, file | `fdatasync` | `F_BARRIERFSYNC` | `NtFlushBuffersFileEx(DATA_SYNC_ONLY)` |
| `data`, file | `fdatasync` | `F_FULLFSYNC` | `DATA_SYNC_ONLY` |
| `full`, file | `fsync` | `F_FULLFSYNC` | `NtFlushBuffersFile` |
| `data`, directory | `fsync` | `F_FULLFSYNC` | reopened with `FILE_ADD_FILE`, `NtFlushBuffersFile` |
| `data`, mapped range | `msync(MS_SYNC)` | `msync(MS_SYNC)`, `F_FULLFSYNC` | `NtFlushVirtualMemory` (`FlushViewOfFile`), `DATA_SYNC_ONLY` |

`syncMapped(io, map, bytes, options)` takes std's `Io.File.MemoryMap` and a
range of its memory: the range's pages are written back to the file, then the
file is synced at the level as `syncFile` syncs it. On Linux `msync(MS_SYNC)` is
itself the data sync of the range; std's own `MemoryMap.write` syncs nothing of
a real mapping.

[src/platform.zig](src/platform.zig) holds the full table, the fallback
chains and what each one reports. `Reached.expected(level)` gives what this
platform reaches when no filesystem refuses, so a caller can pin its own
documentation to it.

`create` opens a temp next to the destination, never in a system temp
directory: a random name (a prefix and 128 random bits in lowercase base32) or
an exact one, such as a git `.lock` file. A nested destination has its
directory opened once and held, so the create, the rename and the directory
sync all work relative to one handle. By default the temp is created with the
permissions of the file it replaces, so replacing a `0600` file never leaves it
readable by others, not while it is written either. `CreateOptions.owner` keeps
its owner and group too: `keep` or the create fails, `keep_if_allowed` as much
of them as the process may give, with permissions that then give nobody more
than they did. A destination that is a symbolic link is replaced itself;
`CreateOptions.links` with `follow` replaces what it leads to, beside that file,
and the link stays. A write through `writer` that fails
poisons the pending, since what reached the file is unknown. `commit` syncs the
temp through the handle that wrote it, publishes it, and syncs the directory
that received the name. A replace costs two flushes on
Linux and Windows, and one barrier and one flush on macOS, where the
directory's `F_FULLFSYNC` persists everything handed to the device before it.
A failed sync poisons the pending and removes the temp at once; its contents
are unknown. A rename that fails and leaves the temp intact can be retried
without a second sync, and the temp keeps what that first sync reached. A directory sync
that fails after the rename is `error.PublishedNotDurable`, with the cause
kept; `rename`, `renamePreserve` and `remove` say the same for a failure after
the name changed, with the cause in `Diagnostics`. They open the directories
they sync before that, so one that cannot be opened fails the call with nothing
changed. On Windows the rename is made through the
temp's own handle with POSIX semantics, retried with jittered backoff while a
scanner holds the target, and a delete removes the name even while another
process has the file open.

`rename` replaces what is at the new name; `renamePreserve` renames only where
nothing is. A file, a directory, a link to nothing or the file itself there is
left as it is, and the call is `error.PathAlreadyExists` on every host. The
check and the rename are one step of the system's; on a file system without it
the file is linked at the new name, which never replaces, and its old name
removed, so a crash between the two leaves it under both. Where there are no
hard links either, or the source is a directory, that is
`error.OperationUnsupported` with nothing changed. `renamePreserveUnsynced` is
the same rename with no sync after it, as `renameUnsynced` is `rename`'s.

A `Pending` is used in order, and a call out of turn stops the program in every
build rather than reach a closed descriptor: `file` and `writer` only while the
pending is `open`, `commit` only until it has ended, and `Batch.addPending`
only a pending that is `open` or `synced`. After a sync the temp is closed on
POSIX, and a descriptor number that is no longer ours may already belong to
another file.

A `Lock` holds its file and that file's directory open while it is written. A
program that takes hundreds before it commits the first closes each once it is
written: `Lock.close` syncs the file at the level given and lets both
descriptors go, and `<path>.lock` alone holds the lock until `commit` or
`release`. Those look at the name first. When the file there is not the one the
lock made, by its number and, where the system keeps one, its creation time, it
is left as it is: the commit is `error.LockLost` with nothing published, and
the release removes nothing. A lock committed without a close makes no such
call. `close` at `ordered` is enough for a commit at `data`.

`makePath` creates the missing directories of a path and syncs the directory
each new one went into, so a file published into the deepest one is not lost
with a parent nobody synced; when a directory vanishes under it (a concurrent
prune), it starts again. A directory that is there already is taken for durable;
one a process created and died before syncing is not, and `sync_existing` syncs
the names that were there too. `symLink` points a name at a target in one rename: a
temp link next to it, made durable before it replaces the name. `pruneTemps`
removes the random temps a crash or a kill left, by prefix and age, and nothing
else: only names a random temp can have, left untouched long enough that no
other process is still making them. The age counts from the later of the
modification and the change time, so a temp given an old file's times stays.

`openOrCreate` opens a file for writing, or makes it, for one that several
processes share: a log they append to, a lock file. Nothing in it is truncated,
an advisory lock can be taken with the open, and one of two processes that make
it at once is not told, as macOS may tell it, that it is not there.

`tempDir` makes a folder and `tempFile` a file for what is thrown away, in the
directory given (`TempDir.systemPath` is the system's own). Each is its user's
alone from the call that makes it, mode 0700 and 0600, on Windows an access list
of its own, and its name has 128 bits from the system's secure source. `remove`
takes a folder with all that is in it, whatever its depth, with two directories
open and no memory; a link in it is removed, never followed. `unnamedFile` is a
file whose name is gone before the call returns. None of them is synced, and a
folder may be left by a crash: nothing says whether one is still in use, so
none is pruned.

`resolve` takes a path from untrusted input, an archive's member or a patch's
file, and resolves it beneath a root directory: no absolute path, no `..`, and
on Windows no drive, stream or device name; then each directory is opened from
the one before without following a link, so a link planted in the tree (an
earlier member of the same archive) is never entered, wherever it points, and
nothing can be swapped in between the check and the use. It hands back the
directory the last component is named in and that name, for the caller to
create, open or rename there; with `create`, the missing directories are made
and synced on the way, as `makePath` makes them. A program whose tree has links
of its own asks for `links = .inside`: one that stays beneath the root is then
followed, by the same rules, and one that leads out still refused.

`Root` is a folder's whole interface by such paths: open, create, list, stat,
write, rename, link and remove, with links inside it followed where the call opens
what they lead to. On Linux the kernel holds the path beneath the folder
(`openat2`) where it can.

<!-- BEGIN GENERATED zig build docs -- beneath -->
```zig
// A folder whose files are named by somebody else: a request, an archive.
// A path that leads outside, by its text or by a link, is error.Escapes.
const root: airlock.Root = .of(dir);
_ = try root.makePath(io, .init("site/img"), .{});
_ = try root.writeFile(io, .init("site/index.html"), "<h1>hello</h1>", .{});
if (root.openFile(io, .init("site/../../secret"), .{})) |file| file.close(io) else |err| {
    std.debug.assert(err == error.Escapes);
}
```
<!-- END GENERATED -->

`escapes` answers the first half alone, from a path's text, by the host's
rules, and says which component leaves and why. `windowsEscapes` answers it by
the Windows rules on every host, for a reader of archives whose names may be
unpacked on another system: `\` separates too, and a `:` (a drive or a stream),
a component ending in `.` or a space, and a device name are refused. The device
names are `CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, and `COM` or `LPT`
with a digit or a superscript one, two or three, in any case, with any
extension and spaces before it.

`copyFile` copies a file durably: into a temp next to the destination, as a
copy-on-write clone where the filesystem makes one (Linux `FICLONE`, Darwin
`fclonefileat`, Windows block cloning on ReFS and a Dev Drive), else through std's file writer, which on Linux copies in the
kernel where it can; then committed, so nothing is under the name until the whole
copy is. `Copied.by` says which it was, and `clone = .always` refuses a filesystem
that cannot clone with nothing published. A copy given narrower permissions than
its source is not cloned on macOS, where the clone would have the source's for a
moment. Copies made durable together are each
a `create` and a `Pending.copyFrom`, added to one `Batch`; `copyFrom`'s `limit`
copies a file's first bytes while a writer may still be appending to it.

`Batch` takes files, pending publishes, directories and fences. It syncs each
file through its writing handle (Linux data syncs and macOS writeouts run
concurrently, bounded by `parallel`; Windows writes each one out), puts one
barrier per volume before the renames, renames in the
order the entries were added, syncs each distinct directory once, then flushes
each volume once. At `ordered` it stops at the renames, and the barrier covers
the volumes of its other files too. A hundred files on macOS cost one barrier and one flush
instead of a hundred flush calls. That does not promise a hundredfold speedup:
APFS can coalesce write-all-then-sync workloads. `parallel = 1` runs sequentially;
when the `Io` cannot provide concurrency, the writeouts run inline. A `fence`
makes the renames after it reach the
disk after those before it; a fence the filesystem cannot keep, because it
refuses a directory's sync, leaves the batch `.written` at best. A publish that
finds its name taken under `keep_existing` syncs the existing file and its
directory inside the batch, so a batch that reports `.data` holds no file
nobody synced; on Windows a read-only file (a loose object) has its attribute
cleared for the open and put back. A pending a failed rename left synced joins
a batch without a second sync. The slots are the caller's storage. Each pending
holds its temp until its sync, the batch opens each distinct parent when it
first renames into it, and `addPath` files are opened `parallel` at a time and
closed after their sync, so a batch holds at most one descriptor per slot plus
`parallel`, and a batch of 3,000 paths about `parallel`. After a failed commit
`failure` names the slot by its `Batch.SlotIndex`, the place it was added at
however the commit sorted the directories, and its error; `slot.get(entries)`
turns it into the caller's own entry, or `error.OutOfBounds`.

`FileId` is a volume and a 128-bit file number, from the handle or from a path
without opening it. On Windows, two volumes cloned from one image keep both
the serial and the file ids, so a batch tells volumes apart by the NT device
name as well.

`stat` is one platform stat of a path with what `std.Io.File.Stat` leaves
out: the device, owner and group, the mode's bits and a creation time, and on
Windows the attributes and a reparse point's tag. A path that is not there is
`FileNotFound` and one through a file `NotDir`, apart (std's macOS stat
reads both as `FileNotFound`). `Volume.of` says whether a directory's volume
is another machine's and names its file system, for a program about to put
something there that not every volume holds, such as a Unix socket.
`Volume.space` gives its size in bytes, and two amounts of free space: `free` is
what no file uses, `available` what the user who asks may take of it, without
root's reserve and, on Windows, within their quota. `reserve` takes room for a
file's first bytes before they are written, its length unchanged, so a disk too full
for it is met at once; a file system that has no such call is
`error.ReserveUnsupported`, and nothing is written in its place.

`scan(dir, buffer)` reads a directory's entries, each with the stat `stat`
gives it, into a buffer the caller owns. On Darwin it reads them in batches
(`getattrlistbulk`, a call per several hundred entries); a volume without
that call, and every other platform, is a directory read and a stat per
entry. A directory's size is zero on either arm.

Every raw call goes through one file, `src/sys.zig`, behind a test seam: when
the `Io` a call is given carries a test's hook, the hook decides the call
first, and a hook over a simulated file system has the call made there
instead of on the system. Production pays one function-pointer compare per
call. The seam is a
module of its own that only airlock and `airlock.testing` import, so neither
exports it. Nothing allocates.

An evented application supplies an optional `Blocking` executor. Set
`SyncOptions.blocking` for file and directory syncs (including the nested
`sync` options of name operations), `Pending.CommitOptions.blocking` for a
publish, or `Batch.Options.blocking` for a batch. `writeFile` takes it under
`commit.blocking`. A null hook runs inline and creates no executor, queue,
thread or allocation; constant default options compile directly to the raw
call. No hook is stored in a pending or batch.

`Blocking` is one function, `run(self, io, job)`, and every option takes a
pointer to it. A runner with state of its own embeds its `Blocking` as a field
and finds itself from `self` with `@fieldParentPtr`. `run` has `job.execute()`
called on its sync executor and waits for it to return. It may return
`Canceled` only if the job never started. Once started, it must finish and
return success even if cancellation arrives, so a completed sync's error is
preserved. The job is borrowed stack storage and cannot be retained.
Concurrent batches may call `run` concurrently. Cancellation checks, fault
interception, retries and fallback decisions stay on the calling task; only the
raw sync runs elsewhere, and errno is read on that thread. Renames, opens,
closes and identity calls stay on their existing path. Linux's optional early
writeback initiates I/O without waiting and stays inline.

The runtime owns the adapter, which must stay where it is while a call holds its
pointer. On a reactor runtime its `run` has the job executed by
`reactor.syncLane`, on the runtime's `sync` lane; airlock imports only std and
aegis and has no dependency on reactor. For another executor, implement this
small callback contract; every selected raw sync, including directory flushes,
batch writeouts, barriers, fallbacks and fences, goes through it.

## Scope

- One lock protocol, git's: `lock` takes `<path>.lock` exclusively, waits
  with git's backoff, names its holder as `core.lockfilePid` does, and is
  committed as the new file or released, open or closed. A lock airlock did not
  take is reported (`lockHolder`), never broken: pids are reused, and a lock on a
  network filesystem may be another host's. No leases broken on a timer,
  and advisory locks are `std.Io.File.Lock`'s.
- No write-ahead log, group commit or record framing: airlock syncs, it does
  not decide when.
- No `O_TMPFILE`. A copy-on-write clone is made only as
  the fast path of a durable copy (`copyFile`, `copyFrom`), never on its own: a clone
  that is never synced and published is not durable. A replace keeps
  the permissions it replaces and, where asked, the owner and group, not extended
  attributes, ACLs or a Windows owner.
- A replace or a link swap replaces the name, a symbolic link included, unless
  `links` says to follow it; a lock is of the name it is given.
- No identity that survives a remount.
- Scheduling is the application's choice: raw syncs run inline unless an
  executor is supplied through the durability options.

## Platforms

Linux, macOS and Windows are tested in CI. The BSDs use plain `fsync` for every
level, and their rows are not verified: CI runs a part of the suite on
FreeBSD, nightly, and builds no other BSD. On Windows `symLink` needs the right
to create symbolic links (`error.PermissionDenied` without it), and makes a
directory link where its target is a directory (`SymLinkOptions.target_kind`).
On Windows `syncPath`, `makePath`, `stat`, `remove`, `rename`, `renamePreserve`,
`symLink`, `hardLink`, `writeFile`, `tempDir`, `lock` with its release and a
`Batch` of paths with its commit each take less than 300 KiB of stack, by the
frames of x86_64 builds in Debug, ReleaseSafe and ReleaseFast: the longest path
there is 64 KiB. The other calls are not measured. A name of a rarer form (a network or
device path, `\\a`, `C:a`, more `..` than names before them, an absolute path past
16,000 characters) is converted by std, which takes 1.5 MiB in a Debug build and
600 KiB in a release one. A call that asks the `Io` it is given to open or stat
(`Root`, the source of a copy by path) takes what that `Io` takes, and std's
printing of a stack trace over 1 MiB.
On macOS, what APFS does with `F_BARRIERFSYNC` on a third-party drive without
barrier support is not documented; `barrier = false` makes every replace two
full flushes. macOS and Windows have no block-level crash replay, so their
tables rest on the man pages and Microsoft's documentation, and on the crash
model below.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library; nothing is
  linked into the module.
- [aegis](https://github.com/pedronaugusto/aegis) supplies the distinct volume
  and device ids, the typed batch slot index, the owners of the files and
  directories airlock opens, the bounded names, the units of time, the marked
  input `resolve` takes and the always-on contracts.
- [bay](https://github.com/pedronaugusto/bay) runs airlock's development.
  [preflight](https://github.com/pedronaugusto/preflight) (the source checks,
  the tests and CI) is a dev dependency, which a project that depends on airlock
  never sees.
- [shakedown](https://github.com/pedronaugusto/shakedown) is the `FaultIo`,
  clock and `everyFault` the tests and `airlock.testing` run on. It is a dev
  dependency, which the benchmarks measure through too; a project's build that
  asks for `airlock.testing` gives it its own.

## Testing

`bay test` runs the unit suite and the example. Every raw call is a step
of a [shakedown](https://github.com/pedronaugusto/shakedown) `FaultIo`, so the
tests assert the exact calls each level makes on each platform, which fixes
the barrier counts above. They fault each call with the classes of error it can
meet: a refusal, `EIO`, `ENOSPC`, `EACCES`, `EINTR`, a cancel and, on Windows, a
sharing violation and a pending delete. shakedown's `everyFault` runs every one
of those at every step of a sync, a replace in each publish mode, one that keeps
the owner, one of a link's target and one beneath a root, a rename, one that
preserves, a remove, a link swap, a `makePath`, a copy, a lock's commit, a closed
lock's commit and release, a temporary folder and file and a batch with a fence,
and checks that the destination is old or new and never torn, that no temp is
left, that a failed sync is never followed by another sync of that file, that
what was reported is no more than a crash model proves, and that no crash state
shows a rename after a fence without those before it. The model replays a run's calls against each
platform's documented persistence rules and enumerates every state a crash
could leave; on macOS it runs with the barrier honoured and dropped, and shows
the window `barrier = false` closes. The same operations then run inside a
shakedown `Sim`, their calls routed onto its simulated disk, through
`everyCrash`: a power loss at every step of each, and every state the disk
could come back in, each checked old or new and never torn, new in every state
once the operation returned at `data`, and the fence held. A batch's descriptors are counted at every
raw call, so the budget above is measured at its peak, and the Windows retry
deadlines run on shakedown's clock. `bay bench` times the benchmarks in
ReleaseFast by hand: each level's sync cost, replaces and batches per level
and size, the raw calls and barriers of each operation counted through the
seam, and relic's durability code beside airlock on the same work. Run from
`zig-out/bench`, `airlock-bench --dir <path>` puts the files on the disk to
measure. `--smoke` exits after argument parsing: CI compiles all benchmark rows and
records no timings. Timings are taken on a quiet machine, never on hosted
runners. [docs/design.md](docs/design.md) describes the rows and the
measurement method.

### Testing code that calls airlock

airlock's syncs and renames are raw calls that go past the `Io` they are
given, so an `Io` double of your own never sees them. `airlock.testing` is the
`Io` that does: a `Seam` over shakedown's `FaultIo`, where each of airlock's
calls is a traced step, counted by `count` and `syncs`, failed by a `Plan` of
airlock calls (`fail`, `always`), and reached by shakedown's `everyFault`. Over a
simulation (`Sim.io`) the seam makes them on its disk; without a seam airlock
cannot know the `Io` is simulated, and calls the real system.
Your build gets it from airlock's build.zig, on your shakedown. Under bay your tests
link one shakedown and one aegis; without bay, pin the aegis release shakedown pins
(shakedown's README says how):

```zig
const airlock_build = @import("airlock"); // airlock's build.zig, at the top of yours

const airlock = b.dependency("airlock", .{ .target = target, .optimize = optimize });
const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
tests.root_module.addImport("airlock.testing", airlock_build.testing(airlock, shakedown.module("shakedown")));
tests.root_module.addImport("shakedown", shakedown.module("shakedown"));
```

<!-- BEGIN GENERATED zig build docs -- seam -->
```zig
const seam = @import("airlock.testing");

const hooked = try seam.Seam.create(gpa, io, .{ .plan = &.{seam.fail(seam.data_sync, 2, seam.io_error)} });
defer hooked.destroy();
try log.write(hooked.io(), record); // the first sync succeeds
try std.testing.expectError(error.InputOutput, log.write(hooked.io(), record)); // the second fails
try std.testing.expectEqual(2, hooked.syncs());
```
<!-- END GENERATED -->

Over a shakedown `Sim`, a seam routes airlock's calls into the simulation:
through its `Io`, and each sync onto its disk at the strength the platform's
call has, so a crash keeps what that call would keep:

<!-- BEGIN GENERATED zig build docs -- seam-sim -->
```zig
const hooked = try seam.Seam.create(gpa, sim.io(), .{});
defer hooked.destroy();
```
<!-- END GENERATED -->

A test that must race something against one step of a publish stands the task
still there with `Options.gate`: the first call of a kind at a name that ends with
a suffix sets one `Io.Event` and waits for another, so the test can run a garbage
collector, or a second process, while a lock is about to be taken, and let it go.

[CI](.github/workflows/ci.yml) runs the source checks and the Debug suite on
Linux, macOS and Windows for a pull request and for a change before it lands on
main. A release also runs the suite in ReleaseSafe on all three and in
ReleaseFast on Linux, and cross-compiles for `x86_64-linux-gnu`,
`aarch64-linux-gnu`, `x86_64-linux-musl`, `x86_64-windows-gnu`,
`aarch64-windows-gnu`, `x86_64-macos` and `aarch64-macos`. A nightly run adds Linux
and Windows on ARM, musl, RISC-V, FreeBSD, ThreadSanitizer and fuzzing.
`bay check` compiles the tests and the example on your machine.

## Licence

MIT. See [LICENSE](LICENSE).
