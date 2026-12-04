# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the version numbers follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Milestone M1: integration of OPEN-17, OPEN-23, OPEN-24 and the re-check of OPEN-29

#### Fixed (test scripts)

- DS1 (`disturb_checks.py`) left its union mounted when it was killed right after the mount
  answered (5 of 5 tries in the re-check): the union was put in the job object only after the
  mount. The script now puts itself in the job before it starts any child.
- `tools/unmount.ps1` (which `test.ps1` calls for an old run folder) ended any process that a
  state file named when its exe path matched, also a later union of the same exe with a reused
  PID. `tools/mount.ps1` now records the start time of the process; `unmount.ps1` leaves a
  process alone when the start time differs or is missing, or when the process is not a
  `winunionfs*.exe`, and runs `--stop` with the exe of the running process.
- A kill of `tools/test.ps1` freed the lock on the test place while its python and union went
  on (a next run then removed their run folder under them). Started with `pwsh -File`,
  `test.ps1` now puts itself in a kill-on-close job object, so those processes end with it.
- `test.ps1` took the lock on the test place only after a build; it now takes it first, so a
  second run stops at once as documented.
- A run folder that is a junction was followed when its target held a run marker; it is now
  refused. The old `.work\runs` tree is removed only when it holds nothing but the old run
  folders (before: on every mount run, whatever it held).
- `tools/selftest.ps1`: 47 checks (before 31). New cases that only one rule refuses (a file, the
  root of a share, an empty folder of the user, a place with a marker above a scratch
  repository, a run folder in a place without its marker), a run folder that is a junction, the
  old run tree, `test.ps1` against a held lock, a hard kill of `test.ps1` (P8), DS1 killed after
  its drive answers (P9, mounts scratch branches), and `unmount.ps1` against dummy processes
  (P10). With each of these fixes or rules taken out one at a time the self-test failed (12 of
  12); before, it missed 7 of 16.

#### Changed

- RK2 also ends rounds at the three crash points of OPEN-23 (16 points); `tools/test.ps1` runs 32
  rounds by default (each point twice). The first 13 rounds are the same as before. Against the
  exe with these points but without the OPEN-23 fix, RK2 found 4 lost pending deletes in 32
  rounds. RK1 and RK2 are also linked to OPEN-23.
- OPEN-24 is Verified: with the OPEN-23 fix, 6 runs of 250 kills (seeds 1001, 2002, 3003, 4111,
  5222, 6333) had 0 violations of any class, with OPEN-23 counted as a violation (about 165 s per
  run). The suite `kill` with the gate defaults takes about 30 s.

#### Added

- OPEN-17: 37 new unit tests of the union logic (`src/union/logic_tests.rs`: lookup, branch
  priority, whiteouts, opaque markers, copy-up, rename planning) on real branch folders, without
  WinFsp; 103 unit tests in all. `tools/coverage.ps1` measures the coverage of the unit tests
  (needs the rustup component `llvm-tools`): lines of `src/union.rs` 71.7 % before these tests,
  92.2 % (1281 of 1390) now; `src/journal.rs` 96.5 %.
- OPEN-31 (filed): a lookup finds a lower entry below a name that a higher branch has as a file,
  although the listing does not show it. Found by a unit test of OPEN-17; not fixed.

### Milestone M1: a pending delete survives a kill while its entry moves (OPEN-23)

#### Fixed

- OPEN-23: a delete asked for with SetDelete while a handle stayed open could be lost after a
  kill when the entry was copied up (a write, a size or attribute change, a write to a named
  stream of a lower file) or renamed meanwhile. The intent named the entry as it was before the
  move, so the next mount found another entry, or none, and kept it. Reproduced before the fix
  with new crash points: 21 of 99 runs of the new unit test and 11 of 26 runs of the new checks
  CW15 to CW17 lost the delete; for a copy-up through a named stream the intent stayed wrong
  until the handle closed, so any kill in that time lost the delete. No run deleted an entry
  that nobody asked to delete. Now, before each move of a copy-up or a rename, the journal gets a
  line with the identity of the entry after the move (file ID and name); the next mount checks
  each identity in the same strict way and finishes the delete only when exactly one of them is
  the entry on disk. A delete taken back before, or an entry replaced by hand after the kill,
  is not deleted (checked at each crash point).
