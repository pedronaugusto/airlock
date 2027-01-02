# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.11.1] - 2027-01-02

### Fixed

- On Windows a call that opens, makes, renames or links by name fits a small stack. In a Debug build it took 1.7 MiB and more, and ended a task with less, as a task of an evented runtime can have, with a stack overflow; in a release build 640 KiB. A relative name and a drive's absolute one are now converted in one buffer. The README's Platforms says what stack a call needs.
- On Windows `symLink` and `symLinkOrRefuse` answer `error.NameTooLong` for a target longer than the system takes.
- On Windows `lockHolder` answers that a lock is held, and names no process, where the holder file's path is longer than the system takes.

## [0.11.0] - 2026-12-29

### Breaking

- `airlock.testing.Call` (`Seam`'s plans, counts and traces) gains `remove_dir`, `set_owner`, `read_link`, `reserve` and `open_beneath`: a `switch` over it gains an arm.
- `CreateError` (`Pending.CreateError`) gains `error.OwnerNotKept`, which only `Owner.keep` meets, and with it `WriteFileError` (`Pending.WriteFileError`), `WriteFileOrRefuseError` (`Pending.WriteFileOrRefuseError`), `CopyError` (`Pending.CopyError`) and `LockError` (`Lock.Error`), and what `create` (`Pending.create`), `writeFile` (`Pending.writeFile`), `writeFileOrRefuse` (`Pending.writeFileOrRefuse`), `copyFile` (`Pending.copyFile`) and `lock` (`Lock.take`) fail with: a `switch` over the whole set gains an arm.
- Fields that are not for use: `Pending.staged.given` and `airlock.testing.Seam.hook.space` are new.
- `TempDir.CreateError` has `error.FolderLeft`: `tempDir` (`TempDir.create`) made the folder and could neither open it nor
  remove it again, so it is still in `parent`, empty. A `switch` over the errors needs its arm.

### Added

- `TempDir` (`tempDir(io, parent, options)`, `TempDir.Options`, `TempDir.CreateError`, `TempDir.RemoveError`): a temporary folder, its user's alone from the call that makes it, under a name with 128 bits from `std.Io.randomSecure`. `dir` and `name` lend it, `remove` and `deinit` take it away with all that is in it and never follow a link, in constant memory at any depth, and `keep` leaves it. `TempDir.systemPath(environ)` is the system's own directory for them. Not synced, and one a crash leaves is the caller's to remove.
- `TempFile` (`tempFile(io, parent, options)`, `TempFile.Options`, `TempFile.CreateError`, `TempFile.RemoveError`): a temporary file open for reading and writing, private and named the same way. `unnamedFile(io, parent)` (`TempFile.unnamed`, `TempFile.UnnamedError`) is one with no name, gone once it is closed or the process ends.
- `openOrCreate(io, dir, sub_path, options)` (`OpenOrCreateOptions`, `OpenOrCreateError`): opens a file for writing, or makes it, truncating nothing, for a file that several processes share. On macOS one of two that make a name at once through a directory's handle can be told `error.FileNotFound`; that answer is asked for once more, and the second stands. It takes an advisory lock with the open, to wait for or not.
- `CreateOptions.owner` and `CopyOptions.owner` (`Owner`): the owner and group of the file a replace replaces are kept. `keep` gives them or fails with `error.OwnerNotKept` and nothing changed; `keep_if_allowed` gives both, else the group, else neither, and permissions taken from the replaced file then lose what they would give to others: without the group, the group and everyone else have what both had, and without either there is no set-id. The temp is its owner's alone until it has its group. Not on Windows, where the owner is part of the access list. `process`, as before, is the default.
- `CreateOptions.links` and `CopyOptions.links` (`Links`): `follow` replaces what a symbolic link at the destination leads to, through at most forty links, with its temp and its directory sync beside the target, and the links stay; a target that is not there is made. The caller's buffer holds the target's path until the pending ends. `replace`, as before, is the default.
- `Volume.space(io, dir)` (`Volume.Space`, `Volume.SpaceError`): the size of the volume a directory is on, in bytes, what is `free` on it for anyone, and what is `available` to the user who asks: without root's reserve, and on Windows within the user's quota. `airlock.testing`'s `Options.space` gives a test's answer; without it a simulated disk's is `error.SpaceUnknown`.
- `reserve(io, file, len)` (`ReserveError`): takes room on the volume for the first `len` bytes of an open file, by Linux's `fallocate`, macOS's `F_PREALLOCATE` or Windows' allocation size, with its length and contents unchanged. A volume without the room is `error.NoSpaceLeft` before anything is written, and a file system that reserves nothing `error.ReserveUnsupported`.
- `Root`: a folder's interface by paths from untrusted input, none of which leads outside it: `openFile`, `createFile`, `openDir`, `makePath`, `stat`, `readLink`, `writeFile`, `symLink`, `hardLink`, `rename`, `renamePreserve`, `remove`, `removeDir`, `removeTree` and `setTimes`. A link inside is followed where the call opens what it leads to; one that leads out, an absolute target included, is `error.Escapes`.
- `ResolveOptions.links` (`ResolveLinks`): `inside` follows a link in a directory's place while it stays beneath the root, through at most forty; `refuse`, as before, is the default. On Linux `openat2` opens the directory in one call where the kernel has it.
- `copyFile` and `Pending.copyFrom` clone on Windows where the volume can (ReFS, a Dev Drive): `Copied.by` is `clone`, and `Clone.always` no longer `error.CloneUnsupported` there. A test on Windows that counts or lists calls has a `clone` more for each copy.

### Changed

- Pins aegis 0.7.0.

### Fixed

- `makePath` on Windows makes no directory where a link that leads nowhere points: the link is a name that is taken, and the call is `error.FileNotFound`, as on every other system.
- On Windows a name whose file another process or thread is deleting at that moment is a named error everywhere: `create` (`Pending.create`) is `error.Busy`, `lock` waits for it as for a lock that is held, or is `error.LockHeld`, a rename is tried again within its `busy_deadline`, an open and `hardLink` are `error.FileBusy`, and a removal another came before is `error.FileNotFound`. Each could be `error.Unexpected`.
- On macOS a name made, linked or renamed into a directory that another process or thread is removing at that moment is `error.FileNotFound`, and `makePath` starts again, as on the other systems. It could be `error.Unexpected`, or `error.BadPathName` from `openOrCreate` and `Root.createFile`.
- A temp file, a lock or a directory whose name the file system cannot hold is `error.BadPathName`, as std's own calls say it, and no longer `error.Unexpected`.
- `resolve` on NetBSD answers a link in a directory's place with `error.Escapes`. It was `error.Unexpected`.
- Windows, on a file system without the POSIX rename and delete: a replace or a removal that fails, and cannot give the
  read-only file that stays its attribute back, is `error.AccessDenied`, as a sync of such a file is.

## [0.10.0] - 2026-12-28

### Breaking

- `lockHolder` (`Lock.heldBy`) fails with `Lock.HeldByError`, the errors of `stat`, where it had those of `std.Io.Dir.access`: a `switch` over the whole set gains their arms. A link at the lock's name is the lock, whatever it leads to, as it is for who takes it. It asks by airlock's own call, as the rest of airlock does: over a simulated disk it is given `airlock.testing`'s `Seam`.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`).
- The README opens its usage with a short whole program, `examples/quickstart.zig`, which the tests run.
- Every name a module exports has a doc comment.

### Fixed

- A name longer than a name may be is `error.NameTooLong` on Windows from `lockHolder` (`Lock.heldBy`) and for the source of `copyFile`, as from airlock's other calls, and a name with a character Windows has in none is `error.BadPathName` from `lockHolder`.
- A path longer than any Windows has, 32,767 units, is `error.NameTooLong` there from every call, and so is a link's target longer than a link there holds, 4,091 units.
- On macOS a `Pending` that `copyFrom` filled with a clone can be written on, as one filled with a copy can: `file` and `writer` gave a file open for reading alone, and the write was `error.NotOpenForWriting`.

## [0.9.0] - 2026-12-25

### Breaking

- `Lock.commit` fails with `Lock.CommitError`, `Pending.CommitError` with `error.LockLost` and the errors of opening the lock's directory and looking at its file again, which only a lock closed by `Lock.close` meets. One call commits an open lock and a closed one, so its set is the wider. Migration: a function that returns what `Lock.commit` fails with names `Lock.CommitError` where it named `Pending.CommitError`, and a `switch` over the whole set gains an arm for `error.LockLost`.
- `Lock.pending` is private: a closed lock is committed and released by the lock. `Batch.addPending` of a closed lock's stops the program.

### Added

- `Lock.close(io, options)` (`Lock.CloseError`): ends the writing of a lock and keeps it held with no descriptor. The writer is flushed, the lock file synced at `options.level` and closed with its directory, and `<path>.lock` holds the lock until `commit` or `release`, which find it by its name: a program holds hundreds of locks under a small descriptor limit, where each took two (one directly in the directory given, one). A file at that name that is not the lock's own is left alone, `error.LockLost` from `commit`. A closed lock whose commit fails before the rename is closed again. A lock never closed makes the calls it made.
- `windowsEscapes(path)`: `escapes` by the Windows rules on every host, for a reader of archives whose names may be unpacked on another system. `\` separates, and a drive letter, a stream, a component Windows strips and a device name escape. The device names are `CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, and `COM` or `LPT` with a digit or a superscript one, two or three, with any extension and spaces before it. `Escaped`, what it and `escapes` return, is public by name.
- `renamePreserve(io, old_dir, old, new_dir, new, options)` (`RenamePreserveError`): a rename only where nothing is at the new name, synced as `rename` syncs. Whatever is there, a directory, a dangling link and the file itself included, stays, and the call is `error.PathAlreadyExists` on every host. One step where the system has it (`renameat2(NOREPLACE)`, `renameatx_np(RENAME_EXCL)`, a Windows rename that does not replace), a hard link and a removal where it does not, and `error.OperationUnsupported` with nothing changed where there are no hard links either. On Windows a read-only file is renamed, where `std.Io.Dir.renamePreserve` gives `error.AccessDenied`.
- `renamePreserveUnsynced(io, old_dir, old, new_dir, new, busy_deadline)` (`RenamePreserveUnsyncedError`): the same rename with no sync after it, as `renameUnsynced` is `rename`'s.
- `airlock.testing`'s `Seam.create` and `Seam.over` refuse a simulation without a disk, `error.SimulationWithoutDisk`: airlock's calls went to the real system without a word. A test that did this fails once its package takes this version.

### Changed

- Pins aegis 0.6.0.
- `airlock.testing`: a `create` or `writeFile` that takes the permissions of the file it replaces (`.mode = .inherit`, the default) records `stat` first, and on Windows the `close` after it. A test that counts or lists calls has one more.

### Fixed

- `create` makes the temp of a replace with the permissions of the file it replaces, and a temp with exact permissions with those: it is never open to more than the file it will be. On macOS a source its group or everyone may read or write where they may not the copy is copied, not cloned, and `clone = .always` is `error.CloneUnsupported` there.
- A path to a file at a drive's root on Windows (`C:\config.json`, `\\?\C:\config.json`) is a file in the root. `create`, `writeFile`, `lock`, `copyFile`, `symLink` and `Batch` opened `C:`, the drive's current directory, made the file there, over one of the same name, and returned as if they had made the one named; `rename` and `remove` synced that directory instead of the root. `C:name` is `name` in the drive's current directory.
- A name longer than a name may be is `error.NameTooLong` on Windows from `create`, `writeFile`, `lock`, `rename` and `stat`, as on every other system. Where Windows was asked about it, it was `error.BadPathName`.
- `create` and `writeFile` to a name longer than a name may be are `error.NameTooLong` on Linux. Looking at the file they would replace panicked in a Debug build and was `error.Unexpected` in the others.
- A drive's name after a directory on Windows (`dir\C:name`) is `error.BadPathName` from `create`, `writeFile`, `lock`, `copyFile` and `symLink`. They made the temp in `dir` and published it as `name` in the drive's current directory.
- `Pending.copyFrom` on macOS copies into a temp named for its destination (`Temp.suffix`, and so a `Lock`), whatever the length of the name. From 26 bytes on it cloned, under a name `pruneTemps` could not find after a crash, and past 58 bytes it stopped the program.
- `Pending.copyFrom` on macOS copies the source from its start wherever the file's descriptor stands, and leaves it there. A file read or copied before was copied from there on, so the copy was short or empty, and was published as whole, with `size` given too.
- `Batch.commit` at every level, `.none` too, writes what a pending's `writer` still holds before it publishes the file, and a write that fails there publishes nothing.
- `Batch.commit` at `.ordered` on macOS and Windows orders every file it holds: one added by `addFile` or `addPath`, and one `keep_existing` kept, gets a barrier (a flush on Windows) on its volume as a pending does, and a refused one is reported.
- `Batch.fence` holds in a batch over several volumes on macOS and Windows: each volume renamed on before the fence is flushed there. A batch on one volume makes one call at a fence.
- `Batch.commit` on a Windows file system that opens no directory for a flush publishes and is `.ordered`, as `Pending.commit` is. `Batch.commitOrRefuse` is `error.LevelUnavailable` there with nothing published, for one more open of each directory.
- `rename`, `renamePreserve`, `remove`, `makePath`, `symLink` and `syncDir` on such a file system report the refused sync as `Pending.commit` does: a name changed there is `.ordered`, `syncDir` is `.none`, and `symLinkOrRefuse` is `error.LevelUnavailable`. They were `error.PublishedNotDurable` or `error.NoDevice`.
- `Batch.commit` on Windows waits up to `busy_deadline` for a file it opens to sync, one `keep_existing` kept or one added by `addPath`, when another process holds it, and `syncPath` up to 2 s. It was `error.FileBusy` at once.
- `rename`, `renameUnsynced`, `renamePreserve` and `renamePreserveUnsynced` on Windows wait up to `busy_deadline` for the file they rename when another process holds it, as they do for the name it goes to. It was `error.FileBusy` at once.
- A commit on macOS whose file sync falls back to a plain `fsync`, its barrier or full flush refused, is `.written`, as `Reached` says. A directory flush that worked after the rename made it `.full`, though a power cut between the two could leave the new name over contents not yet there.
- Two syncs of one read-only file at once on Windows, by `Batch.commit` or `syncPath`, are both made. One of them could be `error.AccessDenied`.
- A `busy_deadline` of `std.Io.Duration.max` on Windows retries for as long as it takes. It overflowed: a panic in a safe build, no retry in the others.
- A cancel an `airlock.testing` plan puts at a temp's `close` over a simulation closes the simulated file. It was closed on the real system, where the number is no descriptor of the program's.
- `airlock.testing`'s `Seam.reopen` lets the task standing at the gate go, as it says, and unsets both of the gate's events for the next one. It opened the gate and left the task standing.
- `Batch.failure` after a cancel that lands while a commit waits for its concurrent syncs is the first entry of that group, with `error.Canceled`.
- `rename`, `renamePreserve`, and `remove` at `.data` or above open the directories they sync before they change a name, and change it in those. They opened them after, by path, so a link on the way that was pointed elsewhere in between had the wrong directory synced and the change reported durable. One that cannot be opened, as one the process may write to and not read, is the open's error with nothing changed; it was `error.PublishedNotDurable`. An `airlock.testing` plan sees the name in its directory at these calls (`b`, not `out/b`).
- `rename` and `renamePreserve` of a directory whose name is given with a separator at its end (`b/y/`) sync the directory that holds the name.
- `symLink` on Windows removes the name it made when the link cannot be, as for a user without the right to create links (`error.PermissionDenied`), and says in `Diagnostics.left` when it could not.
- A NUL in a name or in a link's target is `error.BadPathName` from every call that takes one, on macOS, Linux and the BSDs, and in a link's target on Windows.
- `resolve` and `makePath` on Windows enter a directory the user may only read, as on every other system.
- `resolve` returns `error.Canceled` for a cancel that lands while it asks whether a link is where a directory should be, and `lockHolder` for one that lands while it reads the holder file.
- A commit at `create_new` or `keep_existing` that finds the name taken removes its temp whatever the task is told, and with a `Lock` its lock file. A temp that cannot be removed is in `Diagnostics.left`, and the commit is `error.PathAlreadyExists` or `kept` all the same.
- `Pending.writer` called again first writes what the writer before it still holds.
- A cancel while `Pending.commit` writes what the writer still holds returns `error.Canceled` with the pending open and its bytes in the writer, to commit again.
- A lock with `Holder.pid_file` makes its holder file anew: a link at `<path>~pid.lock` is replaced, and the file it names is left as it was.
- `lock` with `Holder.pid_file` canceled as it writes the holder file removes it with the lock. `<path>~pid.lock` stayed, untold.
- `Diagnostics.left` is null for a name that was not there to remove. Every commit or release of a lock without a holder file put `error.FileNotFound` there.
- `lock` on Windows in a directory where this user may not create a file is `error.AccessDenied`, at once or when the wait runs out; `error.LockHeld` is for a lock that is there.
- `remove` on Windows leaves an empty directory where it is and is `error.IsDir`, as on Linux. A link to a directory is removed.
- `scan` on macOS gives a mount point and a firmlink (`/dev`, `/Users`) the stat `airlock.stat` gives the name: the directory it leads to. A batch gave the one under the mount, or the link.
- `pruneTemps` leaves a temp still being made that has the times of an old file: a clone on macOS, which takes its source's, and one the caller gave a time with `setTimestamps`. The age of a temp counts from the later of its modification and its change time, so a test cannot make a temp old by its modification time alone: it asks with a clock that is ahead, or a shorter `older_than`.
- `pruneTemps` goes on past a temp it cannot remove, another user's in a sticky directory, and returns that error once the rest are gone. It stopped there, on every run, so the temps listed after it were never removed.
- `pruneTemps` removes temps on a file system whose directories do not say what an entry is (XFS without `ftype`, some network and FUSE mounts).
- `stat` and `FileId.ofPath` on macOS, Linux and the BSDs are `error.InputOutput` where the disk cannot read the file's metadata, as they are on Windows. It was `error.Unexpected`.
- `Volume.of` answers on every Linux target: 32-bit ones, s390x and 64-bit PowerPC as x86_64 and aarch64.
- On 32-bit Linux without a C library a file past 2 GiB is synced by its path and written through a `Pending`. `writeback_bytes` starts no early writeback on a 32-bit target.
- A read-only file or temp on a Windows file system without the POSIX delete (FAT, some SMB servers) is removed, by `remove`, `pruneTemps` and a commit or discard that takes its temp away. It was `error.AccessDenied`, or a temp left behind.
- A replace on Windows that fails on a file system without the POSIX rename (FAT, some SMB servers) leaves a read-only target read-only.
- `setTimes` gives a time the system's call cannot hold as the nearest one it can: on Windows the years 1601 to 30828, elsewhere what a `timespec` counts.

## [0.8.3] - 2026-12-22

### Added

- `MakePathOptions.sync_existing`: `makePath` syncs the names of the path's directories that were there already too. A process that died after creating a directory and before syncing its name leaves one a power cut can still take, with all that was made durable in it since. `Made.unsynced` counts the names in a directory this process may not open or sync, which are passed over without a wait; on Windows a directory another process holds is waited for first, up to 2 s. Off by default.

### Fixed

- `makePath` with an absolute path whose first directory is missing (`/data`) creates it in the root. It was created, with the rest of the path under it, in the directory passed as `dir`: with `cwd()`, `/data/a` became `data/a` in the directory the process was running in, and the call returned as if it had made `/data/a`. A program that made such a path may have left one there.

## [0.8.2] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- The development build pins shakedown 0.8.0, its release, where it pinned commit f0a774c.
- Development on preflight 0.21.1, the workflow generated for it.
- Pins aegis 0.5.1.

## [0.8.1] - 2026-12-18

### Added

- `lint_rules`: AR001 ("durability"), a ban on by default that glint holds a program importing airlock to: `std.Io.File.sync`, `std.Io.Dir.createFileAtomic`, `std.Io.File.Atomic`, `std.Io.Dir.symLinkAtomic`, `std.posix.fdatasync` and `std.posix.syncfs`, and the C symbols `fsync`, `fdatasync`, `syncfs`, `NtFlushBuffersFile` and `NtFlushBuffersFileEx`, each with the airlock call that replaces it (`syncFile`, `syncDir`, `create`, `writeFile`, `Pending`, `symLink`, `Batch`). The raw bindings under `std.os.linux` and `std.c` are glint's own P007 ban outside a package's seams.

### Changed

- Development on preflight bac11ce, 0.20.2's final head, and shakedown f0a774c, the one it pins: the consumer check takes its packages from the manifest, where the build named aegis by hand.
- `sys.close` is declared for POSIX targets alone: on Windows the declaration is the compile error, where its body was, so a check of airlock's API for each target passes over it there, as it does any declaration a target does not have. A program that calls it compiles and behaves as before.

### Fixed

- `pruneTemps` lists the directory through a handle of its own, so a directory its caller opened without iteration works on every system. Linux refused the listing of such a handle (EBADF, a panic in a Debug build) and Windows denied it, where macOS listed it. A directory airlock opens through a `testing.Seam`'s route is opened for iteration, as the system call's handle is.

## [0.8.0] - 2026-11-30

### Breaking

- A lock's holder file is advisory, as git's: `Lock.take` (`lock`) no longer gives the lock up when `<path>~pid.lock` cannot be written, or when one a crash left cannot be removed. git takes the lock all the same (`update-ref` with `core.lockfilePid` and the holder file's name blocked writes the ref), where `take` failed with the holder file's error. The lock says it in `Lock.holder`, a `Lock.Marked`: `none`, `recorded`, or `not_recorded` with the `Lock.HolderError` that stopped it, for the caller to report as git warns; a library prints nothing. `Lock.Error` (`LockError`) loses `Lock.HolderError` and `error.NameTooLong` for the holder file's name, which is `not_recorded` too; a cancel while the holder file is written still gives the lock up. A `Lock` written out field by field, `Lock.pending`, also names `Lock.holder`. Migration: a `switch` on `LockError` drops those arms; a caller that reported a holder file's failure reads `lock.holder`.
- `LeftError` (`Diagnostics.left`) is never `error.Canceled`: it is `sys.UnlinkError` without the cancel. A removal that only tells a name left behind (a lock's holder file, a temp after its rename or a failed link, a clone's spare name) runs with the task's cancels blocked, so the name goes whatever the task is told and the cancel waits for its next cancelation point (see Fixed). No package reads `LeftError` or `Diagnostics.left` but airlock's own tests. Migration: a `switch` on a `LeftError` drops its `error.Canceled` arm.

### Changed

- Development on preflight ee424dd: its watchdog reads the tests' process tree from the runner's supervisor, outside the tests' process, so the leak tests' count of the process's descriptors holds on Linux, where a reading in flight moved it (release run 46459979916, "expected 15, found 13").
- Pins aegis 0.5.0. Development on shakedown 73426f3: the crash test's `recover` and `check` take the recovery's allocator, as `everyCrash` hands it, and its seam in `setUp` takes the simulation's.
- A handle closed through a `testing.Seam`'s `Io`, by std's `close` or by its aegis owner, is the seam's `close` call, made once through the route or the seam's base, where only the closes airlock made raw were. The files and directories airlock holds are aegis's `own.File` and `own.Dir`, released through the caller's `Io`, where they were owners of airlock's own that released through its raw seam.

### Fixed

- A cancel that landed on a lock's holder-file removal is the task's again: `Lock.commit` and `Lock.release` removed `<path>~pid.lock` at a cancelation point and wrote a cancel delivered there into `Diagnostics.left` as a name left behind, so the commit or release went on as if no cancel came and the task's later waits could no longer be canceled (relic's tests on airlock 0.7.0 b789b8b: tasks told to stop that went on over their locks). The removal now runs with the task's cancels blocked, as a pending's temp removal already did; so do the temp removals after a publish's rename and on a link's error paths, and a clone's spare name. Tests: a cancel pending as a lock commits, and as one is released, reaches the task.

## [0.7.0] - 2026-11-21

### Breaking

- Adding past a `Batch`'s slots is the caller's error, which `Batch.room` (how many more adds the slots hold) lets it avoid, where it was `error.BatchFull`: `Batch.addDir`, `Batch.addDirPath`, `Batch.addFile`, `Batch.addPath`, `Batch.addPending`, `Batch.fence` return `void` where they returned `error{BatchFull}!void`, `Batch.AddError` is gone, and `error.BatchFull` left `Batch.commit`, `Batch.commitOrRefuse`, `Batch.CommitOrRefuseError`, `Batch.Slot.err`. A slot's `Batch.Slot.kind` is the public `Batch.Kind` and `Batch.Slot.owned` is gone (named here as preflight's release check reads them from ci-standard f991816 on; the check before it passed airlock's build without them).
- `Temp` and `Pending.Temp` have a `suffix` arm, `Scan.arm` is the public `Scan.Arm`, a tagged union of the arm and its place in the directory (`start`, `batch` a `Scan.Batched`, `plain` a `std.Io.Dir.Reader`) whose arm is entered by assigning it, where a scan's first `next` stepped an `aegis.state` machine it held `catch unreachable` (glint Z026), and `SymLinkOrRefuseError` no longer holds `error.OperationUnsupported`: `Temp`, `Pending.Temp`, `Scan`, `Scan.arm`, `SymLinkOrRefuseError`.
- `Scan.dir`, and a pending's `root` (the directory its destination is named relative to), are `aegis.own.Unowned(std.Io.Dir)`, where each was the `std.Io.Dir`: the caller opened it and closes it, and airlock never does. Read one with `.get()`.
- `testing.Seam.gate_taken` is an `aegis.Atomic(Seam.GateState)` (`open`, `taken`), where it was a `std.atomic.Value(bool)`; the seam alone sets it.
- `testing.Seam`'s descriptor peak is `peakDescriptors()`, where it was the field `peak_descriptors`: the seam's plan and peak are held in an `aegis.SpinRwGuarded`, where a raw `std.atomic.Mutex` beside them was taken by hand.
- `renameUnsynced(io, old_dir, old, new_dir, new, busy_deadline)` is the rename with no sync, git's (Windows' busy retry included), and fails only with `Io.Dir.RenameError`. `rename` is it followed by the directory syncs, and its level is `.data` or `.full`: one that syncs nothing stops the program, where it renamed and returned `.none` under a `RenameError` that still carried `PublishedNotDurable`, which no sync could raise. (relic's `fs.rename`, which held that error `unreachable`.)
- A `Batch` add takes a slot it is given room for: `addFile`, `addPath`, `addPending`, `addDir`, `addDirPath` and `fence` return nothing, an add past the slots stops the program in every build, and `room()` says how many are left. `AddError` is gone, and so is `BatchFull` from `Batch.Error` (`commit`'s and `commitOrRefuse`'s sets), where no commit could raise it. Every caller sizes its own slots: one that fills a batch commits it when `room()` is 0. (relic's `fs.syncAll`, which held each add and the commit's `BatchFull` `unreachable`; chronicle's backup, which checked its count and carried `BatchFull` in its error set.)
- On aegis 0.3.0, which has one way to lend (`borrow`): `Pending.file()` and `Lock.file()` return the `std.Io.File`, lent by value, where they returned `aegis.own.Lent(Io.File)`. The pending (or the lock) still closes it; glint's lending rule keeps a holder from closing it. Migration: drop `.get()`.
- A pending holds its temp and its directory in aegis owners (`own.OwnedIo`), each released once, where it kept them by value beside open flags. `Pending.file()` and `Lock.file()` take `*Pending` and `*Lock`, since a lend binds the owner. An owner binds where it is first used, and a Debug build stops a pending used at one address and then at another: `Pending.move()` and `Lock.move()` give it a new address, for one used and then returned by value or stored elsewhere (not once `writer` handed out a writer, which points into it). Migration: a pending whose file was lent before it is returned or stored goes through `move()`. (relic's `LockFile.open`, which lent the file to its writer and then returned the pending in the lock.)
- `SymLinkError` loses `OperationUnsupported`: Windows makes symbolic links.

### Added

- `resolve`: a path from untrusted input (an archive's member, a patch's file) resolved beneath a root directory, for an extractor or a patch to act on: `Resolved` holds the directory its last component is named in, opened, and that name. Refused with `error.Escapes`, `ResolveOptions.refusal` saying why (`Escape`) and which component, by its text (an absolute path, `..`, a NUL, nothing named; on Windows a `:` drive or stream, a device name, a component ending in `.` or a space) or on disk: each directory opened from the one before without following a link (`O_NOFOLLOW`, on Windows the reparse point opened and its tag read), so a symbolic link or junction in the tree, wherever it points, is never entered, and nothing swapped in after a check is used. `ResolveOptions.create` makes the missing directories on the way, each synced into its parent as `makePath` does. `escapes` is the text's check alone, pure and fuzzed.
- `Diagnostics.left` (a `LeftError`): why a name airlock made is still there, the first removal of one that failed, where each such failure was dropped. A pending tells it through `CreateOptions.diagnostics` (and `Pending.CreateOptions.diagnostics`, `WriteFileOptions.create`): its temp after a create, a sync or a write that failed, or at `discard`; the temp a no-replace publish by hard link leaves as a second name for the file it published; a clone a copy made beside its temp. `CopyOptions.diagnostics` tells a copy's, `SymLinkOptions.diagnostics` a symbolic link's temp after a `symLink` that failed, and `LockOptions.diagnostics` (`Lock.Options.diagnostics`) a lock file left behind, which still holds the lock, or its holder file. A temp whose parent path and name together are longer than a path, which a discard could not name, is told as `NameTooLong`, where it was left untold.
- `Batch.Kind`, `Batch.Volume`, `Scan.Arm` and `Scan.Batched` are public: the types of fields a public struct already held, which glint's Z012 refuses to leave private. Nothing about them changed.
- `Batch.device_calls`: the device flushes and barriers a commit with renames makes on each volume, for the system it is built for (Darwin a barrier and one flush, Windows two flushes, Linux none), so a caller asserting what its batches cost reads the plan from airlock, not a copy of its table.
- `setTimes`: the times of a file, a directory or a link itself, by name, on every platform (std's panics on Windows, and reports a missing name as `Unexpected` on POSIX).
- `hardLink(io, old_dir, old, new_dir, new)`: a second name for a file, never replacing one, on every platform: POSIX `linkat`, Windows `FileLinkInformation` (std 0.17's `Dir.hardLink` refuses Windows outright). A filesystem without hard links is `error.HardLinksUnsupported` by name. A publish's no-replace fallback links on Windows too.
- `lock` (`Lock`, `LockOptions`, `LockError`): git's lock-file protocol, from `lockfile.c`.
  - `<path>.lock` is taken exclusively. `Contention.wait` tries again with git's backoff: the attempt squared in milliseconds, capped at a second, a quarter either way at random. Each wait is a cancellation point, and `error.LockHeld` comes once the wait is spent.
  - `Holder.pid_file` is `core.lockfilePid`'s `<path>~pid.lock`, saying `pid <n>` byte for byte as git writes it. A holder file a crash left is the new lock's to replace, or to remove under `Holder.none`.
  - A lock is a `Pending`: `commit` replaces `<path>` with what was written to it, at its level, and `release` leaves `<path>` as it was.
  - A lock this process did not take is never removed. `lockHolder` reads what a held lock names (`Lock.Held.pid`), git's lock included; whether that process still runs is the caller's to ask.
- `copyFile` (`CopyOptions`, `CopyError`, `Copied`): a durable copy.
  - It goes into a temp next to the destination: a copy-on-write clone of the source where the filesystem makes one (Linux `FICLONE`, Darwin `fclonefileat`), else std's file writer, which copies in the kernel where it can.
  - The copy is synced at its level, renamed over the destination and its directory synced, as `commit` does, so nothing is under the name until the whole copy is.
  - `clone = .always` is `error.CloneUnsupported` with nothing published, and `.never` copies the bytes. `Copied.by` says which happened.
  - The copy takes the source's permissions, or those asked. Windows copies; its block cloning is not yet asked for.
  - Copies made durable together: `Pending.copyFrom(io, src, CopyFromOptions)` fills an open pending from an open file, as `copyFile` does (which is now `create`, `copyFrom` and `commit`), and the pending is committed or added to a `Batch`. `limit` copies the source's first bytes, never as a clone, and a source shorter than it is `error.EndOfStream`. `Clone` and `By` name the choice and the outcome. A clone keeps the temp's permissions; on Darwin only a random temp is cloned.
- `syncMapped(io, map, bytes, options)` (`MappedSyncError`): a range written through a file's mapping (std's `Io.File.MemoryMap`) made durable at a level. Its pages are written back (`msync(MS_SYNC)`; Windows `NtFlushVirtualMemory`, as `FlushViewOfFile`), then the file is synced through `syncFile`'s chain; on Linux the writeback is itself the data sync of the range, and only `full` adds the file's `fsync`. A map std made as a buffer is written back positionally. A new seam call, `write_mapped`; `bench/` has `mapped/` rows.
- `symLink` and `symLinkOrRefuse` on Windows, where they were `error.OperationUnsupported`: a symbolic link reparse point (std's `Dir.symLink`), renamed by handle over the name without following it, synced as on the other platforms. It needs the right to create symbolic links (`error.PermissionDenied` without it). Windows records whether a link points at a directory: `SymLinkOptions.target_kind` is `.detect` (the target, from the link's directory, as libarchive asks it: a directory makes a directory link, anything else or nothing a file link), `.file` or `.directory`.
- `Temp.suffix`: the destination's name with a suffix, such as `.lock`, held inline (a name as long as the platform allows).

### Changed

- airlock's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, and declares the hardened profile in ci/workflow.json, with a `unit` step (the suite alone) that the profile fuzzes and runs under ThreadSanitizer; the hardened and hardened-tsan legs pass.
- The manual Windows benchmark workflow (`.github/workflows/windows-bench.yml`) is removed: timings are taken on a quiet machine, never on hosted runners, and CI runs only the workflow preflight generates.
- Pins aegis 2dd07e6 (governed internals named `aegis_<name>`, SlotPool's keyed form among them, version 2 of its `lint_rules`, `bounded.Array.len` and the rename's other leftovers fixed, `Secret.make`, `eql` and `compare` on the int types) and preflight ci-standard c2f1d77 (glint 0.8 at 46645396). Nothing airlock calls changed. airlock declares no `lint_rules` of its own: the durability door is preflight's default policy (glint P006, its owners airlock and reactor), which names every entry the unreleased version-1 list did.
- Development: blocking_test's call and worker counters, and `Seam.drive`'s finished flag, are `aegis.Atomic` cells of `units.Count` and a two-state enum, where they were raw `std.atomic.Value`s.
- Development: the benches write standard output through a streaming writer, where a positional one wrote it at an offset (a run's rows appended to a file were written over from its start), and say a scratch directory, row, temp or barrier file left behind through std's log.
- The README states airlock's stability policy (0.x, tracking Zig 0.17.x; a breaking change only in a minor release, with its CHANGELOG entry; a patch release never breaks).
- The contracts left on `std.debug.assert` (a scan's buffer and its entries, the attrlist's size, and the tests' model and blocking checks) are `aegis.assert.invariant`: they hold in every build, where they were undefined behaviour in ReleaseFast.
- Pins aegis 0.4.0.

### Fixed

- Windows: a rename that replaces a read-only target returns a cancel that lands while it clears the target's attribute, where it reported the target as denied; a read-only file opened for a flush gets its attribute back even when a cancel lands then, the cancel kept for the caller's next cancelation point, where the file could stay writable and the open read as denied.
- `Volume` reads a FreeBSD volume with `fstatfs`, its type name and whether it is local (`MNT_LOCAL`), where it failed with an unexpected error on every system but Linux, Darwin and Windows.
- A directory sync on FreeBSD reopens a path-only handle and syncs that, as on Linux: std opens a directory it will not iterate with `O_PATH`, which FreeBSD's fsync refuses with EBADF, so `syncDir` and every publish's directory sync failed there with an unexpected error.
- `Lock.heldBy` reads a holder file as git's `read_lock_pid` does, as its documentation said: white space after `pid ` and C's vertical tab and form feed at the end are taken, a NUL ends the text, and a digit separator (`pid 4_2`) names no process, where `std.fmt.parseInt` took it. A holder file longer than git's 32 bytes names none, where a longer one was cut to its first 32 bytes and could read as another pid. A `-`, a value past u32 and 0 name none, where git's reading would. A shakedown property holds the reading to a model of git's over generated holder files.
- `copyFile` holds a copy of the source's bytes to the size its stat found, and refuses another count as `SourceChanged` (`CopyFromOptions.size`), where a source cut short under the copy, or a short read of nothing, published a torn copy: found by the fault test on Windows, which has no sendfile.
- `copyFrom` and `copyFile` report a failed `sendfile` or seek as itself, where they stopped the program on a null: a full disk during a copy on Linux or Windows crashed. `CopyFromError` holds those errors.
- On Windows, an exclusive create at a name that is a link makes the name collide, `PathAlreadyExists`, as `O_EXCL` does, where it followed the link and made its target: `Temp.in_place` wrote through a link.
- `Lock.release` after a commit whose sync failed no longer removes `<path>~pid.lock` through the directory the failed sync had closed. For a nested path that descriptor could already name another directory. The commit had removed the holder file before the sync.
- `Pending.discard` and every path that lets a temp go remove it under cancel protection: a cancel that landed in the removal left the temp behind, a lock file a stale lock, and was lost. The cancel waits for the task's next cancelation point.
- `Volume.of` on Linux returns `error.Canceled` for a cancel while it opens or reads `/proc/self/mountinfo`, where it ended the query and named no file system.

## [0.6.0] - 2026-10-27

### Breaking

- `Blocking` is an interface a runner embeds, with nothing erased: `run(self: *Blocking, io, job: *Blocking.Job)`. A runner with state finds itself from `self` with `@fieldParentPtr`; one without ignores it. The job is a `Blocking.Job` the raw call embeds; the runner calls `job.execute()` on the thread it chooses. `Blocking.context` and the erased function and argument are gone. The options that take one (`SyncOptions.blocking`, `Batch.Options.blocking`, `Pending.CommitOptions.blocking`) hold a `?*Blocking`. Before: `.blocking = .{ .context = e, .run = run }` with `fn run(io, context: ?*anyopaque, function: *const fn (*anyopaque) void, argument: *anyopaque)`. After: a field `blocking: airlock.Blocking = .{ .run = run }` in the runner, `.blocking = &runner.blocking`, with `fn run(self: *airlock.Blocking, io: Io, job: *airlock.Blocking.Job)`.
- `Pending.file()` lends the temp file, an `aegis.own.Lent(Io.File)`: `p.file().get()` is the file, still the pending's to close.

### Changed

- Under the aegis pack on aegis 0.2.1: a file's times are read as aegis instants on the real clock; the contention backoff measures its deadline and waits as aegis instants and spans; std's `Io` userdata, which the hooked layer's sync is handed, and the system's declarations carry their contract where they are.
- The walks over a caller's path (where its base starts, its parent, the components `makePath` creates) are in one place, `paths.zig`, and fuzzed: three shakedown properties, seeded in `zig build test` and searched by the hardened gate's `--fuzz` campaign, hold that any path gives indexes and slices inside it and the names a plain split would.

## [0.5.5] - 2026-10-25

### Added

- `Temp.in_place`: no temp. The file is created exclusively under its own name (`O_EXCL`, so a link there is never followed and a taken name is `error.PathAlreadyExists`), and its commit renames nothing. The name holds a partial file while it is written and after a crash, so it is for `level = .none` only: a commit or batch at another level stops as a caller's bug. For an extraction that asked for no crash guarantee, where the rename was the largest cost (hold's many small files).

## [0.5.4] - 2026-10-24

### Changed

- Pins aegis 0.1.17.

## [0.5.3] - 2026-10-22

### Fixed

- On Linux with a C library linked, airlock opened and closed descriptors with the kernel's own calls, past the library. ThreadSanitizer keeps a record per descriptor and forgets it only at a close it sees, so a descriptor airlock closed and another thread then got under the same number read as a data race "in close" (every report in relic's ThreadSanitizer job on 2026-10-22, 15 of them). Opens and closes now go through the C library wherever one is linked, as std's do; without one they stay the kernel's calls.

## [0.5.2] - 2026-10-21

### Fixed

- `Volume.name` was empty on Linux where `statx` gives no usable mount id (a kernel before 5.8; QEMU's user mode, which sets `STATX_MNT_ID` and gives 0, the riscv64 leg's red since 2026-10-18): the mount is then found in `/proc/self/mountinfo` by the device its file system is on.
- The scan test expected seven entries on Windows, where its fixture makes no symbolic link and holds six (its red on every Windows leg since 2026-10-18); it expects each platform's count.

## [0.5.1] - 2026-10-21

### Changed

- Over a simulation, a stat (`airlock.stat`, `scan`) carries the device, owner and group the simulated disk keeps for the file (shakedown's `Sim.Fs.ownership`), where it said the routed volume and no owner: the seam's route asks its file system through an `ownership` callback beside `flush`. A file the disk does not know still says the routed volume and no owner.
- Development pins shakedown 0.4.15; pins aegis 0.1.12.

## [0.5.0] - 2026-10-18

### Breaking

- `airlock.testing.Call` gains `scan`, Darwin's batch call.

### Added

- `airlock.scan(dir, buffer)` (`airlock.Scan`): a directory's entries, each with its whole stat (`airlock.Stat`), read into a buffer the caller owns. Darwin reads them in batches through `getattrlistbulk`, the device, owner and group included; a volume that refuses the call, and every other platform, reads the directory and stats each entry, so on Windows an entry's kind is its attributes' and reparse tag's, not the listing's. A directory's size is zero on both arms. Over a simulation it reads and stats through the `Io`. Moved from relic's working-tree scan.

## [0.4.0] - 2026-10-18

### Breaking

- `airlock.testing.Call` gains `stat` and `statfs`, the raw calls of the two below.

### Added

- `airlock.stat(io, dir, sub_path, .{ .follow_symlinks })`: one platform stat of a path (`statx`, `fstatat`; on Windows an open for its attributes) with what `std.Io.File.Stat` leaves out: the device, the owner and group, the mode's bits, a creation time where kept, and on Windows the attributes and a reparse point's tag (`Stat`). `FileNotFound` and `NotDir` are apart, where std's macOS stat reads ENOTDIR as `FileNotFound`. Over a simulation it is the `Io`'s stat.
- `airlock.Volume.of(io, dir)`: whether a directory's volume is another machine's (Darwin's `MNT_LOCAL`; on Linux the network file systems' magic numbers and FUSE; a Windows remote device) and its file system's type name (`f_fstypename`, the mount table's type, Windows' file system name).

### Fixed

- A batch orders slots that share a device and file by `Index.compare`, aegis's
  order for indices, not by their raw values.

## [0.3.5] - 2026-10-14

### Changed

- Pins aegis 0.1.8.

## [0.3.4] - 2026-10-14

### Changed

- Pins aegis 0.1.7.

## [0.3.3] - 2026-10-14

### Changed

- Pins aegis 0.1.6.

## [0.3.2] - 2026-10-13

### Changed

- The README names reactor's adapter for `Blocking`: `reactor.syncLane`, which runs each raw sync on a runtime's `sync` lane.

## [0.3.1] - 2026-10-13

### Added

- airlock runs inside a shakedown `Sim`. A seam over a simulation's `Io`
  routes every raw call into it: opens, creates, renames, links,
  removes, stats and closes through the `Io`, and each sync onto
  `Sim.Fs.flush` at the strength the platform's call has (a writeout, a
  barrier, a data or a full flush). The hook still decides each call first,
  one for one with the raw call it stands for, so plans, traces and counts are
  the same; the calls only stop failing with `EBADF` on simulated handles.
  The tests run every operation through shakedown's `everyCrash`: a power loss
  at every step, every state the disk could come back in.

### Fixed

- A device failure, a full disk and a name whose file awaits deletion are named
  errors, where Windows (and POSIX for `EIO` on a mkdir and `ENOSPC` on a
  chmod) reported `error.Unexpected`: `InputOutput` and `NoSpaceLeft` join the
  error sets of the calls that can meet them, and `FileId` and `Batch` gain
  `InputOutput`.
- On Windows a call a simulation answers no longer converts its names to NT's
  form, which took several 64 KiB buffers of a simulated task's stack.

## [0.3.0] - 2026-10-13

### Breaking

- `aegis(dependency)` is gone. It gave a project the aegis to bind its shakedown to, and bay gives a graph one aegis, so nothing binds it: `testing` takes the project's shakedown as it is.

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.2.1] - 2026-10-12

### Changed

- Pins aegis 0.1.1, shakedown 0.2.6 and preflight 0.3.4.

## [0.2.0] - 2026-10-12

### Breaking

- `testing(dependency, shakedown)` takes the project's own shakedown module, and `aegis(dependency)` gives the aegis airlock is built on, for the project to bind its shakedown to with shakedown's `useAegis`: a project's tests link the shakedown it pins, and nothing reaches into airlock's modules for one. airlock no longer has a lazy shakedown dependency, and `testing` no longer returns `error.LazyDependencyNeeded`.
- airlock is developed with [bay](https://github.com/pedronaugusto/bay): preflight is a dev dependency, and the tests, example and benchmarks are the development build's (`bay test`, `bay bench`). shakedown stays a lazy dependency for `airlock.testing` and is also a dev dependency. What a project that depends on airlock builds is unchanged, except that `airlock.testing` takes shakedown bound to airlock's aegis, so a binary links one aegis.
- `sys` leaves the module. The test seam is `airlock.testing`, a module of its
  own that a project's build gets from `@import("airlock").testing(dependency)`:
  `Seam` does what a hand-built layer over `sys.HookedState` did, with traces,
  counts, `syncs`, `setPlan` and `everyFault`'s `FaultIo`.
- `Fallback` and the `fallback` options are gone, and so is `SyncError`. A
  call that degrades and reports cannot return `error.LevelUnavailable`, so its
  error set no longer has it: `syncFile` returns `std.Io.File.SyncError`, and
  `syncDir`, `syncPath`, `writeFile`, `Pending.commit`, `Batch.commit`,
  `rename`, `remove`, `makePath` and `symLink` lose it. A publish that refuses
  calls `commitOrRefuse`, `writeFileOrRefuse`, `Batch.commitOrRefuse` or
  `symLinkOrRefuse`; a sync, `rename`, `remove` or `makePath` reports, and a
  caller compares `Reached.atLeast`.
- A commit retried after a failed rename, alone or in a batch, keeps what its
  first sync reached: `commit` publishes and reports it, where it returned
  `error.LevelUnavailable` for a stronger level; `commitOrRefuse` refuses only
  when that is below the level.
- `Batch.Failure.slot` is a `Batch.SlotIndex`, an aegis `handle.Index`, where
  it was a `u32`. It is the place the slot was added at, whatever order the
  commit sorted the directories in; `slot.raw()` gives the number, and
  `slot.get(entries)` gives the caller's own entry or `error.OutOfBounds`.
- airlock imports aegis (its `id`, `handle` and `assert` namespaces) and is no
  longer `std` only. A consumer's build fetches aegis with airlock and wires
  nothing.

### Added

- `airlock.testing` takes a `Gate`: `Options.gate` stands a task still at the first
  raw call of a kind at a name, until the test releases it, for a test that
  races something else against one step of a publish. `Seam.reopen` arms it again.
- Optional `Blocking` executor in sync, publish and batch options: raw syncs
  can run on an application's executor while airlock needs no runtime of its own.
  Null runs inline; adapters drain started jobs before returning.
- Raw primitive probes, isolated new/overwrite rows, append comparisons and
  per-row barrier counts in `bench/`; macOS and Linux measurements with the
  design's acceptance targets. CI compiles benchmark rows without timing them.
- `Level` and `Reached`: a durability level per call, and what the call
  reached.
- `syncFile`, `syncDir` and `syncPath`, through the platform's fallback chain:
  `fdatasync` and `fsync` on Linux, `F_BARRIERFSYNC` and `F_FULLFSYNC` on
  macOS, `NtFlushBuffersFileEx` and `NtFlushBuffersFile` on Windows, where
  directories are flushed too. An `O_PATH` handle or `cwd()` is reopened for a
  directory sync.
- `Pending`, `create` and `writeFile`: a temp next to the destination with a
  random or exact name, permissions set on the open handle (by default those
  of the file it replaces), a writer with optional early writeback whose
  failed write poisons the pending, and `commit` as replace, create-new or
  keep-existing, with the Windows rename by handle and its retry.
  `commitOrRefuse` and `writeFileOrRefuse` return `error.LevelUnavailable`
  rather than publish below the level, decided before the rename on macOS and
  Windows. `file()`,
  `cause()` and `state()` read a pending; the steps a batch takes are not
  public.
- `rename` and `remove` with the directory syncs they need; a failure after
  the name changed is `error.PublishedNotDurable`, its cause in `Diagnostics`.
- `makePath`, which creates the missing directories of a path and syncs the
  entry of each new one; `symLink`, an atomic link swap made durable before
  and after its rename (POSIX); and `pruneTemps`, which removes the random
  temps a crash left, by prefix and age.
- `Batch`: files, pending publishes, directories and fences under one barrier
  and one flush per volume, in caller-owned slots, within one descriptor per
  slot plus `parallel`. A kept name's file and directory are synced, a
  pending a failed rename left synced is not synced again, and on Windows a
  read-only file is synced too.
- `FileId`, a file's volume and 128-bit number, by handle or by path.
- `airlock.testing`, the test seam every raw call goes through, on shakedown,
  for airlock's tests and its users'.

### Changed

- Using a `Pending` out of turn stops the program in every build, where it was
  undefined behaviour in `ReleaseFast`, or a write to a closed descriptor:
  `file()` and `writer()` only while it is `open` (after a sync the temp is
  closed on POSIX, and its descriptor number may belong to another file),
  `commit` and `commitOrRefuse` only until it has ended, and
  `Batch.addPending` only a pending that is `open` or `synced`.
  `Batch.init` refuses storage of more than `u32` slots, and `Seam.setPlan` a
  plan of more than 16 entries, the same way.
- A staged file's moves are checked against one table (a pending never goes
  back, only a synced temp is published or kept, `discard` follows any state),
  in every build.
- A volume's number and the hash of its device name are different types inside
  a batch, so one cannot stand for the other in a volume key; `FileId` keeps
  its `u64` and `u128` fields, which strand writes into checkpoints.
- Darwin batches overlap per-file writeouts within `parallel`, retaining writing-handle error checks and the same per-volume barriers and flushes.
- Pins aegis 0.1.0.

### Fixed

- On macOS a publish whose file no sync reached (every sync refused) reports
  `.none`, not `.full`: the directory's `F_FULLFSYNC` persists only what was
  handed to the device.

[Unreleased]: https://github.com/pedronaugusto/airlock/commits/main
