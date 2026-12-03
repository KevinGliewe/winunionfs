# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the version numbers follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Milestone M1, first part: crash consistency (OPEN-01 to OPEN-04)

When the WinUnionFs process is killed at any moment, the next mount no longer shows hidden lower
content, an entry under two names, or a delete that returned success as undone. A power loss is
not covered (OPEN-20). The rules, the crash-state table and the limits are in the section "Crash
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
  its Cleanup ran (WinFsp completes that Cleanup without the file system). Each delete request is
  now recorded in a journal before the SetDelete callback (or the Cleanup of a delete-on-close
  handle) returns, and the next mount finishes every open request whose entry did not change.
- Two windows that no open item named: a rename of a file that is in upper and lower (the old
  lower text showed under the old name), and a case-only rename of a merged folder (deleted
  children came back). Both are closed by the same step order.

#### Added

- The delete-intent journal `upper\.unionfs\.copyup_TMP~\delete-intents.log` (REQ-FMT-05). It
  lies in the copy-up temp folder, which both the C++ and the Rust program remove when they
  mount, so the on-disk format of markers did not change and the C++ program is not disturbed
  (format cross-check FX3).
- The test option `--test-crash-at NAME[#N]` with 13 named crash points (`crash.rs`).
  `--test-crash-in-delete` still works and means `delete.after-whiteout`.