- A write to a named stream of a lower file copies the file up, but an open handle of the main
  file kept using the lower file. A later write through that handle copied the lower file over
  the upper copy, and what was written to the stream was lost. The node of the main file now
  switches to the upper copy (unit test `a_stream_write_survives_a_later_write_to_the_main_file`).

#### Added

- Journal line `A <seq> U <file-id> <path>`: one more identity of an open delete intent
  (REQ-FMT-05). Older builds ignore it: they see only the `I` line, and their identity check can
  then only refuse the delete (checked by hand with the exe built before this change); the C++
  program removes the journal with the temp folder, as before.
- Crash points `copyup.after-move`, `copyup.stream.after-move` and `rename.before-rekey`.
- Tests: 5 unit tests (the OPEN-23 cases with 99 kills, the repair with more identities, the
  stream write above, two for the `A` line of the journal) and the crash-window checks CW15
  (copy-up), CW16 (copy-up through a named stream, also a hard kill after the write) and CW17
  (rename through the open handle).

#### Changed

- A lower-only folder whose delete is pending is copied up through the temp folder (made there,
  then moved into place), so its file ID is recorded before it appears. Without a pending delete
  the copy-up is as before.

#### Speed

Measured on 2026-12-04 on drive T: (upper and one lower branch on the same NTFS disk), the exe
built from 0cce605 against this build, 8 rounds in alternating order, one mount per exe and
round, while other test runs used the machine. Median of the 8 paired ratios (this build /
0cce605), smallest and largest: stat 3000 lower files 1.014 (0.879 to 1.219); open, read and
close 2000 lower files of 100 bytes 0.979 (0.919 to 1.022); create 1000 files 1.012 (0.925 to
1.061); rename 500 upper files 0.998 (0.753 to 1.045); first rename of 500 lower-only files
1.008 (0.874 to 1.320); first write to 500 lower-only files 1.003 (0.978 to 1.032). No change
outside the noise: without a pending delete the new code reads one field of the node, and a
rename looks up the node table once more.

### Milestone M1, first part: crash consistency (OPEN-01 to OPEN-04)

When the WinUnionFs process is killed at any moment, the next mount shows, for each change, the
view before it or the view after it. It no longer shows hidden lower content or an entry under
two names, a delete through DeleteFile, RemoveDirectory or a delete disposition that returned
success stays done, and the mount never deletes something nobody deleted (on an NTFS upper
branch; see OPEN-26). A power loss is not
covered (OPEN-20). The rules, the crash-state table and the limits are in the section "Crash
consistency" of `docs/02_requirements.sdoc`.

#### Fixed

- OPEN-01: a deleted folder created again (also as the target of a rename) could show its old
  lower content after a kill. The opaque marker is now written before the whiteout is removed.
- OPEN-02: a lower-only file that was renamed could be visible under both names after a kill.
  The file is now copied up under its old name first, the old name gets its whiteout, and then
  one move gives it the new name.
- OPEN-03: a merged folder that was renamed could show up under both names, and its deleted
  children could come back, after a kill. The whiteout of the old name is now written before the
  move, and the markers below are dropped after it.
- OPEN-04: a delete that DeleteFile reported as done could be lost when the process died before
  its Cleanup ran (WinFsp completes that Cleanup without the file system). Each delete requested
  with SetDelete (DeleteFile, RemoveDirectory, a delete disposition set with
  SetFileInformationByHandle) is now recorded in a journal before the callback returns, and the
  next mount finishes every open request whose entry did not change.
- Two windows that no open item named: a rename of a file that is in upper and lower (the old
  lower text showed under the old name), and a case-only rename of a merged folder (deleted
  children came back). Both are closed by the same step order.

#### Delete-on-close

A handle opened with FILE_FLAG_DELETE_ON_CLOSE writes no delete intent, in no callback (Open,
Cleanup, Close). Its delete is done when the Cleanup with the delete flag has run, at the close
of the last handle of the file. A kill before that leaves the file in place with its content:
the old view. On Windows the name of such a file exists until the last handle closes, and plain
NTFS shows the same after a system crash at that moment. So the mount never deletes a file
because of a delete-on-close open (checks CW8, CW12, CW13, CW14). Accepted gap (OPEN-21): a
kill between the CloseHandle of the last handle of a file whose delete-on-close is pending (the
delete-on-close handle itself or a later handle) and the end of the Cleanup that deletes it
brings the file back, although CloseHandle returned success.

