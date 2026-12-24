# airlock design

## Batch ownership and durability

Every writing handle gets its own writeout and error check. A full sync of a
different file alone does not replace that check. Reopened paths cannot recover
writeback errors already reported to a previous descriptor; they are a separate
benchmark contract from retained writing handles.

On Darwin, bounded `Io.Group`s overlap per-file writeouts. Each worker owns one
slot; the caller joins the group, registers volumes and folds failures in add
order. No worker mutates the volume table. Paths are folded and closed before
another group opens, bounding handles by `parallel` plus retained volume
representatives. If concurrency is unavailable, the work runs inline.

The durability sequence is per-file writeouts, a pre-publish barrier per volume,
renames and fences in add order, distinct-directory writeouts, and a full flush
per volume. Per-file errors, refusal, cancellation, synced retries, close errors
and volume identity remain part of the contract. Raw sync-call counts describe
calls, not physical cache drains or filesystem transaction boundaries.

## Copies

One copy path. `Pending.copyFrom` fills an open, unwritten temp from an open
source: a clone where the filesystem makes one, else std's file writer, with an
optional limit for a prefix (always a copy: a clone takes the whole file as it
is at that moment). `copyFile` is `create`, `copyFrom` and `commit`; copies made
durable together are pendings in one `Batch`, each synced through the handle
that filled it. A clone keeps the temp's permissions: Linux's `FICLONE` writes
into the temp's own inode, and Darwin's `fclonefileat`, which makes its own file
with the source's mode, is renamed over the temp and given the temp's mode,
read from it. Darwin clones only a random temp, whose prefix names the clone's
own temporary name; an exact or suffixed temp, or one written in place, is copied. So is a
source its group or everyone may read or write where they may not the temp: the
clone would be open to them until it is given the temp's mode.
A clone has its source's modification time, so `pruneTemps` counts a temp's age
from the change time where that is later. `fclonefileat` sets the change time
as it makes the clone (measured on APFS, macOS 27.2: within the call, whatever
the source's), so the clone is young under its temporary name too, and the
rename and the mode set it again.

## aegis types, contracts and the sites kept raw

airlock takes a type from aegis where the type catches a mistake.

- **Volume and device ids** (`sys.VolumeId`, `sys.DeviceId`, aegis `id.Id`).
  A batch tells volumes apart by two 64-bit numbers that mean different
  things: the volume number the OS gives (a device on POSIX, the serial on
  Windows) and, on Windows, a hash of the NT device name that separates cloned
  volumes sharing a serial. They travelled as two `u64` through a volume key
  and a five-parameter lookup, where swapping them compiled and was wrong only
  on Windows, only with cloned volumes. They are now distinct types; a file
  number is 128 bits and already differs by width.
- **Batch slot index** (`Batch.SlotIndex`, aegis `handle.Index`). A commit
  sorts the slots in place to find each distinct directory, so a position in
  the storage and the place a slot was added at stop being the same number.
  `Failure.slot`, a volume's representative slot and every lookup after the
  sort use the add-order index, and a position into the storage cannot be
  passed for one. Adding a slot is the one place an index is made, and a full
  batch is exactly when the index does not name a slot.
- **What airlock opened** (`held.File`, `held.Dir`, aegis `own.File` and
  `own.Dir`). A file or directory airlock opened has one owner, released once
  through the caller's `Io`, where a test's seam sees the close. A directory
  the caller opened is `own.Unowned`, which airlock cannot close.
- **Time** (`units.Duration` and `units.Instant`, nanoseconds in 96 bits). The
  retry delays and the prune age are computed in them, saturating, so a
  deadline of `std.Io.Duration.max` is no deadline and not an overflow; the
  options and the calls to `Io` stay `std.Io.Duration` and `Timestamp`.
- **Names and input** (`bounded.Array` for the temp names, held in place; the
  path `resolve` takes, marked as input until its checks have read it).
- **Contracts** (`assert.invariant`, for a caller's misuse as for airlock's
  own state), fail-stop in every build. `file()` and `writer()` only
  on an `open` pending, since after a sync the temp is closed on POSIX and its
  descriptor number may belong to another file; `commit` only until the
  pending ended, where it was `unreachable`, undefined behaviour in
  `ReleaseFast`; `Batch.addPending`, `Batch.init`, `drawName`, `Seam.setPlan`.
  Every move of a staged file goes through one table (`Staged.State.moves`).
  Each is one comparison next to a system call.

Kept as they are, each with its reason:

- `FileId.volume` and `FileId.file` stay `u64` and `u128`: an OS boundary
  (strand writes these field names and widths into checkpoints), not a pool
  key, and not persistent across remounts either.
- `sys.linuxVolume(major, minor)` and the `sync_file_range` offset and length:
  C and OS boundaries, with a test for the major and the minor.
- The byte counts of the writer (`since`, `offset`, `writeback_bytes`): one
  kind of number, only ever compared with each other. No danger.
- Counts (`Made.created`, the `pruneTemps` result, draw and retry counters,
  `Batch.len`): bounded by a path, a directory or a constant. No danger.
- `Reached` is returned as it is. Zig rejects a dropped result, so ignoring one
  takes an explicit `_ =`. Calls that can refuse are named
  (`commitOrRefuse`), so ignoring them is a design that removes the class.
- Pendings and batches are not `own.Owned`. The handles they hold are
  (`held.File`, `held.Dir`), but ending one is more than a close: a temp is
  unlinked, a commit may have published it, and what could not be removed is
  told in `Diagnostics`. `discard(io)` and `reset(io)` stay explicit.
- Three `unreachable` in `Batch` over closed local state, each with its reason.

`ci/preflight.json` declares glint's A004 at `gate` for the sources under
`src`, tests included. Benchmarks, the example and `ci` are not listed in the
package's `.paths`, so they are outside that declaration. The pinned preflight
runs glint, which accepts the setting, so A004 and Z026 (every empty catch
carries a written reason) fail `bay lint`.

## Benchmark workloads

`bay bench` builds and runs the rows in ReleaseFast. The installed
`zig-out/bench/airlock-bench` accepts a row prefix and `--dir <parent>` to
select a disk. It creates and removes only its own random child of that parent.
Each row gets an empty directory; overwrite rows first create their target.
`--smoke` returns after parsing: hosted CI compiles every row without taking
measurements.

Rows cover raw primitives; syncs at each level; new and overwrite publishes
at 4 KiB and 1 MiB; batches of 1, 10, 100 and 1000 files at 4 and 64 KiB,
with renames, writing handles and paths; a mapped file's dirty 4 KiB and
1 MiB at each level; Linux parallelism 1, 4, 16 and 64;
name operations; append and migration baselines; and inline versus an
application-supplied Threaded executor. macOS and Windows run p1 and p16 alone.

Primitive probes dirty 4 KiB before starting the timer, then time only the
sync; directory probes similarly create an entry before timing its sync.
Publish and batch rows include creation, writing, commit and handle cleanup.
Their latency is per operation/batch, while `per_second` counts files for
batch rows. Probes take 1000 samples; replace takes 200 at 4 KiB and 50 at
1 MiB; the `batch/` rows take 20 at N < 100 and 3 otherwise. Small batch samples give
throughput, not a statistically strong tail estimate. Append comparisons
write successive 4 KiB records outside the timer and compare full syncs at
the same reached level.

W, B and F count writeouts, barriers and device flush calls. `raw_calls`
counts only airlock's seam events, excluding std-shaped opens/writes and
executor scheduling. Counts are collected separately, outside the timer.
Raw probes count their one primitive directly. A baseline bypassing airlock's
seam has `counts_available: false`; its zero fields are not syscall counts.
The batch flush-each row uses airlock and is counted. Deterministic tests
assert the design's barrier counts; CI never gates latency or throughput.

The starting cost budget is one device flush rather than N: with a roughly
4 ms flush and 20 us writeout, N = 100 costs about 400 ms when each dirty
file is flushed immediately, versus 4 ms + 100 writeouts plus opens, writes
and identity calls for a batch. Linux instead retains N data syncs and
expects concurrent filesystem journal commits to share flushes. Device,
filesystem and dirty-handle behavior determine whether those estimates hold.

## macOS batch strategies

`airlock-macos-batch` isolates write-all-then-sync strategies and emits the
write, sync and close times separately, plus every raw file-sync duration.
It accepts `--dir`, `--rounds` (default 9), `--n` (100), `--size` (4096),
`--parallel` (16) and `--filter <strategy>`. A fresh directory is created for
every sample; its setup flush is outside the timer. Strategies rotate between
rounds. All contract baselines identify each writing handle's volume, sync
that handle and fully sync its parent. `writes` has no durability; reopened
rows are references with the documented fresh-descriptor error limitation.
`writeout_full_each` writes every file out before its full-sync series;
`writeout_parallel` overlaps writeouts in bounded groups then fully syncs the
directory. `batch`, `pending` and `paths` exercise the public API. None of the
raw strategies hides primitive refusal behind a fallback.

`--other-dir <parent on a different volume>` splits the public batch, pending
or path rows between two verified distinct volume IDs, including both parents.
It can use the internal APFS disk and a mounted APFS image together.
`--audit` on the two-volume `batch` row checks 102 W + 2 F for N=100
through shakedown; those instrumented timings are separate from timed rows. The image
is still backed by the internal disk, so it is a second filesystem, not an
independent external-device test. `--smoke` takes no measurements on any OS.

## Where the timings are taken

On a quiet machine, never on hosted runners: shared CPU, virtual storage and
load cannot establish a durability or throughput target, so CI compiles and
smoke-runs the benchmarks only. On Windows, the symlink rows run where the
process may create symbolic links, and the macOS strategy program emits no rows
because its strategies require Darwin primitives. Raw primitive refusals remain
refusal records, without fabricated latencies.

## Decisions the calls do not show

- **One lock-file protocol, git's**: an exclusive `<path>.lock` made by `Temp.exact`, git's backoff, an optional
  holder file (`<path>~pid.lock`, `core.lockfilePid`), committed as the new file or released. A held lock is
  `error.LockHeld`; a stale one is reported, never broken, because breaking a lock on a guess (a reused pid,
  another host) loses data. Advisory locks stay std's (`File.Lock`).
- **A lock is closed by the lock, once, when the caller says it is written.** `Lock.close` syncs and lets go of the
  file and its directory; `commit` and `release` then go by name. It is not done unasked, because a lock is written
  through its file as well as its writer and only the caller knows the last write; and it is not a batch's, because
  held locks end one at a time, between other work, and some are released. An open descriptor kept the file's number
  from being given to another file; exclusive creation keeps the name only against those who respect it. So a closed
  lock keeps the file's volume, number and creation time, and asks the name for them before it renames or removes:
  the number alone would not do, as ext4 gives a removed file's number to the next one made. (A file given that
  number within the clock tick the lock was made in is not told apart.) Windows asks the handle
  it then renames or deletes by, so nothing comes between. Elsewhere there is no rename by descriptor, and a file put
  there between the question and the rename is taken for the lock's, as one is with an open lock. Where the file
  system keeps no creation time (some network and FUSE mounts, Linux before it had one there) the number alone is
  asked, and where numbers change while a file is closed, a closed lock can be `error.LockLost` though nobody touched
  it. Release opens no directory on POSIX: a program that ran out of descriptors must still remove its locks.