- Tests: 22 new unit tests (crash points of create, rename, copy-up and delete on real branches;
  the journal; the mount-time repair), the crash-window suite `crashwin` (CW1-CW13), the
  random-kill suite `kill` (RK1, `-Kills N`; the gate's 20 kills are a smoke test), the format
  cross-check `crosscheck` (FX1-FX3, needs the C++ program, `-CppExe`).
- `tools/test.ps1` writes the unit test results to `docs/test-reports/unit.nextest.junit.xml`
  (cargo-nextest layout), and `tools/progress.py` counts a Rust unit test as a linked test, so
  unit tests can prove requirements now (OPEN-17).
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

#### Speed

Measured on 2026-12-03 on drive T: (upper and one lower branch on the same NTFS disk), the exe
built from main against this build, six runs each, in alternating order; the change is the
median of the six paired ratios:

| Operation (through the union) | main | this build | change |
|---|---|---|---|
| create 2000 files of 100 bytes | 2.101 s | 2.130 s | +1.4 % |
| delete 2000 upper files | 1.025 s | 1.052 s | +3.2 % |
| delete 2000 lower files (whiteouts) | 1.542 s | 1.571 s | +1.9 % |
| rename 500 upper files | 0.415 s | 0.414 s | -1.1 % |
| rename 500 lower files of 100 bytes | 1.004 s | 1.110 s | +11.1 % |
| rename 100 lower files of 256 KB | 0.211 s | 0.233 s | +10.8 % |

The delete cost is the journal line and, for an entry without a known file ID, one open of the
entry. A rename of a lower-only file is about 0.22 ms slower, because it does one more rename in
the upper branch (the copy-up under the old name). This is the price of a rename that is safe by
the order of its steps alone: every state on disk is sound without a repair, also for the C++
program and for older versions that know no journal. A journal record for renames would be
cheaper, but a C++ mount after a kill would then show the file under no name. Renames of upper
files, and so all renames after the first copy-up, are not slower. The random-kill run with 250
kills (seed 4242, 13620 changes, 3365 deletes that returned success) found no violation; it took
125 s. The same test against the exe built from main lost 2 deletes that had returned success
in 60 kills (seed 1).

### Milestone M1, fixes after the independent checks (2026-12-03)

#### Fixed

- A delete-on-close open that WinFsp refused (for example a sharing violation, because another
  program held the file without FILE_SHARE_DELETE) could delete the file at the next mount, when
  the process was killed before the Close of that refused open. The open wrote the delete intent;
  WinFsp checks the share access only after the Open callback. Now the open writes nothing, and
  the intent is written in the Cleanup of the delete-on-close handle (CW13; failed with the
  earlier build: the file was deleted).
- A delete-on-close handle that was closed while another handle of the file stayed open closed
  its intent, although WinFsp had the delete pending; a kill then brought the file back. The
  intent is now kept like a SetDelete(true) (CW12; failed with the earlier build). For this,
  WinFsp now sends the Cleanup of every handle (PostCleanupWhenModifiedOnly off).
- A damaged journal line (non-ASCII text after `x:`) made every mount panic with exit code 101.
  Damaged lines, and paths with a NUL or another control character, are now ignored.
- The journal was never cut back while one intent stayed open (3.9 MB after 100 000 deletes
  with one delete-on-close temp file open). It is now cut back to the open records, written to a
  new file that replaces the journal in one rename, so the file on disk always holds every open
  intent. A unit test keeps one intent open over 20 000 others; the file stays below 128 KB.
- The journal was opened with delete sharing, so the copy-up temp folder could be removed from
  outside while mounted; later intents then went to a deleted file, and a kill lost the delete.
  The journal is now open without delete sharing.
- A node that Create replaced kept its open intent for the rest of the mount.
- A branch folder that was renamed away (and maybe replaced) stayed watched under its old
  identity, with no log line. The watcher now checks every 2 s that the branch path still names
  the watched folder and otherwise starts again (log line).
- `tools/progress.py` did not notice a linked Rust unit test whose result was missing from the
  report. A Rust function with `#[test]` now counts as a linked test with or without a result
  (self-test `tools/strictdoc/test_progress_model.py`, run by `tools/check.ps1`).
- R6 passed with 1 to 6 renames and could fail with 0. It now renames until 20 renames went
  through (limit 20 s); 10 runs in a row passed with 20 renames each in 0.6 to 0.7 s.

#### Speed

The Cleanup of every handle costs one more round trip per closed handle. Measured on
2026-12-03 on drive T: (6 alternating runs, median of the paired ratios), this build with and
without PostCleanupWhenModifiedOnly: 9000 stat calls 0.719 s -> 0.883 s (+22 %), reading 3000
small files 2.266 s -> 2.353 s (+4 %), 500 creates and deletes 0.649 s -> 0.649 s (0 %). This is
the price of not losing a delete-on-close that is pending behind a second handle; the other way
to learn of that Cleanup does not exist in WinFsp.

Against the exe built from main, this build was measured twice more on 2026-12-03 (paired
alternating rounds, median of the paired ratios; upper and one lower branch on the same disk):

| Operation (through the union) | 7 rounds | 5 rounds |
|---|---|---|
| create 2000 small files | +0 % | +0 % |
| delete 2000 upper files | +5 % | +2 % |
| delete 2000 lower files | +2 % | +2 % |
| rename 500 upper files | +6 % | -1 % |
| rename 500 lower files of 100 bytes | +13 % | +11 % |
| rename 100 lower files of 256 KB | +13 % | +9 % |
| list a folder with 5000 files | +1 % | +0 % |
| stat 5000 files | +14 % | +10 % |

Stat calls (10 to 14 %) and renames of lower-only files (11 to 13 %) are above the 10 % aim for
M1. Both costs are accepted for M1 (decisions in REQ-CRASH-03 and REQ-CRASH-04); a cheaper way
for the Cleanup is OPEN-28.

#### Not fixed, filed

OPEN-21 (in progress: stream deletes, and a kill while the close of a delete-on-close handle is
on its way to the file system), OPEN-23 (a pending delete whose entry is moved at the moment of
the kill), OPEN-24 (a stronger random-kill test), OPEN-25 (journal writes under the node table
lock), OPEN-26 (file IDs on non-NTFS upper branches), OPEN-27 (creates in a folder with a
pending delete), OPEN-28 (a delete-on-close intent without a Cleanup for every handle).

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

#### Added

- A panic hook writes every panic of the process to the log file, with the thread name and the
  place, before Rust's default hook prints it to stderr. The watcher threads are named
  `watch-0`, `watch-1`, ...
- The test option `--test-fault NAME[#N[+]]` (repeatable) with three fault points in the
  watchers: `watch.start`, `watch.read` and `watch.panic` (`fault.rs`).
- Tests: 10 new unit tests (the waits, the fault option and its parsing, and real watcher
  threads on temporary branches that must report changes again after each fault), and the
  suite `watchfault` (WF1-WF6, `tests/system/watch_faults.py`), which is part of `-Suite all`
  and so of `tools/check.ps1 -System`.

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