The first M1 state, which never was in a release, wrote the intent in the Open callback. The
independent check found a critical defect in it: WinFsp checks the share access only after the
Open callback, so when it refused the open (for example a sharing violation) and the process
was killed before the Close, the next mount deleted a file that nobody deleted. CW13 fails with
that build and passes now. A second way was measured and rejected (decision of 2026-12-03,
REQ-CRASH-04): an intent in the Cleanup of the delete-on-close handle, with
PostCleanupWhenModifiedOnly off so that WinFsp sends a Cleanup for every handle. It kept a
delete pending behind a second handle, but made stat calls 9 to 14 % and reading small files
about 4 % slower (three independent runs against main). PostCleanupWhenModifiedOnly is on, as
on main.

#### Added

- The delete-intent journal `upper\.unionfs\.copyup_TMP~\delete-intents.log` (REQ-FMT-05). It
  lies in the copy-up temp folder, which both the C++ and the Rust program remove when they
  mount, so the on-disk format of markers did not change and the C++ program is not disturbed
  (format cross-check FX3). While mounted, the journal is open without delete sharing, so it
  cannot be removed from outside. It is cut back when it grows, also while intents stay open:
  the open records go to a new file that replaces the journal in one rename, so the file on
  disk always holds every open intent (a unit test keeps one intent open over 20 000 others;
  the file stays below 128 KB). Damaged lines, and paths with a NUL or another control
  character, are ignored without a panic.
- The test option `--test-crash-at NAME[#N]` with 13 named crash points (`crash.rs`).
  `--test-crash-in-delete` still works and means `delete.after-whiteout`.