- **Refusal is a call of its own.** Only the `...OrRefuse` calls hold `LevelUnavailable` in their error sets, and
  on Darwin and Windows they fail before anything is published (on Linux a directory sync's refusal is seen only
  after the rename). Every other call degrades and says so in `Reached`: a call that cannot refuse has no error to
  ignore.
- **Fall back only on refusal codes.** EINTR is retried for syncs, opens and renames, with a cancel check, and
  never for `close`, which Linux completes even when it reports EINTR, so a retry could close another thread's
  file. Everything else is final: an EIO is never answered with a weaker call (fsyncgate).
- **Directories are synced on every OS.** Windows flushes one by reopening it with `FILE_ADD_FILE|SYNCHRONIZE`.
  Linux accepts an `O_PATH` directory: on EBADF airlock reads `F_GETFL`, and only for `O_PATH` (or `AT_FDCWD`)
  reopens `"."` relative to it; any other EBADF is returned, so a reused descriptor number is never synced.
- **A Windows rename goes through the temp file's own handle** (`FileRenameInfoEx` with `REPLACE_IF_EXISTS`,
  POSIX semantics, read-only ignored), retried under contention with jittered backoff until a deadline (2 s by
  default). NTFS reports "the target is open" as `ACCESS_DENIED`, so a real denial costs the deadline too.
  Renaming by path, as std does, gives a scanner a window.
- **A directory is held before a name in it changes.** `rename`, `renamePreserve` and `remove` open the directories
  they will sync first, change the name relative to those handles and sync the same ones, as a commit does: opened
  by path afterwards, a link on the way pointed elsewhere meanwhile would have another directory synced. So they need
  the right to read those directories, which the calls that sync nothing do not.
- **A taken name is one error.** `renamePreserve` rests on each system's own rename that never replaces, and asks
  what is at the new name only where a system answers for something else first (another volume, access, a
  directory without hard links), or takes a name renamed to itself for done (Darwin and Windows).
- **Every sync, rename, unlink, close and identity call goes through `src/sys.zig`.** std cannot carry the
  refusal codes: its POSIX sync treats `EINVAL`, `EBADF` and `EROFS` as bugs, and its Windows sync turns every
  unlisted status into `Unexpected`. std's `File.sync` and `createFileAtomic` are never used for durability, and
  preflight's durability rules hold every family package to that: one door.
- **Not used:** `O_TMPFILE` (it saves no call, needs `/proc` or a capability, cannot replace a name, and btrfs
  needs another flush after `linkat`) and `syncfs` (it flushes other processes' data and reports errors only
  since Linux 5.8).
- **Syncing by path** (`syncPath`, `Batch.addPath`) stays for checkout-sized work that cannot keep every
  descriptor open, with its limit: a freshly opened descriptor can miss a writeback error reported elsewhere.
  `Pending` always syncs the handle that wrote.
- **A lone `keep_existing` commit** that finds the name taken reports `kept` at `.none`: nothing airlock did made
  the existing file durable. A batch syncs it.

## Left out

Lock leases refreshed by mtime (they break locks on a timer); write-ahead logs, group commit and record framing
(airlock syncs, it does not decide when); persistent file identity across remounts; a copy-on-write clone on its
own (it is a durable copy's fast path, never unsynced); preserving xattrs, ACLs and owner on replace
(`ReplaceFileW` is not atomic); mapping files (std maps them; airlock makes a mapped range durable).

Not yet verified against a primary source: what APFS does with `F_BARRIERFSYNC` on a third-party drive without
barrier support (`SyncOptions.barrier = false` closes that window at two full syncs per replace), and the BSD
rows: CI runs a part of the suite on FreeBSD, which shows the calls are made and not what they keep.