- Tests: 25 new unit tests (crash points of create, rename, copy-up and delete on real branches;
  the journal; the mount-time repair), the crash-window suite `crashwin` (CW1-CW14), the
  random-kill suite `kill` (RK1, `-Kills N`; the gate's 20 kills are a smoke test), the format
  cross-check `crosscheck` (FX1-FX3, needs the C++ program, `-CppExe`).
- `tools/test.ps1` writes the unit test results to `docs/test-reports/unit.nextest.junit.xml`
  (cargo-nextest layout), and `tools/progress.py` counts a Rust unit test as a linked test, so
  unit tests can prove requirements now (OPEN-17). A Rust function with `#[test]` counts as a
  linked test also when its result is missing from the report (self-test
  `tools/strictdoc/test_progress_model.py`, run by `tools/check.ps1`).
- New requirements REQ-CRASH-01 to REQ-CRASH-06 and REQ-FMT-05; new open items OPEN-20 (power
  loss), OPEN-21 (deletes the journal does not cover, split from OPEN-04) and OPEN-22 (a
  case-only rename to the all-upper-case name does nothing; found while testing).

#### Changed

- CD1 now requires that a delete which returned success stays done after the new mount. Before,
  it accepted the deleted file coming back (that was OPEN-04).
- The create code of `fs.rs` moved to `Union::create_entry`, so that unit tests run it.
- The copy-up temp folder now exists (empty) while the union is mounted; the journal file in it
  is made at the first delete request, so a mount that deletes nothing adds no file to the upper
  branch (battery check I0 compares the upper branch with the fixture).
- R6 passed with 1 to 6 renames and could fail with 0. It now renames until 20 renames went
  through (limit 20 s).

#### Speed

Measured on 2026-12-03 on drive X: (upper and one lower branch on the same NTFS disk), the exe
built from main against this build, 8 rounds in alternating order, one mount per exe and round.
The columns are the medians of the 8 times, and the median, the smallest and the largest of the
8 paired ratios (this build / main):

| Operation (through the union) | main | this build | ratio | min | max |
|---|---|---|---|---|---|
| create 2000 files of 100 bytes | 2.067 s | 2.078 s | 1.003 | 0.977 | 1.024 |
| delete 2000 upper files | 0.992 s | 1.014 s | 1.025 | 0.915 | 1.039 |
| delete 2000 lower files (whiteouts) | 1.529 s | 1.564 s | 1.018 | 0.977 | 1.037 |
| rename 500 upper files | 0.409 s | 0.407 s | 0.989 | 0.903 | 1.066 |
| rename 500 lower files of 100 bytes | 1.031 s | 1.132 s | 1.106 | 1.081 | 1.139 |
| rename 100 lower files of 256 KB | 0.215 s | 0.238 s | 1.103 | 1.069 | 1.138 |
| list a folder with 5000 files | 0.008 s | 0.009 s | 1.060 | 0.971 | 1.222 |
| stat 5000 files | 0.505 s | 0.502 s | 0.997 | 0.932 | 1.014 |
| open, read and close 3000 lower files of 100 bytes | 3.628 s | 3.632 s | 0.996 | 0.963 | 1.008 |

Stat calls and small-file reads are as fast as on main. The listing takes 8 to 9 ms; its ratio
is noise of the timer. The delete cost is the journal line and, for an entry without a known
file ID, one open of the entry. A rename of a lower-only file is about 0.2 ms slower (+10 to
11 %), because it does one more rename in the upper branch (the copy-up under the old name).
This is above the 10 % aim for M1 and is accepted (REQ-CRASH-03): it is the price of a rename
that is safe by the order of its steps alone, so every state on disk is sound without a repair,
also for the C++ program and for older versions that know no journal. A journal record for
renames would be cheaper, but a C++ mount after a kill would then show the file under no name.
Renames of upper files, and so all renames after the first copy-up, are not slower. The
random-kill run with 250 kills on this build (seed 34593, 13692 changes, 3489 deletes that
returned success) found no violation; it took 125 s. The same test against the exe built from
main lost 2 deletes that had returned success in 60 kills (seed 1).

#### Not fixed, filed

OPEN-21 (stream deletes, and a kill between the CloseHandle of the last handle of a file whose
delete-on-close is pending and the end of the Cleanup that deletes it), OPEN-23 (a pending delete whose entry is moved at the moment of the
kill; fixed later in M1, see above), OPEN-24 (a stronger random-kill test), OPEN-25 (journal writes under the node table
lock), OPEN-26 (file IDs on non-NTFS upper branches), OPEN-27 (creates in a folder with a
pending delete). OPEN-28 (a delete-on-close intent without a Cleanup for every handle) is not
planned: delete-on-close writes no intent.

### Milestone M1, second part: the branch watchers survive errors and panics (OPEN-05, OPEN-10)

#### Fixed

- OPEN-05: when ReadDirectoryChangesW failed with an error other than a buffer overflow, the
  watcher thread of that branch ended for good, and a branch whose watch could not start at
  mount got no watcher at all. Direct changes in that branch then showed only after the cache
  timeouts. Now the watcher writes a log line, drops the cached data, waits (100 ms, then twice
  as long each time, at most 5 s) and starts the watch again. When the watch runs again it
  writes a log line and drops the cached data once more, so the changes made in the meantime
  show. A stop during a wait ends the wait at once. A branch folder that is deleted and created
  again from outside is watched again within at most about 5 s after it exists again.
- OPEN-10: a panic in a watcher thread ended that thread without a line in the log file. Now the
  panic is caught and handled like a watch error.
- A branch folder that was renamed away (and maybe replaced) stayed watched under its old
  identity, with no log line. The watcher now checks every 2 s that the branch path still names
  the watched folder and otherwise starts again (log line).

#### Added

- A panic hook writes every panic of the process to the log file, with the thread name and the
  place, before Rust's default hook prints it to stderr. The watcher threads are named
  `watch-0`, `watch-1`, ...
- The test option `--test-fault NAME[#N[+]]` (repeatable) with three fault points in the
  watchers: `watch.start`, `watch.read` and `watch.panic` (`fault.rs`).
- Tests: 11 new unit tests (the waits, the fault option and its parsing, and real watcher
  threads on temporary branches that must report changes again after each fault), and the
  suite `watchfault` (WF1-WF6, `tests/system/watch_faults.py`), which is part of `-Suite all`
  and so of `tools/check.ps1 -System`.

### Milestone M1: the full check passes while other programs read the repository (OPEN-29)

#### Changed

- The system tests keep the run folders of their test unions (branches, folder mount points,
  logs of the mounts) outside the repository, in the test place: by default
  `<temp folder>\winunionfs-tests`, or the folder that `-TestRoot` (`tools/test.ps1`,
  `tools/check.ps1`) or the environment variable `WINUNIONFS_TEST_ROOT` names. Before, they were in
  `.work\runs`, where an editor's file watcher, an indexer or the docs server could open the new
  files of the tests; a handle below a folder makes its rename fail with "access denied". One full
  check run failed with that error (X7, CW5), probably that way; which program held the handle is
  not known. `test.ps1` prints the place once per run, removes the old `.work\runs` tree, refuses
  a place inside the repository, and says clearly when an old run folder cannot be removed
  because a program holds a file in it. Results stay in `.work\results` and `docs\test-reports`.
- The test place is protected against a wrong `-TestRoot` or `WINUNIONFS_TEST_ROOT`: the place
  and each run folder get a marker file (`.winunionfs-test-place`, `.winunionfs-test-run`), and
  `test.ps1` removes a run folder only when it has its marker. It refuses a place that is only
  blanks, a drive or share root, a folder of the system or of the user (temp, profile,
  documents, ...), a folder above or inside the repository (also through a junction, a subst
  drive, the `\\?\` form or the admin share of this computer), a path longer than 160 characters,
  or a non-empty folder without the marker. Before, such a place could delete folders of the user
  that had a suite's name (`<place>\rust`, `<place>\kill`, ...).
- One test run at a time per test place: a second run on the same place stops at once (lock
  file). A second run needs its own `-TestRoot`; `.work\results` is still shared.
- A folder rename that gets "access denied" in X7, W8 or DS1 now names the likely cause in its
  failure text (another program has a file open below the folder); an "access denied" in a CW
  check names it as a possible cause for any operation.
- DS1 ends its helper (`disturb.py`) and its union when it ends, also when its mount fails or the
  script is killed (a job object; the helper is stopped first).

#### Added

- `tests/system/disturb.py`: a stand-in for an editor's file watcher and an indexer. It walks
  folder trees and reacts to change notifications, and holds each folder and file open for a
  short time (sharing read, write and delete). With the run folders still in `.work\runs` and the
  disturber on the repository, 3 of 3 rounds of the suites extra, crashwin, battery and
  battery-folder had failures (X7 once, CW6 once, battery W6-W8 in every round); without it, 0 of
  3. The walk alone over `.work\runs` (no reaction to changes, with and without entering the
  folder mount point) caused no failure in 6 rounds of extra, crashwin and battery-folder.
- The suite `disturb` (DS1, `tests/system/disturb_checks.py`, part of `-Suite all`, about 5 s):
  40 merged-folder renames through a union in the test place while the disturber reads the
  repository; none may be refused. With the branches inside the repository (test-only switch
  `-AllowTestRootInRepo`) 10, 12 and 11 of 40 renames were refused in 3 runs.
- `tools/selftest.ps1`, a new step `selftest` of `tools/check.ps1` (about 5 s, no build, no
  mount): 31 checks of the test scripts (the refusals of the test place, the markers, the lock,
  the repository through other path forms, DS1 leaves no helper process).
- OPEN-29 is Implemented, not Verified: the full check with a reader on the repository passed
  10 of 10 times only by hand.

### Milestone M1: a stronger random-kill test (OPEN-24)

#### Changed

- RK1 (`tests/system/random_kill.py`, suite `kill`) now runs 4 worker threads, each in its own
  zone folder. New changes: truncates, attribute changes (read-only, hidden, system) and time
  changes of lower-only files; deletes of folders that hold whiteout or opaque markers; case-only
  folder renames; SetDelete(true) on a handle that stays open, then maybe a write, truncate,
  attribute or time change, renames or a write to a named stream through that handle, and maybe
  SetDelete(false); FILE_FLAG_DELETE_ON_CLOSE alone and behind a second handle; handles without
  FILE_SHARE_DELETE (the delete, delete-on-close open or rename must be refused). It also kills
  the process during the mount-time repair, and makes fresh branches every 5 rounds.
- The model follows the lists "guaranteed" and "not guaranteed" of the section "Crash
  consistency": a delete-on-close delete is done only when the last CloseHandle returned before
  the kill (OPEN-21 (b) allowed); stream deletes are not done (OPEN-21 (a)). It compares the
  read-only, hidden and system attributes and the last write time of files as well as names and
  content. Violations are classified (hidden, two-names, lost, open23, missing, attrs, other,
  lower-changed) and print the seed, the kill number and the last operations of each thread.
  The result says how many kills ended a request in flight (RK1: 19 of 20 in a gate run; before:
  32 % of the kills).
- New: RK2, a fixed-seed part of the suite: rounds that end at the named crash points
  (`--test-crash-at`), with the operations that reach each point weighted more. Random kills hit
  the short windows of three M1 fixes too rarely; RK2 found every M1 fix taken out within 26
  rounds (teeth check in OPEN-24, with the 13 crash points of that time). Since the integration
  with OPEN-23 it runs 32 rounds: each of the 16 crash points twice. The suite `kill` takes
  about 30 s with its defaults.
- `tools/test.ps1`: `-KillPoints N` (RK2 rounds, default 32) and `-Open23 violation|expected`;
  `tools/check.ps1`: `-Open23`. A lost pending delete after a copy-up or rename of its entry
  (OPEN-23) fails the suite by default.
- `mountctl.py`: `Mount.start(wait=False)` starts the process without waiting for the mount.

#### Found

- On the code before the OPEN-23 fix RK1 found its cases: in 3 runs of 250 kills, 52 lost
  pending deletes, 44 after a write to a named stream of a lower-only file and 8 with a rename,
  attribute or time change in flight at the kill; no violation of another class. With the fix
  (section OPEN-23 above) the suite passes with its default (see the integration section at the
  top).

### Added

- `@relation` markers that link the Rust code and the system tests to the requirements in
  `docs\`. The code itself did not change.
- `tools/check.ps1`: one command before a commit (format, lint, unit tests, StrictDoc export,
  progress check; with `-System` also the release build and all system tests).
- `tools/test.ps1` writes StrictDoc test reports to `docs/test-reports/`, and has the suite
  `battery-folder` (`all` now includes it).
- `tools/progress.py --checks-passed`: requirements that a lint or the build enforces can be
  Verified through the named automated check.

### Changed

- Requirement statuses now rest on runs in this repository. An independent review narrowed
  eleven statements to what the linked tests prove, and added three requirements (REQ-APP-08 to
  REQ-APP-10) and one open item (OPEN-19).
- CI: WinFsp 2.2 installer with a SHA-256 check, and the StrictDoc export and progress check.
  Each command of the StrictDoc step is checked on its own, so a failed export is not hidden.

### Fixed

- `tools/test.ps1` has a time limit for each check script (`-TimeoutMinutes`, default 30). A
  check that hangs used to keep the suite and the mount forever. Now the script is ended, the
  suite gets an ERROR result, and the union is unmounted.
- `crash_delete.py` (CD1) writes a FAIL result when the file is gone after the remount, instead
  of stopping with a Python error. So the report says why the check failed.

## [0.1.0] - 2026-12-03

### Added

- Baseline imported from the lab port of WinUnionFs to Rust (on the `winfsp` crate 0.13.2). The
  file system behaves exactly as the lab build: same command line, same on-disk format
  (`upper\.unionfs\<path>_HIDDEN~` and `_OPAQUE~`), POSIX unlink and rename, whiteout first on
  delete.
- Cargo workspace with one crate, `crates/winunionfs`. The crate is now a library plus a thin
  binary. The option parsing moved from `main` into `cli.rs`, without a change in behaviour.
- Unit tests (`cargo test`) for the path helpers, case handling, whiteout and marker names, and
  the option parsing.
- `tools/build.ps1`, `tools/test.ps1`, `tools/mount.ps1` and `tools/unmount.ps1`.
- System tests in `tests/system`: the 48-check battery, extra checks X1-X9, Rust checks R1-R6
  and the crash-delete check CD1, with JSON and JUnit XML results.
- CI workflow for a Windows runner (not run on GitHub yet).
